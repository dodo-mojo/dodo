"""LISTEN/NOTIFY and COPY in dodo.db.postgres, with no database.

The messages are checked on bytes. The listener and the copy steps run
against a fake server in a forked child that sends exactly what a test
needs: a message split across a timeout, a connection that drops, an
error in the middle of a COPY.
"""

from std.collections import Optional
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from dodo.db import DbError
from dodo.db._bytes import put_be, put_cstr
from dodo.db.postgres import PgConfig, PgConnection, PgEvent, PgListener
from dodo.db.postgres import protocol as pg
from dodo.db.postgres.listener import can_retry, next_backoff_ms
from dodo.net import SocketAddr
from dodo.runtime._libc_time import monotonic_now_ms
from dodo.tcp import TcpListener, TcpStream
from dodo.utils import SIGKILL, exit, fork, kill, usleep, waitpid


def bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def expect_error(kind: Int, why: String, error: Optional[DbError]) raises:
    assert_true(Bool(error), why)
    assert_equal(error.value().kind, kind, why)


# ── Messages ────────────────────────────────────────────────────────────────


def message(tag: String, body: List[UInt8]) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(tag.as_bytes()[0])
    put_be(out, len(body) + 4, 4)
    out.extend(Span(body))
    return out^


def notification(pid: Int, channel: String, payload: String) -> List[UInt8]:
    var body = List[UInt8]()
    put_be(body, pid, 4)
    put_cstr(body, channel)
    put_cstr(body, payload)
    return message("A", body)


def error_response(severity: String, code: String, text: String) -> List[UInt8]:
    var body = List[UInt8]()
    body.append(UInt8(ord("S")))
    put_cstr(body, severity)
    body.append(UInt8(ord("C")))
    put_cstr(body, code)
    body.append(UInt8(ord("M")))
    put_cstr(body, text)
    body.append(0)
    return message("E", body)


def copy_response(tag: String) -> List[UInt8]:
    """CopyInResponse (`G`) or CopyOutResponse (`H`): text, one column."""
    return message(tag, [0, 0, 1, 0, 0])


def complete(tag: String) -> List[UInt8]:
    var body = List[UInt8]()
    put_cstr(body, tag)
    return message("C", body)


def ready() -> List[UInt8]:
    return message("Z", [UInt8(ord("I"))])


def body_of(framed: List[UInt8]) -> List[UInt8]:
    return List[UInt8](Span(framed)[5:])


def test_parse_notification() raises:
    var body = body_of(notification(4242, "jobs", "héllo 🦤"))
    var note = pg.parse_notification(Span(body))
    assert_equal(note.sender_pid, 4242)
    assert_equal(note.channel, "jobs")
    assert_equal(note.payload, "héllo 🦤")
    var empty = pg.parse_notification(Span(body_of(notification(1, "c", ""))))
    assert_equal(empty.payload, "")
    # Every cut of the body is refused, never read past.
    for cut in range(len(body)):
        var failure = Optional[DbError](None)
        try:
            _ = pg.parse_notification(Span(body)[:cut])
        except e:
            failure = e^
        expect_error(DbError.PROTOCOL, String("cut at ", cut), failure)
    var longer = body.copy()
    longer.append(7)
    var failure = Optional[DbError](None)
    try:
        _ = pg.parse_notification(Span(longer))
    except e:
        failure = e^
    expect_error(DbError.PROTOCOL, "bytes after the payload", failure)


def parse_copy(body: List[UInt8]) raises -> Optional[DbError]:
    try:
        _ = pg.parse_copy_response(Span(body))
        return None
    except e:
        return e^


