"""LISTEN/NOTIFY: wake up when another session commits a `NOTIFY`.

A listener owns one connection, outside the pool, and reopens it by
itself when it breaks. See ADR-0011.
"""

from std.collections import Deque, Optional
from std.time import sleep

from ...runtime._libc_time import monotonic_now_ms
from ..error import DbError
from . import protocol
from .connection import PgConfig, PgConnection, pop_notification
from .protocol import PgNotification

comptime FIRST_BACKOFF_MS = 100
comptime MAX_BACKOFF_MS = 5_000


@fieldwise_init
struct PgEvent(Copyable, Writable):
    """What `PgListener.wait` returns. Branch on `kind`."""

    var kind: Int
    var channel: String
    var payload: String
    var sender_pid: Int

    comptime NOTIFICATION = 1
    """A session ran `NOTIFY channel, payload` and committed."""
    comptime TIMEOUT = 2
    """Nothing came in time."""
    comptime RECONNECTED = 3
    """The connection broke and a new one listens on every channel again.
    Notifications sent in between are lost: read again what you watch."""

    @staticmethod
    def notification(note: PgNotification) -> PgEvent:
        return PgEvent(
            PgEvent.NOTIFICATION, note.channel, note.payload, note.sender_pid
        )

    @staticmethod
    def timeout() -> PgEvent:
        return PgEvent(PgEvent.TIMEOUT, String(), String(), 0)

    @staticmethod
    def reconnected() -> PgEvent:
        return PgEvent(PgEvent.RECONNECTED, String(), String(), 0)

    def write_to[W: Writer](self, mut writer: W):
        if self.kind == PgEvent.NOTIFICATION:
            writer.write("notification ", self.channel, ": ", self.payload)
        elif self.kind == PgEvent.TIMEOUT:
            writer.write("timeout")
        else:
            writer.write("reconnected")


