"""``LoopClient`` over HTTP/2: calls share one connection through ALPN
``h2`` and through h2c, wait for a stream past the server's limit, and
are sent again only when that is safe (ADR-0006)."""

from std.testing import TestSuite, assert_equal, assert_true

from dodo.http import (
    CallError,
    Calls,
    Http2Config,
    HttpServer,
    Request,
    Response,
    Router,
    ok,
)
from dodo.http._loop_calls.client import CallLimits, LoopClient, _cn
from dodo.http._loop_calls.task import CallTask, task_free, task_new, task_ptr
from dodo.http._server.config import ServerConfig
from dodo.net import IpAddr, SocketAddr
from dodo.runtime import Reactor
from dodo.runtime._libc_time import monotonic_now_ms
from dodo.runtime.event import Event
from dodo.tcp import TcpListener, TcpStream
from dodo.testing import fork_server, kill_forked_server
from dodo.tls.config import TlsConfig
from dodo.utils import SIGKILL, exit, fork, kill, usleep, waitpid


def _backend() raises -> Router:
    var r = Router()
    r.get("/a", _a)
    r.get("/hop", _hop)
    r.get("/slow", _slow)
    r.post("/echo", _echo)
    r.get("/port", _port)
    return r^


def _port(req: Request) raises -> Response:
    """The caller's source port: one value means one connection."""
    return ok(String(req.peer.port))


def _a(req: Request) raises -> Response:
    return ok("A:" + req.url)


def _hop(req: Request) raises -> Response:
    var resp = Response(status=302)
    resp.headers.set("Location", "/a")
    return resp^


def _slow(req: Request) raises -> Response:
    usleep(400_000)
    return ok("slow")


def _echo(req: Request) raises -> Response:
    return ok(String(unsafe_from_utf8=Span(req.body)))


def _limits(idle_ms: Int = 4_000) -> CallLimits:
    return CallLimits(64, 16, idle_ms, 0, 64)


def _round(
    mut client: LoopClient, mut reactor: Reactor, var calls: Calls
) raises -> List[String]:
    """Run one round on ``client``. Each reply comes back as
    ``status:body`` or ``!kind:message``."""
    var task = task_new(CallTask(Request.test_get("/"), calls^, 0, 0))
    client.submit(task)
    assert_true(_spin(client, reactor, 5_000, True), "the round never ended")
    var out = List[String]()
    var tp = task_ptr(task)
    for i in range(len(tp[].slots)):
        ref reply = tp[].slots[i].value()
        if reply.failed():
            out.append(String("!", reply.error, ":", reply.message))
        else:
            out.append(String(reply.status, ":", reply.text()))
    task_free(task)
    return out^


def _spin(
    mut client: LoopClient,
    mut reactor: Reactor,
    wait_ms: Int,
    until_ready: Bool,
) raises -> Bool:
    """Drive the client the way the worker loop does, for ``wait_ms`` or
    until a task is ready. True when one was."""
    var events = List[Event]()
    var start = monotonic_now_ms()
    while monotonic_now_ms() - start < wait_ms:
        client.run(reactor)
        if until_ready and len(client.ready) > 0:
            _ = client.take_ready()
            return True
        _ = reactor.poll(client.next_timeout_ms(20), events)
        for i in range(len(events)):
            if events[i].is_wakeup():
                continue
            var fd = Int(events[i].token)
            if client.owns(fd):
                client.on_event(
                    fd,
                    events[i].is_readable(),
                    events[i].is_writable(),
                    reactor,
                )
    return False


def _tls_server(h2: Bool) raises -> HttpServer:
    var alpn = List[String]()
    if h2:
        alpn.append("h2")
    alpn.append("http/1.1")
    return HttpServer.bind_tls(
        SocketAddr(IpAddr.parse("127.0.0.1"), 0),
        "tests/certs/server.crt",
        "tests/certs/server.key",
        alpn=alpn^,
    )


def _trusted() -> TlsConfig:
    return TlsConfig(ca_bundle="tests/certs/ca.crt")