def test_parse_copy_response() raises:
    var text = pg.parse_copy_response(Span(body_of(copy_response("G"))))
    assert_false(text.binary)
    assert_equal(text.columns, 1)
    var binary: List[UInt8] = [1, 0, 2, 0, 1, 0, 1]
    var parsed = pg.parse_copy_response(Span(binary))
    assert_true(parsed.binary)
    assert_equal(parsed.columns, 2)
    var no_columns: List[UInt8] = [0, 0, 0]
    assert_equal(pg.parse_copy_response(Span(no_columns)).columns, 0)
    var bad_format: List[UInt8] = [2, 0, 0]
    expect_error(DbError.PROTOCOL, "format 2", parse_copy(bad_format))
    var bad_column: List[UInt8] = [0, 0, 1, 0, 9]
    expect_error(DbError.PROTOCOL, "column format 9", parse_copy(bad_column))
    var short: List[UInt8] = [0, 0, 2, 0, 0]
    expect_error(DbError.PROTOCOL, "two columns, one format", parse_copy(short))
    var longer: List[UInt8] = [0, 0, 1, 0, 0, 0]
    expect_error(DbError.PROTOCOL, "a byte too many", parse_copy(longer))
    expect_error(DbError.PROTOCOL, "empty", parse_copy(List[UInt8]()))


def test_copy_messages() raises:
    var data = pg.copy_data(Span(bytes_of("1\tada\n")))
    assert_equal(Int(data[0]), ord("d"))
    assert_equal(pg.frame_length(Span(data)[0:5]), 6)
    assert_equal(String(from_utf8_lossy=Span(data)[5:]), "1\tada\n")
    var done = pg.copy_done()
    assert_equal(len(done), 5)
    assert_equal(Int(done[0]), ord("c"))
    var fail = pg.copy_fail("stop")
    assert_equal(Int(fail[0]), ord("f"))
    assert_equal(String(from_utf8_lossy=Span(fail)[5:]), "stop\0")
    var failure = Optional[DbError](None)
    try:
        _ = pg.copy_fail("st\0op")
    except e:
        failure = e^
    expect_error(DbError.USAGE, "NUL in a CopyFail reason", failure)


def quote(name: String) raises -> Optional[DbError]:
    try:
        _ = pg.quote_channel(name)
        return None
    except e:
        return e^


def test_quote_channel() raises:
    assert_equal(pg.quote_channel("jobs"), '"jobs"')
    assert_equal(pg.quote_channel("Jobs Done"), '"Jobs Done"')
    assert_equal(pg.quote_channel('a"b'), '"a""b"')
    assert_equal(
        pg.quote_channel('x"; drop table t; --'), '"x""; drop table t; --"'
    )
    assert_equal(pg.quote_channel("canal-ñ"), '"canal-ñ"')
    var longest = String()
    for _ in range(63):
        longest += "c"
    assert_equal(pg.quote_channel(longest), '"' + longest + '"')
    expect_error(DbError.USAGE, "64 bytes", quote(longest + "c"))
    expect_error(DbError.USAGE, "empty", quote(""))
    expect_error(DbError.USAGE, "NUL", quote("a\0b"))


def test_payload_limit() raises:
    var payload = String()
    for _ in range(7999):
        payload += "x"
    pg.check_payload(payload)
    pg.check_payload("")
    var failure = Optional[DbError](None)
    try:
        pg.check_payload(payload + "x")
    except e:
        failure = e^
    expect_error(DbError.USAGE, "8000 bytes", failure)


def test_retry_rules() raises:
    assert_true(can_retry(DbError.io("postgres", "closed")))
    assert_true(can_retry(DbError.connect("postgres", "refused")))
    assert_true(can_retry(DbError.protocol("postgres", "bad length")))
    assert_false(can_retry(DbError.auth("postgres", "bad password")))
    assert_false(can_retry(DbError.server("postgres", "42601", "syntax")))
    assert_false(can_retry(DbError.usage("postgres", "bad url")))
    assert_equal(next_backoff_ms(100), 200)
    assert_equal(next_backoff_ms(2_000), 4_000)
    assert_equal(next_backoff_ms(4_000), 5_000)
    assert_equal(next_backoff_ms(5_000), 5_000)


# ── The fake server ─────────────────────────────────────────────────────────


@fieldwise_init
struct Received(Movable):
    var tag: Int
    var body: List[UInt8]

    def text(self) -> String:
        """The body as a C string, without its NUL."""
        var end = len(self.body)
        if end > 0 and self.body[end - 1] == 0:
            end -= 1
        return String(from_utf8_lossy=Span(self.body)[:end])