struct PgListener(Movable):
    """Waits for notifications on the channels it listens to.

    ```mojo
    var listener = db.listener()
    listener.listen("jobs")
    while True:
        var event = listener.wait(30_000)
        if event.kind == PgEvent.NOTIFICATION:
            print("job", event.payload)
        elif event.kind == PgEvent.RECONNECTED:
            print("notifications may have been missed; look again")
    ```

    A notification is a nudge to look again, not the data itself: keep
    what changed in a table and reread it from a stored position, so a
    lost one costs a timeout, never data. `wait` blocks, so run the loop
    on a thread of its own or in a blocking handler.

    Making one connects at once, so a server that is down or a wrong
    config raises right there. After that a broken connection is reopened
    with a backoff (100 ms doubling to 5 s), and `wait` raises only for
    what a retry can't fix: failed authentication, a refused `LISTEN`.
    """

    var _config: PgConfig
    var _conn: Optional[PgConnection]
    var _channels: List[String]
    var _carried: Deque[PgNotification]
    """Notifications that came before the connection broke, not yet
    returned."""
    var _closed: Bool
    var _backoff_ms: Int
    var _retry_at_ms: Int

    def __init__(out self, url: String) raises DbError:
        self = PgListener(PgConfig.from_url(url))

    def __init__(out self, config: PgConfig) raises DbError:
        self._config = config.copy()
        self._conn = None
        self._channels = List[String]()
        self._carried = Deque[PgNotification]()
        self._closed = False
        self._backoff_ms = FIRST_BACKOFF_MS
        self._retry_at_ms = 0
        self._connect()

    # ── Channels ────────────────────────────────────────────────────────────

    def listen(mut self, channel: String) raises DbError:
        """Start getting the notifications sent on `channel`."""
        self._check_open()
        var sql = "LISTEN " + protocol.quote_channel(channel)
        if self._conn:
            try:
                _ = self._conn.value().execute_script(sql)
            except e:
                if not e.breaks_connection():
                    raise e^
                # The next `wait` reconnects and listens on it then.
                self._drop()
        if not self._listens_on(channel):
            self._channels.append(channel)

    def unlisten(mut self, channel: String) raises DbError:
        self._check_open()
        var sql = "UNLISTEN " + protocol.quote_channel(channel)
        var kept = List[String]()
        for name in self._channels:
            if name != channel:
                kept.append(name)
        self._channels = kept^
        self._run_if_connected(sql)

    def unlisten_all(mut self) raises DbError:
        self._check_open()
        self._channels.clear()
        self._run_if_connected("UNLISTEN *")

    def channels(self) -> List[String]:
        return self._channels.copy()

    def _listens_on(self, channel: String) -> Bool:
        for name in self._channels:
            if name == channel:
                return True
        return False

    def _run_if_connected(mut self, sql: String) raises DbError:
        """Run `sql` on the connection, if there is one. A broken one is
        dropped: the next connection won't listen on what was removed."""
        if not self._conn:
            return
        try:
            _ = self._conn.value().execute_script(sql)
        except e:
            if not e.breaks_connection():
                raise e^
            self._drop()

    # ── Waiting ─────────────────────────────────────────────────────────────

    def wait(mut self, timeout_ms: Int) raises DbError -> PgEvent:
        """Block until a notification comes, `timeout_ms` passes, or the
        listener has reconnected. Notifications come in the order they
        were sent. While reconnecting it can run over `timeout_ms` by up
        to one `connect_timeout_ms`."""
        self._check_open()
        var deadline = monotonic_now_ms() + timeout_ms
        while True:
            var carried = pop_notification(self._carried)
            if carried:
                return PgEvent.notification(carried.value())
            if not self._conn:
                if self._reconnect_by(deadline):
                    return PgEvent.reconnected()
                return PgEvent.timeout()
            var left = deadline - monotonic_now_ms()
            try:
                var note = self._conn.value().next_notification(left)
                if note:
                    return PgEvent.notification(note.value())
                return PgEvent.timeout()
            except e:
                if not e.breaks_connection():
                    raise e^
                self._drop()

    # ── Connecting ──────────────────────────────────────────────────────────

    def _connect(mut self) raises DbError:
        """Open a connection and listen on every channel."""
        var conn = PgConnection.open(self._config)
        conn.keep_notifications = True
        for channel in self._channels:
            _ = conn.execute_script("LISTEN " + protocol.quote_channel(channel))
        self._conn = conn^

    def _reconnect_by(mut self, deadline: Int) raises DbError -> Bool:
        """Try to reconnect until `deadline`. False when it ran out."""
        while True:
            var now = monotonic_now_ms()
            if self._retry_at_ms > deadline:
                _sleep_ms(deadline - now)
                return False
            _sleep_ms(self._retry_at_ms - now)
            try:
                self._connect()
                self._backoff_ms = FIRST_BACKOFF_MS
                return True
            except e:
                if not can_retry(e):
                    raise e^
                self._backoff_ms = next_backoff_ms(self._backoff_ms)
                self._retry_at_ms = monotonic_now_ms() + self._backoff_ms

    def _drop(mut self):
        """Close a broken connection, keeping what it had queued, and
        schedule the first try to reopen it."""
        if not self._conn:
            return
        var conn = self._conn.take()
        while True:
            var queued = pop_notification(conn.notifications)
            if not queued:
                break
            self._carried.append(queued.take())
        conn.close()
        self._retry_at_ms = monotonic_now_ms() + self._backoff_ms

    def close(mut self):
        """Close the connection for good. Later calls raise a `USAGE`
        error."""
        if self._conn:
            self._conn.value().close()
            self._conn = None
        self._closed = True

    def _check_open(self) raises DbError:
        if self._closed:
            raise DbError.usage(protocol.DB, "this listener is closed")


def can_retry(error: DbError) -> Bool:
    """Whether reconnecting may fix `error`: the server was unreachable or
    the connection broke. Bad credentials and refused statements stay."""
    if error.kind == DbError.CONNECT:
        return True
    if error.kind == DbError.IO:
        return True
    if error.kind == DbError.PROTOCOL:
        return True
    return False


def next_backoff_ms(current_ms: Int) -> Int:
    return min(current_ms * 2, MAX_BACKOFF_MS)


def _sleep_ms(ms: Int):
    if ms > 0:
        sleep(Float64(ms) / 1000.0)