def test_https_calls_share_one_http2_connection() raises:
    var srv = _tls_server(True)
    var base = String("https://localhost:", Int(srv.local_addr().port))
    var pid = fork_server(srv^, _backend())
    var first: List[String]
    var second: List[String]
    var conns_first: Int
    var conns_second: Int
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_tls(_trusted())
        _ = calls.get(base + "/a?x=1")
        _ = calls.get(base + "/port")
        _ = calls.post(base + "/echo", "hi")
        _ = calls.get(base + "/port")
        first = _round(client, reactor, calls^)
        conns_first = len(client.conns)
        var again = Calls()
        again.use_tls(_trusted())
        _ = again.get(base + "/hop")
        _ = again.get(base + "/port")
        second = _round(client, reactor, again^)
        conns_second = len(client.conns)
        client.close(reactor)
    finally:
        kill_forked_server(pid)
    assert_equal(first[0], "200:A:/a?x=1")
    assert_equal(first[2], "200:hi")
    assert_equal(first[1], first[3], "the calls used two connections")
    assert_equal(second[0], "200:A:/a")
    assert_equal(second[1], first[1], "the next round used a new connection")
    assert_equal(conns_first, 1)
    assert_equal(conns_second, 1)


def test_https_falls_back_to_http1_after_one_handshake() raises:
    var h1 = _tls_server(False)
    var h1_base = String("https://localhost:", Int(h1.local_addr().port))
    var h1_pid = fork_server(h1^, _backend())
    var h2 = _tls_server(True)
    var h2_base = String("https://localhost:", Int(h2.local_addr().port))
    var h2_pid = fork_server(h2^, _backend())
    var plain: List[String]
    var forced: List[String]
    var plain_conns: Int
    var forced_conns: Int
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_tls(_trusted())
        for i in range(3):
            _ = calls.get(String(h1_base, "/a?n=", i))
        plain = _round(client, reactor, calls^)
        plain_conns = len(client.conns)
        client.close(reactor)
        # A call that offers only http/1.1 gets it from an h2 server.
        var other = LoopClient(_limits())
        var only_h1 = _trusted()
        only_h1.alpn.append("http/1.1")
        var asked = Calls()
        asked.use_tls(only_h1)
        for i in range(3):
            _ = asked.get(String(h2_base, "/a?n=", i))
        forced = _round(other, reactor, asked^)
        forced_conns = len(other.conns)
        other.close(reactor)
    finally:
        kill_forked_server(h1_pid)
        kill_forked_server(h2_pid)
    for i in range(3):
        assert_equal(plain[i], String("200:A:/a?n=", i))
        assert_equal(forced[i], String("200:A:/a?n=", i))
    assert_equal(plain_conns, 3)
    assert_equal(forced_conns, 3)


def test_h2c_calls_share_one_connection() raises:
    var srv = HttpServer.bind(SocketAddr.localhost(0))
    var base = String("http://localhost:", Int(srv.local_addr().port))
    var pid = fork_server(srv^, _backend())
    var got: List[String]
    var conns: Int
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        _ = calls.get(base + "/port")
        _ = calls.get(base + "/hop")
        _ = calls.post(base + "/echo", "hi")
        _ = calls.get(base + "/port")
        got = _round(client, reactor, calls^)
        conns = len(client.conns)
        client.close(reactor)
    finally:
        kill_forked_server(pid)
    assert_equal(got[0], got[3], "the calls used two connections")
    assert_equal(got[1], "200:A:/a")
    assert_equal(got[2], "200:hi")
    assert_equal(conns, 1)


def test_calls_past_the_stream_limit_wait_for_a_stream() raises:
    var h2 = Http2Config()
    h2.max_concurrent_streams = 2
    var srv = HttpServer.bind(SocketAddr.localhost(0), ServerConfig(h2=h2^))
    var base = String("http://127.0.0.1:", Int(srv.local_addr().port))
    var pid = fork_server(srv^, _backend())
    var got: List[String]
    var conns: Int
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        for i in range(6):
            _ = calls.get(String(base, "/a?n=", i))
        got = _round(client, reactor, calls^)
        conns = len(client.conns)
        client.close(reactor)
    finally:
        kill_forked_server(pid)
    for i in range(6):
        assert_equal(got[i], String("200:A:/a?n=", i))
    assert_equal(conns, 1)