struct Peer(Movable):
    """The fake server's side of one connection."""

    var stream: TcpStream

    def __init__(out self, var stream: TcpStream):
        self.stream = stream^

    def take(mut self, n: Int) raises -> List[UInt8]:
        var out = List[UInt8](length=n, fill=0)
        if n > 0:
            self.stream.read_exact(out.unsafe_ptr(), n)
        return out^

    def be32(mut self) raises -> Int:
        var b = self.take(4)
        return (
            (Int(b[0]) << 24) | (Int(b[1]) << 16) | (Int(b[2]) << 8) | Int(b[3])
        )

    def accept_startup(mut self) raises:
        var length = self.be32()
        _ = self.take(length - 4)

    def handshake(mut self) raises:
        self.accept_startup()
        self.send(message("R", [0, 0, 0, 0]))
        self.send(ready())

    def next(mut self) raises -> Received:
        var tag = Int(self.take(1)[0])
        var length = self.be32()
        return Received(tag, self.take(length - 4))

    def query(mut self) raises -> String:
        var got = self.next()
        if got.tag != ord("Q"):
            raise Error("expected a query, got " + chr(got.tag))
        return got.text()

    def answer(mut self, tag: String) raises:
        """Read one query and answer it with CommandComplete."""
        _ = self.query()
        self.send(complete(tag))
        self.send(ready())

    def answer_whether(mut self, ok: Bool) raises:
        """Read one query and answer `SET 1` when `ok`, else `SET 0`, so
        the client learns what the server saw before it."""
        if ok:
            self.answer("SET 1")
        else:
            self.answer("SET 0")

    def send(self, data: List[UInt8]) raises:
        self.stream.write_all(Span(data))

    def stay_open(self):
        """Keep the connection open until the test kills this process.
        A plain `usleep` would not: Mojo closes the peer after its last
        use, before the sleep."""
        usleep(10_000_000)


def fake_url(port: Int) -> String:
    return String(
        "postgres://dodo@127.0.0.1:",
        port,
        "/dodo?sslmode=disable&connect_timeout_ms=1000&timeout_ms=3000",
    )


def start_fake[
    serve: def(var TcpListener) raises thin -> None
]() raises -> Tuple[Int, Int]:
    """Fork a child that runs `serve`; return its pid and port."""
    var lis = TcpListener.bind(SocketAddr.localhost(0))
    var port = Int(lis.local_addr().port)
    var pid = fork()
    if pid == 0:
        try:
            serve(lis^)
        except:
            pass
        exit()
    return (pid, port)


def stop_fake(pid: Int):
    _ = kill(pid, SIGKILL)
    waitpid(pid)


def expect_event(event: PgEvent, kind: Int, payload: String = "") raises:
    assert_equal(event.kind, kind, String(event))
    assert_equal(event.payload, payload, String(event))


# ── The listener ────────────────────────────────────────────────────────────


def serve_split(var lis: TcpListener) raises:
    var peer = Peer(lis.accept())
    peer.handshake()
    peer.answer("LISTEN")
    var note = notification(7, "jobs", "split")
    peer.send(List[UInt8](Span(note)[:3]))
    usleep(300_000)
    peer.send(List[UInt8](Span(note)[3:12]))
    usleep(300_000)
    peer.send(List[UInt8](Span(note)[12:]))
    peer.stay_open()


def test_wait_keeps_a_message_split_across_timeouts() raises:
    var fake = start_fake[serve_split]()
    var listener = PgListener(fake_url(fake[1]))
    listener.listen("jobs")
    # Half a header, then half a body: both time out and lose nothing.
    expect_event(listener.wait(150), PgEvent.TIMEOUT)
    expect_event(listener.wait(300), PgEvent.TIMEOUT)
    var event = listener.wait(3_000)
    stop_fake(fake[0])
    expect_event(event, PgEvent.NOTIFICATION, "split")
    assert_equal(event.channel, "jobs")
    assert_equal(event.sender_pid, 7)


def serve_trickle(var lis: TcpListener) raises:
    var peer = Peer(lis.accept())
    peer.handshake()
    peer.answer("LISTEN")
    var note = notification(7, "jobs", "trickle")
    # The header at once, so one read of the body sees every byte come in.
    peer.send(List[UInt8](Span(note)[:5]))
    for i in range(5, len(note)):
        usleep(50_000)
        peer.send(List[UInt8](Span(note)[i : i + 1]))
    peer.stay_open()


