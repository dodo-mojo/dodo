"""One blocking connection to PostgreSQL or CockroachDB."""

from std.collections import Deque, Optional

from ...runtime._libc_time import monotonic_now_ms
from ...tls import TlsConfig, TlsVerify
from .._scram import ScramClient
from .._stream import DbStream
from .._url import DbUrl
from ..error import DbError
from ..param import Param
from ..pool import Connection
from ..rows import Rows
from . import protocol
from .copy import PgCopyIn, PgCopyOut
from .protocol import DB, PgNotification

comptime _NO_COPY = 0
comptime _COPY_IN = 1
comptime _COPY_OUT = 2

comptime COPY_FLUSH_BYTES = 64 * 1024
"""`copy_in` sends what it was given in CopyData messages of this size."""


struct PgConfig(Copyable, Writable):
    """Where and how to connect.

    Usually built from a URL:

    `postgres://user:password@host:5432/database?sslmode=prefer`

    URL options:

    - `sslmode`, as in libpq: `disable`; `prefer` (default: TLS when the
      server offers it); `require` (TLS or fail); `verify-full` (TLS, and
      the certificate must be trusted and name the host). Only
      `verify-full` stops an active man in the middle.
    - `sslrootcert`: a CA bundle for `verify-full` against a private CA.
    - `connect_timeout_ms` (default 5000) and `timeout_ms`, the longest a
      read or write may wait (default 30000; 0 waits forever).
    - `application_name`: shown in `pg_stat_activity`.
    """

    var host: String
    var port: Int
    var user: String
    var password: String
    var database: String
    var sslmode: String
    var tls: TlsConfig
    var connect_timeout_ms: Int
    var timeout_ms: Int
    var application: String

    def __init__(out self):
        self.host = "127.0.0.1"
        self.port = 5432
        self.user = "postgres"
        self.password = String()
        self.database = String()
        self.sslmode = "prefer"
        self.tls = TlsConfig(verify=TlsVerify.ENCRYPT_ONLY)
        self.connect_timeout_ms = 5_000
        self.timeout_ms = 30_000
        self.application = "dodo"

    @staticmethod
    def from_url(url: String) raises DbError -> PgConfig:
        var parsed = DbUrl.parse(url, 5432)
        if parsed.scheme != "postgres" and parsed.scheme != "postgresql":
            raise DbError.usage(
                DB,
                String(
                    "expected a postgres:// URL, got ", parsed.scheme, "://"
                ),
            )
        var config = PgConfig()
        config.host = parsed.host
        config.port = parsed.port
        if parsed.user != "":
            config.user = parsed.user
        config.password = parsed.password
        config.database = parsed.database
        config.sslmode = parsed.option("sslmode", "prefer")
        if (
            config.sslmode != "disable"
            and config.sslmode != "prefer"
            and config.sslmode != "require"
            and config.sslmode != "verify-full"
        ):
            raise DbError.usage(
                DB,
                String(
                    (
                        "sslmode must be disable, prefer, require or"
                        " verify-full, got '"
                    ),
                    config.sslmode,
                    "'",
                ),
            )
        if config.sslmode == "verify-full":
            config.tls.verify = TlsVerify.REQUIRED
        var root = parsed.option("sslrootcert", "")
        if root != "":
            config.tls.ca_bundle = root
        config.connect_timeout_ms = parsed.int_option(
            "connect_timeout_ms", 5_000
        )
        config.timeout_ms = parsed.int_option("timeout_ms", 30_000)
        config.application = parsed.option("application_name", "dodo")
        return config^

    def write_to[W: Writer](self, mut writer: W):
        writer.write(
            "postgres://",
            self.user,
            "@",
            self.host,
            ":",
            self.port,
            "/",
            self.database,
        )


@fieldwise_init
struct _Message(Movable):
    var tag: Int
    var body: List[UInt8]

    def into_body(deinit self) -> List[UInt8]:
        return self.body^