def test_a_late_call_resets_its_stream_and_keeps_the_connection() raises:
    var srv = HttpServer.bind(SocketAddr.localhost(0))
    var base = String("http://127.0.0.1:", Int(srv.local_addr().port))
    var pid = fork_server(srv^, _backend())
    var first: List[String]
    var second: List[String]
    var conns: Int
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        _ = calls.get(base + "/slow", 150)
        _ = calls.get(base + "/a")
        first = _round(client, reactor, calls^)
        var again = Calls()
        again.use_h2c()
        _ = again.get(base + "/a?again")
        second = _round(client, reactor, again^)
        conns = len(client.conns)
        client.close(reactor)
    finally:
        kill_forked_server(pid)
    assert_true(
        first[0].startswith(String("!", CallError.TIMEOUT, ":Timeout")),
        first[0],
    )
    assert_equal(first[1], "200:A:/a")
    assert_equal(second[0], "200:A:/a?again")
    assert_equal(conns, 1)


def test_an_idle_http2_connection_closes_after_the_idle_timeout() raises:
    var srv = HttpServer.bind(SocketAddr.localhost(0))
    var base = String("http://127.0.0.1:", Int(srv.local_addr().port))
    var pid = fork_server(srv^, _backend())
    var kept: Int
    var left: Int
    try:
        var client = LoopClient(_limits(100))
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        _ = calls.get(base + "/a")
        _ = _round(client, reactor, calls^)
        kept = len(client.conns)
        _ = _spin(client, reactor, 300, False)
        left = len(client.conns)
        client.close(reactor)
    finally:
        kill_forked_server(pid)
    assert_equal(kept, 1)
    assert_equal(left, 0)


# ── A scripted HTTP/2 server ────────────────────────────────────────────────

comptime _PREFACE_LEN = 24


def _settings() -> List[UInt8]:
    """An empty SETTINGS frame."""
    return [0, 0, 0, 4, 0, 0, 0, 0, 0]


def _ok_on_stream_1() -> List[UInt8]:
    """HEADERS on stream 1 with ``:status: 200`` (HPACK static index 8),
    ending the stream."""
    return [0, 0, 1, 1, 5, 0, 0, 0, 1, 0x88]


def _goaway_none_processed() -> List[UInt8]:
    """GOAWAY with last stream 0 and NO_ERROR: nothing was processed."""
    return [0, 0, 8, 7, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]


def _data_on_stream_0() -> List[UInt8]:
    """An empty DATA frame on stream 0, which breaks the protocol."""
    return [0, 0, 0, 0, 0, 0, 0, 0, 0]


def _ping() -> List[UInt8]:
    """A PING frame."""
    return [0, 0, 8, 6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]


def _wait_for_headers(
    mut c: TcpStream, mut seen: List[UInt8], mut pos: Int
) raises -> Bool:
    """Read frames until a HEADERS frame arrives. False once the peer
    closed."""
    var chunk = List[UInt8](length=4096, fill=0)
    while True:
        while pos + 9 <= len(seen):
            var size = (
                (Int(seen[pos]) << 16) | (Int(seen[pos + 1]) << 8)
            ) | Int(seen[pos + 2])
            if pos + 9 + size > len(seen):
                break
            var kind = seen[pos + 3]
            pos += 9 + size
            if kind == 1:
                return True
        var got = c.read(chunk.unsafe_ptr(), 4096)
        if got == 0:
            return False
        seen.extend(Span(chunk)[:got])


def _fork_h2_script(
    var listener: TcpListener, var first_reply: List[UInt8]
) raises -> Int:
    """Fork an h2c server that answers each connection's first request
    with 200 and closes it when the next request arrives. A non-empty
    ``first_reply`` is sent to the first connection instead of the 200.
    """
    var pid = fork()
    if pid != 0:
        listener.close()
        usleep(100_000)
        return pid
    try:
        var count = 0
        while True:
            var c = listener.accept()
            var seen = List[UInt8]()
            var pos = _PREFACE_LEN
            if _wait_for_headers(c, seen, pos):
                var reply = _settings()
                if count == 0 and len(first_reply) > 0:
                    reply.extend(Span(first_reply))
                else:
                    reply.extend(_ok_on_stream_1())
                c.write_all(Span(reply))
                _ = _wait_for_headers(c, seen, pos)
            c.close()
            count += 1
    except:
        pass
    exit()
    return 0