def test_wait_ends_on_time_while_bytes_trickle_in() raises:
    var fake = start_fake[serve_trickle]()
    var listener = PgListener(fake_url(fake[1]))
    listener.listen("jobs")
    # A byte comes every 50 ms, so no single read ever times out; the
    # wait as a whole still must.
    var started = monotonic_now_ms()
    var first = listener.wait(200)
    var waited = monotonic_now_ms() - started
    var event = listener.wait(5_000)
    stop_fake(fake[0])
    expect_event(first, PgEvent.TIMEOUT)
    assert_true(waited < 600, String("waited ", waited, " ms"))
    expect_event(event, PgEvent.NOTIFICATION, "trickle")


def serve_drops(var lis: TcpListener) raises:
    var first = Peer(lis.accept())
    first.handshake()
    first.answer("LISTEN")
    usleep(100_000)
    first.stream.close()
    # Like pg_terminate_backend: a FATAL error, then the socket closes.
    var second = Peer(lis.accept())
    second.handshake()
    second.answer("LISTEN")
    second.send(error_response("FATAL", "57P01", "terminating connection"))
    second.stream.close()
    var third = Peer(lis.accept())
    third.handshake()
    var sql = third.query()
    third.send(complete("LISTEN"))
    third.send(ready())
    if sql == 'LISTEN "jobs"':
        third.send(notification(9, "jobs", "back"))
    else:
        third.send(notification(9, "jobs", "wrong sql: " + sql))
    third.stay_open()


def test_wait_reconnects_and_listens_again() raises:
    var fake = start_fake[serve_drops]()
    var listener = PgListener(fake_url(fake[1]))
    listener.listen("jobs")
    var started = monotonic_now_ms()
    var closed = listener.wait(3_000)
    var waited = monotonic_now_ms() - started
    var terminated = listener.wait(3_000)
    var back = listener.wait(3_000)
    stop_fake(fake[0])
    expect_event(closed, PgEvent.RECONNECTED)
    assert_true(
        waited >= 90,
        String("reconnected after ", waited, " ms, before the backoff"),
    )
    expect_event(terminated, PgEvent.RECONNECTED)
    expect_event(back, PgEvent.NOTIFICATION, "back")


def serve_in_order(var lis: TcpListener) raises:
    var first = Peer(lis.accept())
    first.handshake()
    _ = first.query()
    first.send(notification(1, "a", "1"))
    first.send(complete("LISTEN"))
    first.send(ready())
    _ = first.query()
    first.send(complete("LISTEN"))
    first.send(notification(1, "b", "2"))
    first.send(ready())
    first.send(notification(1, "a", "3"))
    # The connection breaks while LISTEN c reads its result.
    _ = first.query()
    first.send(notification(1, "a", "4"))
    usleep(100_000)
    first.stream.close()
    var second = Peer(lis.accept())
    second.handshake()
    var listened = String()
    for _ in range(3):
        listened += second.query() + ";"
        second.send(complete("LISTEN"))
        second.send(ready())
    second.send(notification(2, "c", listened))
    second.stay_open()


def test_wait_returns_notifications_in_order() raises:
    var fake = start_fake[serve_in_order]()
    var listener = PgListener(fake_url(fake[1]))
    listener.listen("a")
    listener.listen("b")
    var events = List[PgEvent]()
    for _ in range(3):
        events.append(listener.wait(3_000))
    listener.listen("c")
    for _ in range(3):
        events.append(listener.wait(3_000))
    stop_fake(fake[0])
    expect_event(events[0], PgEvent.NOTIFICATION, "1")
    expect_event(events[1], PgEvent.NOTIFICATION, "2")
    expect_event(events[2], PgEvent.NOTIFICATION, "3")
    expect_event(events[3], PgEvent.NOTIFICATION, "4")
    expect_event(events[4], PgEvent.RECONNECTED)
    expect_event(
        events[5], PgEvent.NOTIFICATION, 'LISTEN "a";LISTEN "b";LISTEN "c";'
    )


def serve_refuses_password(var lis: TcpListener) raises:
    var first = Peer(lis.accept())
    first.handshake()
    first.answer("LISTEN")
    first.stream.close()
    var second = Peer(lis.accept())
    second.accept_startup()
    second.send(
        error_response("FATAL", "28P01", "password authentication failed")
    )
    second.stay_open()