def pop_notification(
    mut queue: Deque[PgNotification],
) -> Optional[PgNotification]:
    """The oldest notification in `queue`, or None."""
    if not queue:
        return None
    try:
        return queue.popleft()
    except:
        return None


struct PgConnection(Connection):
    """A session with the server. Not safe to share between threads; a
    `Postgres` pool hands each caller its own."""

    comptime Config = PgConfig

    var _stream: DbStream
    var _broken: Bool
    var _tx_status: Int
    """From the last ReadyForQuery: `I` idle, `T` in a transaction, `E`
    in a failed transaction."""
    var server_version: String
    var keep_notifications: Bool
    """Queue the notifications that arrive, for a `PgListener`. Pooled
    connections never listen, so they drop them."""
    var notifications: Deque[PgNotification]
    var _timeout_ms: Int
    var _copy: Int
    """`_COPY_IN` or `_COPY_OUT` while a COPY runs, else `_NO_COPY`."""
    var _copy_pending: List[UInt8]
    """`copy_in` bytes not sent yet, so small writes share a message."""

    def __init__(out self, var stream: DbStream, timeout_ms: Int):
        self._stream = stream^
        self._broken = False
        self._tx_status = ord("I")
        self.server_version = String()
        self.keep_notifications = False
        self.notifications = Deque[PgNotification]()
        self._timeout_ms = timeout_ms
        self._copy = _NO_COPY
        self._copy_pending = List[UInt8]()

    @staticmethod
    def open(config: PgConfig) raises DbError -> PgConnection:
        var stream = DbStream.connect(
            config.host, config.port, config.connect_timeout_ms, DB
        )
        stream.set_timeout(config.timeout_ms)
        if config.sslmode != "disable":
            stream.write(protocol.ssl_request())
            var answer = stream.take(1)
            if Int(answer[0]) == ord("S"):
                stream.start_tls(config.host, config.tls)
            elif Int(answer[0]) == ord("N"):
                if config.sslmode != "prefer":
                    raise DbError.connect(
                        DB,
                        "server does not offer TLS (sslmode="
                        + config.sslmode
                        + ")",
                    )
            else:
                raise DbError.protocol(DB, "unexpected answer to SSLRequest")
        var conn = PgConnection(stream^, config.timeout_ms)
        conn._startup(config)
        return conn^

    # ── Messages ────────────────────────────────────────────────────────────

    def _read(mut self) raises DbError -> _Message:
        """The next message from the server."""
        self._stream.fill(5)
        var length = protocol.frame_length(self._stream.unread()[0:5])
        var tag = Int(self._stream.peek(0))
        self._stream.skip(5)
        var body = self._stream.take(length)
        return _Message(tag, body^)

    def _startup(mut self, config: PgConfig) raises DbError:
        self._stream.write(
            protocol.startup(config.user, config.database, config.application)
        )
        var scram = Optional[ScramClient](None)
        while True:
            var message = self._read()
            var tag = message.tag
            ref body = message.body
            if tag == ord("R"):
                self._authenticate(config, body, scram)
            elif tag == ord("E"):
                var error = protocol.parse_error(body)
                if error.kind == DbError.SERVER:
                    error.kind = DbError.CONNECT
                raise error^
            elif tag == ord("S"):
                self._parameter_status(body)
            elif tag == ord("Z"):
                self._on_ready(body)
                return
            # BackendKeyData ('K') and notices ('N') need no answer.

    def _authenticate(
        mut self,
        config: PgConfig,
        body: List[UInt8],
        mut scram: Optional[ScramClient],
    ) raises DbError:
        if len(body) < 4:
            raise DbError.protocol(DB, "short authentication message")
        var code = (
            (Int(body[0]) << 24)
            | (Int(body[1]) << 16)
            | (Int(body[2]) << 8)
            | Int(body[3])
        )
        if code == 0:
            return
        if code == 3:
            self._stream.write(protocol.password(config.password))
        elif code == 5:
            if len(body) < 8:
                raise DbError.protocol(DB, "short MD5 salt")
            self._stream.write(
                protocol.md5_password(
                    config.user, config.password, Span(body)[4:8]
                )
            )
        elif code == 10:
            var offered = String(from_utf8_lossy=Span(body)[4:])
            if offered.find("SCRAM-SHA-256\0") < 0:
                raise DbError.auth(
                    DB, "server offers no SASL mechanism dodo supports"
                )
            var client = ScramClient(String(), config.password, DB)
            self._stream.write(
                protocol.sasl_initial("SCRAM-SHA-256", client.client_first())
            )
            scram = client^
        elif code == 11:
            if not scram:
                raise DbError.protocol(DB, "SASL continue without SASL start")
            var server_first = String(from_utf8_lossy=Span(body)[4:])
            self._stream.write(
                protocol.sasl_response(scram.value().client_final(server_first))
            )
        elif code == 12:
            if not scram:
                raise DbError.protocol(DB, "SASL final without SASL start")
            scram.value().verify(String(from_utf8_lossy=Span(body)[4:]))
        else:
            raise DbError.auth(
                DB, String("unsupported authentication method ", code)
            )

    def _parameter_status(mut self, body: List[UInt8]) raises DbError:
        var r = protocol.ByteReader(Span(body), DB)
        var name = r.cstr()
        var value = r.cstr()
        if name == "server_version":
            self.server_version = value

    # ── Queries ─────────────────────────────────────────────────────────────

    def query(
        mut self, sql: String, params: List[Param]
    ) raises DbError -> Rows:
        """Run one statement with `$1`-style parameters; return its rows."""
        self._check_usable()
        try:
            self._stream.write(protocol.extended_query(sql, params))
            return self._read_results()
        except e:
            if e.breaks_connection():
                self._broken = True
            raise e^

    def execute(
        mut self, sql: String, params: List[Param]
    ) raises DbError -> Int:
        """Run one statement; return how many rows it changed."""
        return self.query(sql, params).affected

    def execute_script(mut self, sql: String) raises DbError -> Int:
        """Run several `;`-separated statements without parameters, as one
        implicit transaction. Returns the last statement's row count."""
        self._check_usable()
        try:
            self._stream.write(protocol.simple_query(sql))
            return self._read_results().affected
        except e:
            if e.breaks_connection():
                self._broken = True
            raise e^

    # ── COPY ────────────────────────────────────────────────────────────────
    #
    # A COPY runs over the simple query protocol: the server answers the
    # SQL with CopyInResponse or CopyOutResponse, the data flows as
    # CopyData messages, and CommandComplete and ReadyForQuery end it. An
    # error is raised only after ReadyForQuery, so the connection stays
    # usable. `PgCopyIn` and `PgCopyOut` (copy.mojo) drive these steps.

    def copy_in(
        mut self, sql: String, data: Span[UInt8, _]
    ) raises DbError -> Int:
        """Run `COPY ... FROM STDIN` with `data` in the format the SQL
        names (text or CSV); return the number of rows copied."""
        self._copy_in_begin(sql)
        self._copy_write(data)
        return self._copy_in_end()

    def copy_out(mut self, sql: String) raises DbError -> List[UInt8]:
        """Run `COPY ... TO STDOUT`; return everything it wrote."""
        self._copy_out_begin(sql)
        var out = List[UInt8]()
        while True:
            var chunk = self._copy_out_next()
            if not chunk:
                return out^
            out.extend(Span(chunk.value()))

    def copy_in_start(
        mut self, sql: String
    ) raises DbError -> PgCopyIn[origin_of(self)]:
        """Start `COPY ... FROM STDIN`; stream the data through the result."""
        self._copy_in_begin(sql)
        return PgCopyIn(Pointer(to=self))

    def copy_out_start(
        mut self, sql: String
    ) raises DbError -> PgCopyOut[origin_of(self)]:
        """Start `COPY ... TO STDOUT`; read it in chunks from the result."""
        self._copy_out_begin(sql)
        return PgCopyOut(Pointer(to=self))

    def _copy_in_begin(mut self, sql: String) raises DbError:
        self._copy_begin(sql, _COPY_IN)

    def _copy_out_begin(mut self, sql: String) raises DbError:
        self._copy_begin(sql, _COPY_OUT)

    def _copy_begin(mut self, sql: String, direction: Int) raises DbError:
        self._check_usable()
        try:
            self._stream.write(protocol.simple_query(sql))
            self._read_until_copy(direction)
        except e:
            if e.breaks_connection():
                self._broken = True
            raise e^

    def _read_until_copy(mut self, direction: Int) raises DbError:
        """Read the answer to a COPY's SQL up to the start of the data, or
        to ReadyForQuery when it fails."""
        var failure = Optional[DbError](None)
        while True:
            var message = self._read()
            var tag = message.tag
            ref body = message.body
            if tag == ord("G") and direction == _COPY_IN and not failure:
                _ = protocol.parse_copy_response(body)
                self._copy = _COPY_IN
                return
            elif tag == ord("H") and direction == _COPY_OUT and not failure:
                _ = protocol.parse_copy_response(body)
                self._copy = _COPY_OUT
                return
            elif self._refuse_copy(tag, failure):
                pass
            elif tag == ord("E"):
                if not failure:
                    failure = protocol.parse_error(body)
            elif tag == ord("Z"):
                self._on_ready(body)
                if failure:
                    raise failure.take()
                raise DbError.usage(
                    DB, "the SQL ran no COPY with STDIN or STDOUT"
                )
            elif self._on_async(tag, body):
                pass
            elif (
                tag == ord("T")
                or tag == ord("D")
                or tag == ord("C")
                or tag == ord("I")
            ):
                pass  # statements before the COPY
            else:
                raise DbError.protocol(
                    DB, String("unexpected message '", chr(tag), "'")
                )

    def _copy_write(mut self, data: Span[UInt8, _]) raises DbError:
        if self._copy != _COPY_IN:
            raise DbError.usage(DB, "no COPY FROM STDIN is running")
        self._copy_pending.extend(data)
        if len(self._copy_pending) >= COPY_FLUSH_BYTES:
            self._copy_flush()

    def _copy_flush(mut self) raises DbError:
        try:
            var start = 0
            while start < len(self._copy_pending):
                var end = min(start + COPY_FLUSH_BYTES, len(self._copy_pending))
                var chunk = Span(self._copy_pending)[start:end]
                self._stream.write(protocol.copy_data(chunk))
                start = end
            self._copy_pending.clear()
        except e:
            self._broken = True
            raise e^

    def _copy_in_end(mut self) raises DbError -> Int:
        """Send what is left and CopyDone; return the rows copied."""
        if self._copy != _COPY_IN:
            raise DbError.usage(DB, "no COPY FROM STDIN is running")
        self._copy_flush()
        return self._copy_close(protocol.copy_done())

    def _copy_in_fail(mut self, reason: String) raises DbError:
        """End the copy with CopyFail: the server keeps none of it. The
        error the server answers with is the one asked for, so it is
        not raised."""
        if self._copy != _COPY_IN:
            raise DbError.usage(DB, "no COPY FROM STDIN is running")
        var message = protocol.copy_fail(reason)
        self._copy_pending.clear()
        try:
            _ = self._copy_close(message^)
        except e:
            if e.breaks_connection():
                raise e^

    def _copy_close(mut self, var last: List[UInt8]) raises DbError -> Int:
        """Send `last` (CopyDone or CopyFail), then read to ReadyForQuery."""
        self._copy = _NO_COPY
        try:
            self._stream.write(last)
            return self._read_copy_end()
        except e:
            if e.breaks_connection():
                self._broken = True
            raise e^

    def _copy_out_next(mut self) raises DbError -> Optional[List[UInt8]]:
        """The next chunk of a `COPY ... TO STDOUT`, None after the last."""
        if self._copy != _COPY_OUT:
            return None
        try:
            while True:
                var message = self._read()
                var tag = message.tag
                if tag == ord("d"):
                    return message^.into_body()
                if tag == ord("c"):
                    self._copy = _NO_COPY
                    _ = self._read_copy_end()
                    return None
                if tag == ord("E"):
                    # The server stopped mid-copy; no CopyDone comes.
                    self._copy = _NO_COPY
                    var error = protocol.parse_error(message.body)
                    _ = self._read_copy_end()
                    raise error^
                if not self._on_async(tag, message.body):
                    raise DbError.protocol(
                        DB,
                        String("unexpected message '", chr(tag), "' in COPY"),
                    )
        except e:
            self._copy = _NO_COPY
            if e.breaks_connection():
                self._broken = True
            raise e^

    def _copy_out_drain(mut self) raises DbError:
        """Read and drop the rest of a `COPY ... TO STDOUT`."""
        while self._copy_out_next():
            pass

    def _read_copy_end(mut self) raises DbError -> Int:
        """Read CommandComplete and ReadyForQuery after a COPY's data.
        Returns the row count; raises the server's error, if any, after
        ReadyForQuery."""
        var rows = 0
        var counted = False
        var failure = Optional[DbError](None)
        while True:
            var message = self._read()
            var tag = message.tag
            ref body = message.body
            if tag == ord("C"):
                # Statements after the COPY in the same SQL send their own.
                if not counted:
                    rows = protocol.parse_command_tag(body)
                    counted = True
            elif tag == ord("E"):
                if not failure:
                    failure = protocol.parse_error(body)
            elif tag == ord("Z"):
                self._on_ready(body)
                if failure:
                    raise failure.take()
                return rows
            elif self._on_async(tag, body):
                pass
            elif self._refuse_copy(tag, failure):
                pass
            elif tag == ord("T") or tag == ord("D") or tag == ord("I"):
                pass  # statements after the COPY
            else:
                raise DbError.protocol(
                    DB, String("unexpected message '", chr(tag), "'")
                )

    def _read_results(mut self) raises DbError -> Rows:
        var rows = Rows()
        var oids = List[Int]()
        var failure = Optional[DbError](None)
        while True:
            var message = self._read()
            var tag = message.tag
            ref body = message.body
            if tag == ord("D"):
                if not failure:
                    protocol.parse_data_row(body, oids, rows)
            elif tag == ord("T"):
                # A script returns one description per statement; keep the
                # last result set, as psql shows the last one.
                rows = Rows()
                oids = protocol.parse_row_description(body, rows)
            elif tag == ord("C"):
                rows.affected = protocol.parse_command_tag(body)
            elif tag == ord("E"):
                if not failure:
                    failure = protocol.parse_error(body)
            elif tag == ord("Z"):
                self._on_ready(body)
                if failure:
                    raise failure.take()
                return rows^
            elif self._on_async(tag, body):
                pass
            elif self._refuse_copy(tag, failure):
                pass
            elif (
                tag == ord("1")
                or tag == ord("2")
                or tag == ord("n")
                or tag == ord("I")
                or tag == ord("s")
            ):
                pass
            else:
                raise DbError.protocol(
                    DB, String("unexpected message '", chr(tag), "'")
                )

    def _refuse_copy(
        mut self, tag: Int, mut failure: Optional[DbError]
    ) raises DbError -> Bool:
        """Turn down a COPY the caller did not start with copy_in or
        copy_out (in a script, say) and drop its data. False when `tag`
        is not part of one."""
        if tag == ord("G"):
            # The server waits for data; CopyFail ends it, keeping nothing.
            self._stream.write(protocol.copy_fail("not run through copy_in"))
            if not failure:
                failure = _use_copy("copy_in")
            return True
        if tag == ord("H"):
            if not failure:
                failure = _use_copy("copy_out")
            return True
        return tag == ord("d") or tag == ord("c")

    def _on_async(mut self, tag: Int, body: List[UInt8]) raises DbError -> Bool:
        """Handle a message the server may send at any time. False when
        `tag` is not one of them."""
        if tag == ord("A"):
            if self.keep_notifications:
                self.notifications.append(protocol.parse_notification(body))
            return True
        if tag == ord("S"):
            self._parameter_status(body)
            return True
        return tag == ord("N")

    def _on_ready(mut self, body: List[UInt8]):
        """Keep the transaction status a ReadyForQuery carries."""
        if len(body) > 0:
            self._tx_status = Int(body[0])
        else:
            self._tx_status = ord("I")

    def _check_usable(self) raises DbError:
        if self._broken:
            raise DbError.io(DB, "connection is broken by an earlier error")
        if self._copy != _NO_COPY:
            raise DbError.usage(DB, "a COPY is running; finish it first")

    # ── LISTEN/NOTIFY ───────────────────────────────────────────────────────

    def next_notification(
        mut self, timeout_ms: Int
    ) raises DbError -> Optional[PgNotification]:
        """The next notification, waiting at most `timeout_ms`; None when
        none came. Needs `keep_notifications`."""
        self._check_usable()
        try:
            var found = self._wait_notification(timeout_ms)
            self._stream.set_timeout(self._timeout_ms)
            return found^
        except e:
            if e.breaks_connection():
                self._broken = True
            raise e^

    def _wait_notification(
        mut self, timeout_ms: Int
    ) raises DbError -> Optional[PgNotification]:
        var deadline = monotonic_now_ms() + timeout_ms
        while not self.notifications:
            # Nothing is consumed until a whole message is buffered, so a
            # timeout halfway through one loses nothing.
            if not self._stream.fill_by(5, deadline):
                return None
            var header = self._stream.unread()[0:5]
            var length = protocol.frame_length(header)
            if not self._stream.fill_by(5 + length, deadline):
                return None
            var message = self._read()
            var tag = message.tag
            ref body = message.body
            if tag == ord("E"):
                # Between queries this is the server ending the session
                # (shutdown, pg_terminate_backend).
                var error = protocol.parse_error(body)
                error.kind = DbError.IO
                raise error^
            if not self._on_async(tag, body):
                raise DbError.protocol(
                    DB, String("unexpected message '", chr(tag), "'")
                )
        return pop_notification(self.notifications)

    def copy_running(self) -> Bool:
        return self._copy != _NO_COPY

    def in_transaction(self) -> Bool:
        return self._tx_status != ord("I")

    # ── Pool hooks ──────────────────────────────────────────────────────────

    def ping(mut self) -> Bool:
        if self._broken:
            return False
        try:
            self._stream.write(protocol.sync())
            var message = self._read()
            if message.tag != ord("Z"):
                self._broken = True
                return False
            return True
        except:
            self._broken = True
            return False

    def broken(self) -> Bool:
        return self._broken

    def reset(mut self) -> Bool:
        if self._copy != _NO_COPY:
            return False
        if self._tx_status == ord("I"):
            return True
        try:
            _ = self.execute_script("ROLLBACK")
            return self._tx_status == ord("I")
        except:
            return False

    def close(mut self):
        if not self._broken:
            try:
                self._stream.write(protocol.terminate())
            except:
                pass
        self._broken = True
        self._stream.close()


def _use_copy(method: String) -> DbError:
    return DbError.usage(
        DB, String("run COPY with STDIN or STDOUT through ", method)
    )