def test_a_goaway_sends_the_unprocessed_call_again() raises:
    var listener = TcpListener.bind(SocketAddr.localhost(0))
    var url = String("http://127.0.0.1:", Int(listener.local_addr().port), "/")
    var pid = _fork_h2_script(listener^, _goaway_none_processed())
    var got: List[String]
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        _ = calls.post(url, "x")
        got = _round(client, reactor, calls^)
        client.close(reactor)
    finally:
        _ = kill(pid, SIGKILL)
        waitpid(pid)
    assert_equal(got[0], "200:")


def test_a_protocol_error_after_a_goaway_still_sends_the_call_again() raises:
    # The GOAWAY refuses stream 1; the broken frame after it in the same
    # read ends the connection before the refusal is handed out.
    var listener = TcpListener.bind(SocketAddr.localhost(0))
    var url = String("http://127.0.0.1:", Int(listener.local_addr().port), "/")
    var first = _goaway_none_processed()
    first.extend(_data_on_stream_0())
    var pid = _fork_h2_script(listener^, first^)
    var got: List[String]
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        _ = calls.post(url, "x")
        got = _round(client, reactor, calls^)
        client.close(reactor)
    finally:
        _ = kill(pid, SIGKILL)
        waitpid(pid)
    assert_equal(got[0], "200:")


def test_calls_behind_a_failed_first_connection_fail_too() raises:
    # The first call holds the others back until it learns the
    # protocol. When its connect fails, they must not wait forever.
    var listener = TcpListener.bind(SocketAddr.localhost(0))
    var port = Int(listener.local_addr().port)
    listener.close()
    var client = LoopClient(_limits())
    var reactor = Reactor()
    var calls = Calls()
    calls.use_tls(_trusted())
    for _ in range(3):
        _ = calls.get(String("https://localhost:", port, "/"))
    var got = _round(client, reactor, calls^)
    client.close(reactor)
    assert_equal(len(got), 3)
    for i in range(3):
        assert_true(got[i].startswith("!"), got[i])


def test_a_kick_leaves_a_connection_to_the_loop_already_driving_it() raises:
    var listener = TcpListener.bind(SocketAddr.localhost(0))
    var url = String("http://127.0.0.1:", Int(listener.local_addr().port), "/")
    var pid = _fork_h2_script(listener^, List[UInt8]())
    var nested_waits: Bool
    var free_sends: Bool
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        _ = calls.get(url)
        _ = _round(client, reactor, calls^)
        var c = 0
        for entry in client.conns.items():
            c = entry.key
        _cn(c)[].queue(_ping())
        # ``c`` is driven further out, under another connection.
        client.driving.append(c)
        client.driving.append(c + 1)
        client._kick(c, reactor)
        nested_waits = _cn(c)[].has_output()
        client.driving.clear()
        client._kick(c, reactor)
        free_sends = not _cn(c)[].has_output()
        client.close(reactor)
    finally:
        _ = kill(pid, SIGKILL)
        waitpid(pid)
    assert_true(nested_waits, "a nested kick drove the connection")
    assert_true(free_sends, "a kick did not send the queued bytes")


def test_a_dropped_http2_connection_is_replayed_only_when_safe() raises:
    var listener = TcpListener.bind(SocketAddr.localhost(0))
    var url = String("http://127.0.0.1:", Int(listener.local_addr().port), "/")
    var pid = _fork_h2_script(listener^, List[UInt8]())
    var first: List[String]
    var second: List[String]
    var post: List[String]
    try:
        var client = LoopClient(_limits())
        var reactor = Reactor()
        var calls = Calls()
        calls.use_h2c()
        _ = calls.get(url)
        first = _round(client, reactor, calls^)
        var again = Calls()
        again.use_h2c()
        _ = again.get(url)
        second = _round(client, reactor, again^)
        var unsafe = Calls()
        unsafe.use_h2c()
        _ = unsafe.post(url, "x")
        post = _round(client, reactor, unsafe^)
        client.close(reactor)
    finally:
        _ = kill(pid, SIGKILL)
        waitpid(pid)
    assert_equal(first[0], "200:")
    assert_equal(second[0], "200:")
    assert_true(post[0].startswith(String("!", CallError.FAILED, ":")), post[0])
    assert_true("closed" in post[0], post[0])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