def test_wait_raises_when_reconnecting_cannot_work() raises:
    var fake = start_fake[serve_refuses_password]()
    var listener = PgListener(fake_url(fake[1]))
    listener.listen("jobs")
    var failure = Optional[DbError](None)
    try:
        _ = listener.wait(3_000)
    except e:
        failure = e^
    stop_fake(fake[0])
    expect_error(DbError.AUTH, "a refused password is not retried", failure)


def serve_goes_away(var lis: TcpListener) raises:
    var port = lis.local_addr().port
    var first = Peer(lis.accept())
    first.handshake()
    first.answer("LISTEN")
    first.stream.close()
    lis.close()
    usleep(600_000)
    var again = TcpListener.bind(SocketAddr.localhost(port))
    var second = Peer(again.accept())
    second.handshake()
    second.answer("LISTEN")
    second.stay_open()


def test_wait_times_out_while_the_server_is_away() raises:
    var fake = start_fake[serve_goes_away]()
    var listener = PgListener(fake_url(fake[1]))
    listener.listen("jobs")
    var started = monotonic_now_ms()
    var away = listener.wait(300)
    var waited = monotonic_now_ms() - started
    var back = listener.wait(2_000)
    stop_fake(fake[0])
    expect_event(away, PgEvent.TIMEOUT)
    assert_true(waited < 1_000, String("waited ", waited, " ms for 300"))
    expect_event(back, PgEvent.RECONNECTED)


def test_first_connection_errors_are_raised() raises:
    var failure = Optional[DbError](None)
    try:
        _ = PgListener(
            "postgres://dodo@127.0.0.1:1/dodo?sslmode=disable"
            "&connect_timeout_ms=500"
        )
    except e:
        failure = e^
    expect_error(DbError.CONNECT, "nothing listens on port 1", failure)


def expect_closed(mut listener: PgListener) raises:
    var calls = List[String]()
    try:
        _ = listener.wait(10)
    except e:
        calls.append(String(e.kind == DbError.USAGE))
    try:
        listener.listen("jobs")
    except e:
        calls.append(String(e.kind == DbError.USAGE))
    try:
        listener.unlisten("jobs")
    except e:
        calls.append(String(e.kind == DbError.USAGE))
    try:
        listener.unlisten_all()
    except e:
        calls.append(String(e.kind == DbError.USAGE))
    assert_equal(len(calls), 4, "every call on a closed listener raises")
    for answer in calls:
        assert_equal(answer, "True")


def test_a_closed_listener_stays_closed() raises:
    var fake = start_fake[serve_split]()
    var listener = PgListener(fake_url(fake[1]))
    listener.close()
    expect_closed(listener)
    stop_fake(fake[0])


# ── COPY ────────────────────────────────────────────────────────────────────


comptime COPY_BYTES = 100_000


def serve_copies(var lis: TcpListener) raises:
    var peer = Peer(lis.accept())
    peer.handshake()

    # 1: many small writes arrive whole and in few messages.
    _ = peer.query()
    peer.send(copy_response("G"))
    var received = List[UInt8]()
    var messages = 0
    while True:
        var got = peer.next()
        if got.tag == ord("c"):
            break
        received.extend(Span(got.body))
        messages += 1
    var intact = len(received) == COPY_BYTES and messages <= 3
    for i in range(len(received)):
        if Int(received[i]) != i % 251:
            intact = False
    if intact:
        peer.send(complete(String("COPY ", COPY_BYTES)))
    else:
        peer.send(complete(String("COPY ", messages)))
    peer.send(ready())

    # 2: abort sends CopyFail with the reason.
    _ = peer.query()
    peer.send(copy_response("G"))
    var fail = peer.next()
    peer.send(
        error_response(
            "ERROR", "57014", "COPY from stdin failed: " + fail.text()
        )
    )
    peer.send(ready())
    peer.answer_whether(fail.tag == ord("f") and fail.text() == "stop")

    # 3: a bad row fails the copy after CopyDone.
    _ = peer.query()
    peer.send(copy_response("G"))
    while peer.next().tag != ord("c"):
        pass
    peer.send(error_response("ERROR", "22P02", "invalid input syntax"))
    peer.send(ready())
    peer.answer("SET")

    # 4: copy out, with a notice in the middle.
    _ = peer.query()
    peer.send(copy_response("H"))
    peer.send(message("d", bytes_of("a\n")))
    peer.send(message("N", [0]))
    peer.send(message("d", bytes_of("b\n")))
    peer.send(message("c", List[UInt8]()))
    peer.send(complete("COPY 2"))
    peer.send(ready())

    # 5: copy out cut short by an error.
    _ = peer.query()
    peer.send(copy_response("H"))
    peer.send(message("d", bytes_of("x\n")))
    peer.send(error_response("ERROR", "57014", "canceling statement"))
    peer.send(ready())
    peer.answer("SET")

    # 6: COPY FROM STDIN through execute_script is turned down.
    _ = peer.query()
    peer.send(copy_response("G"))
    var refused = peer.next()
    peer.send(error_response("ERROR", "57014", "COPY from stdin failed"))
    peer.send(ready())
    peer.answer_whether(refused.tag == ord("f"))

    # 7: a copy dropped without finish aborts.
    _ = peer.query()
    peer.send(copy_response("G"))
    var dropped = peer.next()
    peer.send(error_response("ERROR", "57014", "COPY from stdin failed"))
    peer.send(ready())
    peer.answer_whether(dropped.tag == ord("f"))
    peer.stay_open()


def run_copies(mut conn: PgConnection) raises:
    var copy = conn.copy_in_start("copy t from stdin")
    var chunk = List[UInt8](capacity=100)
    for i in range(COPY_BYTES):
        chunk.append(UInt8(i % 251))
        if len(chunk) == 100:
            copy.write(Span(chunk))
            chunk.clear()
    assert_equal(
        copy.finish(), COPY_BYTES, "bytes arrived intact, in few messages"
    )
    var failure = Optional[DbError](None)
    try:
        copy.write("late")
    except e:
        failure = e^
    expect_error(DbError.USAGE, "write after finish", failure)
    failure = None
    try:
        _ = copy.finish()
    except e:
        failure = e^
    expect_error(DbError.USAGE, "finish twice", failure)

    var aborted = conn.copy_in_start("copy t from stdin")
    aborted.write("1\n")
    aborted.abort("stop")
    assert_equal(
        conn.execute_script("set a = 1"), 1, "CopyFail with the reason"
    )

    var bad = conn.copy_in_start("copy t from stdin")
    bad.write("x\n")
    failure = None
    try:
        _ = bad.finish()
    except e:
        failure = e^
    expect_error(DbError.SERVER, "bad row", failure)
    assert_equal(failure.value().code, "22P02")
    _ = conn.execute_script("set b = 2")

    assert_equal(
        String(from_utf8_lossy=Span(conn.copy_out("copy t to stdout"))),
        "a\nb\n",
    )

    var out = conn.copy_out_start("copy t to stdout")
    assert_equal(String(from_utf8_lossy=Span(out.next_chunk().value())), "x\n")
    failure = None
    try:
        _ = out.next_chunk()
    except e:
        failure = e^
    expect_error(DbError.SERVER, "error mid copy out", failure)
    assert_false(Bool(out.next_chunk()), "nothing after the error")
    _ = conn.execute_script("set c = 3")

    failure = None
    try:
        _ = conn.execute_script("copy t from stdin")
    except e:
        failure = e^
    expect_error(DbError.USAGE, "COPY through execute_script", failure)
    assert_equal(conn.execute_script("set d = 4"), 1, "CopyFail sent")

    drop_a_copy(conn)
    assert_equal(conn.execute_script("set e = 5"), 1, "CopyFail on drop")


def drop_a_copy(mut conn: PgConnection) raises:
    var copy = conn.copy_in_start("copy t from stdin")
    copy.write("1\n")


def test_copy_steps() raises:
    var fake = start_fake[serve_copies]()
    var conn = PgConnection.open(PgConfig.from_url(fake_url(fake[1])))
    try:
        run_copies(conn)
    except e:
        stop_fake(fake[0])
        raise e^
    stop_fake(fake[0])
    assert_false(conn.broken())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
