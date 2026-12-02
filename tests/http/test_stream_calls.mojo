"""Outgoing calls from a streaming front (ADR-0006): ``conn.offload``
with a stack that serves the request in steps runs its calls on the
worker's loop, and ``on_offload_done`` still gets the answer, in order."""

from std.collections import Dict, Optional
from std.testing import TestSuite, assert_equal, assert_true

from dodo.http import (
    Calling,
    Calls,
    Handler,
    HttpClient,
    HttpServer,
    OnLoop,
    Request,
    Response,
    Router,
    ServerConfig,
    StreamConn,
    StreamHandler,
    ok,
)
from dodo.net import SocketAddr
from dodo.runtime import Pool
from dodo.runtime._libc_time import monotonic_now_ms
from dodo.runtime._thread import ThreadHandle, _OpaquePtr, _null_ptr
from dodo.runtime.scheduler_stats import store_stop_flag
from dodo.tcp import TcpListener, TcpStream
from dodo.testing import fork_server, kill_forked_server
from dodo.utils import exit, fork, usleep


# ── The backend the front calls ────────────────────────────────────────────


def _backend() raises -> Router:
    var r = Router()
    r.get("/token", _token)
    r.get("/a", _a)
    r.get("/b", _b)
    r.get("/slow", _slow)
    return r^


def _token(req: Request) raises -> Response:
    return ok("tok")


def _a(req: Request) raises -> Response:
    return ok("A:" + req.url)


def _b(req: Request) raises -> Response:
    return ok("B")


def _slow(req: Request) raises -> Response:
    usleep(600_000)
    return ok("slow")


# ── The stack the front offloads to ────────────────────────────────────────


@fieldwise_init
struct _Dash(Calling, Copyable):
    """Logs in, then fetches two things side by side with the token."""

    var base: String

    def start(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        _ = calls.get(self.base + "/token")
        return None

    def finish(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        if calls.round() == 1:
            var token = calls.reply(0).text()
            _ = calls.get(self.base + "/a?t=" + token)
            _ = calls.get(self.base + "/b")
            return None
        return ok(calls.reply(1).text() + "|" + calls.reply(2).text())


@fieldwise_init
struct _Slow(Calling, Copyable):
    var base: String

    def start(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        _ = calls.get(self.base + "/slow")
        return None

    def finish(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        return ok(calls.reply(0).text())


@fieldwise_init
struct _Quick(Calling, Copyable):
    """Gives up on the slow backend after 30 ms."""

    var base: String

    def start(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        _ = calls.get(self.base + "/slow", timeout_ms=30)
        return None

    def finish(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        if calls.reply(0).failed():
            return ok("gave up")
        return ok("waited")


@fieldwise_init
struct _Broken(Calling, Copyable):
    """Its ``finish`` raises."""

    var base: String

    def start(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        _ = calls.get(self.base + "/token")
        return None

    def finish(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        raise Error("broken")


@fieldwise_init
struct _Direct(Calling, Copyable):
    """Answers in ``start``, with no calls."""

    def start(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        return ok("direct")

    def finish(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        return ok("never")


@fieldwise_init
struct _Where(Copyable, Handler):
    """Says where it ran: ``serve`` on the pool, ``start`` on the loop.
    ``/where/both`` is both ``blocking`` and ``calling``."""

    def serve(self, req: Request) raises -> Response:
        return ok("pool")

    def may_block(self) -> Bool:
        return True

    def blocking(self, req: Request) raises -> Bool:
        return req.url == "/where/both"

    def may_call(self) -> Bool:
        return True

    def calling(self, req: Request) raises -> Bool:
        return True

    def start(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        return ok("loop")


def _ping(req: Request) raises -> Response:
    return ok("pong")


def _stack(base: String) raises -> Router:
    var r = Router()
    r.get("/dash", OnLoop(_Dash(base)))
    r.get("/slow", OnLoop(_Slow(base)))
    r.get("/quick", OnLoop(_Quick(base)))
    r.get("/broken", OnLoop(_Broken(base)))
    r.get("/direct", OnLoop(_Direct()))
    r.get("/ping", _ping)
    return r^


# ── The streaming front ────────────────────────────────────────────────────


struct _Front(Copyable, StreamHandler):
    """Reads the request line and offloads a request the stack serves in
    steps; answers any other inline. ``/pair/<a>/<b>`` offloads ``/<a>``
    and ``/<b>`` on one connection and answers with both bodies, joined
    by a comma in the order ``on_offload_done`` saw them."""

    var stack: Router
    var probe: _Where
    var pairs: Dict[Int, List[String]]

    def __init__(out self, base: String) raises:
        self.stack = _stack(base)
        self.probe = _Where()
        self.pairs = Dict[Int, List[String]]()

    def on_open(mut self, mut conn: StreamConn) raises:
        var target = _read_target(conn)
        if target.startswith("/where"):
            conn.offload(self.probe, Request("GET", target))
            return
        if target.startswith("/pair/"):
            var names = target.split("/")
            conn.offload(self.stack, Request("GET", "/" + names[2]))
            conn.offload(self.stack, Request("GET", "/" + names[3]))
            self.pairs[conn.id()] = List[String]()
            return
        var req = Request("GET", target)
        if self.stack.calling(req):
            conn.offload(self.stack, req^)
            return
        conn.send_response(self.stack.serve(req))
        conn.request_close()

    def on_offload_done(
        mut self, mut conn: StreamConn, var resp: Response
    ) raises:
        if conn.id() not in self.pairs:
            conn.send_response(resp)
            conn.request_close()
            return
        var part = String(resp.status)
        if resp.status == 200:
            part = resp.text()
        self.pairs[conn.id()].append(part)
        if len(self.pairs[conn.id()]) < 2:
            return
        var parts = self.pairs.pop(conn.id())
        conn.send_response(ok(parts[0] + "," + parts[1]))
        conn.request_close()


def _read_target(mut conn: StreamConn) raises -> String:
    """The request target, read blocking up to the end of the head."""
    conn.set_nonblocking(False)
    var buf = List[UInt8]()
    while True:
        if conn.recv(buf, 4096) == 0:
            break
        if "\r\n\r\n" in String(unsafe_from_utf8=Span[UInt8, _](buf)):
            break
    conn.set_nonblocking(True)
    var head = String(unsafe_from_utf8=Span[UInt8, _](buf))
    var line = head.split("\r\n")[0]
    return String(line.split(" ")[1])


# ── Servers ────────────────────────────────────────────────────────────────


struct _StopLater(Movable):
    """Where a server's stop flag is, and when to set it."""

    var flag_addr: Int
    var delay_us: Int

    def __init__(out self, flag_addr: Int, delay_us: Int):
        self.flag_addr = flag_addr
        self.delay_us = delay_us


def _stop_later(arg: _OpaquePtr) -> _OpaquePtr:
    var stop = Pool[_StopLater].get_ptr(Int(arg))
    usleep(stop[].delay_us)
    store_stop_flag(stop[].flag_addr, True)
    return _null_ptr()


def _stop_in_a_while(mut srv: HttpServer, delay_us: Int) raises:
    """Start a graceful stop of ``srv`` after ``delay_us``."""
    var flag = Int(Pointer[Bool, _](to=srv._stopping))
    var stop = Pool[_StopLater].alloc_move(_StopLater(flag, delay_us))
    var t = ThreadHandle.spawn_os[_stop_later](
        _OpaquePtr(unsafe_from_address=stop)
    )
    t.detach()


struct _Servers:
    """A backend and a streaming front that calls it."""

    var backend: Int
    var front: Int
    var port: Int

    def __init__(
        out self,
        config: ServerConfig = ServerConfig(),
        stop_after_us: Int = 0,
        backend: String = "",
    ) raises:
        """Calls go to ``backend`` when given, else to a forked one."""
        var base = backend
        self.backend = 0
        if base == "":
            var back = HttpServer.bind(SocketAddr.localhost(0))
            base = String("http://127.0.0.1:", Int(back.local_addr().port))
            self.backend = fork_server(back^, _backend())
        var srv = HttpServer.bind(SocketAddr.localhost(0), config.copy())
        self.port = Int(srv.local_addr().port)
        var pid = fork()
        if pid == 0:
            try:
                if stop_after_us > 0:
                    _stop_in_a_while(srv, stop_after_us)
                srv.serve_streaming(_Front(base))
            except:
                pass
            exit()
        self.front = Int(pid)
        usleep(200_000)

    def url(self, path: String) -> String:
        return String("http://127.0.0.1:", self.port, path)

    def stop(self):
        kill_forked_server(self.front)
        if self.backend != 0:
            kill_forked_server(self.backend)


def _get(url: String) raises -> Response:
    var client = HttpClient(timeout_ms=5_000).with_read_timeout(5_000)
    return client.get(url)


def _send_raw(port: Int, path: String) raises -> TcpStream:
    """Send a request and leave the reply unread."""
    var conn = TcpStream.connect(SocketAddr.localhost(UInt16(port)))
    var req = String("GET ", path, " HTTP/1.1\r\nHost: x\r\n\r\n")
    conn.write_all(Span(req.as_bytes()))
    return conn^


def _read_all(mut conn: TcpStream) raises -> String:
    """Read until the server closes the connection."""
    var got = List[UInt8]()
    var buf = List[UInt8](length=4096, fill=0)
    while True:
        var n = conn.read(buf.unsafe_ptr(), 4096)
        if n <= 0:
            break
        got.extend(Span(buf)[:n])
    return String(unsafe_from_utf8=Span(got))


# ── A stand-in backend that sees whether a call is cancelled ───────────────


struct _Watcher(Movable):
    """Stands in for the backend: takes the front's call and never
    answers it, so the test can see whether the front hangs up."""

    var listener: TcpListener

    def __init__(out self) raises:
        self.listener = TcpListener.bind(SocketAddr.localhost(0))
        self.listener._socket.set_nonblocking(True)

    def base(self) -> String:
        var port = Int(self.listener.local_addr().port)
        return String("http://127.0.0.1:", port)

    def take_call(self) raises -> TcpStream:
        """The front's call. Raises when none comes within 3 s."""
        var deadline = monotonic_now_ms() + 3_000
        while monotonic_now_ms() < deadline:
            try:
                var call = self.listener.accept()
                call._socket.set_nonblocking(False)
                return call^
            except:
                usleep(5_000)
        raise Error("the front made no call")


def _hung_up(mut call: TcpStream, within_ms: Int) raises -> Bool:
    """Whether the front closes ``call`` within ``within_ms``, reading
    its request on the way."""
    call.set_recv_timeout(within_ms)
    var buf = List[UInt8](length=4096, fill=0)
    var start = monotonic_now_ms()
    try:
        while call.read(buf.unsafe_ptr(), 4096) > 0:
            pass
        return True
    except:
        # A reset is a hang-up too; the timeout is not.
        return monotonic_now_ms() - start < within_ms


# ── Tests ───────────────────────────────────────────────────────────────────


def test_two_rounds_of_calls() raises:
    var servers = _Servers()
    var body: String
    try:
        body = _get(servers.url("/dash")).text()
    finally:
        servers.stop()
    assert_equal(body, "A:/a?t=tok|B")


def test_a_step_that_answers_at_once_makes_no_calls() raises:
    var servers = _Servers()
    var body: String
    try:
        body = _get(servers.url("/direct")).text()
    finally:
        servers.stop()
    assert_equal(body, "direct")


def test_steps_run_on_the_loop_and_blocking_wins() raises:
    var servers = _Servers()
    var steps: String
    var both: String
    try:
        steps = _get(servers.url("/where")).text()
        both = _get(servers.url("/where/both")).text()
    finally:
        servers.stop()
    assert_equal(steps, "loop")
    assert_equal(both, "pool")


def test_answers_come_in_the_order_they_were_offloaded() raises:
    var servers = _Servers()
    var body: String
    try:
        body = _get(servers.url("/pair/slow/dash")).text()
    finally:
        servers.stop()
    assert_equal(body, "slow,A:/a?t=tok|B")


def test_the_worker_serves_while_a_request_waits_on_calls() raises:
    var servers = _Servers()
    var ping_ms: Int
    var ping: String
    var slow: String
    try:
        var parked = _send_raw(servers.port, "/slow")
        usleep(100_000)
        var start = monotonic_now_ms()
        ping = _get(servers.url("/ping")).text()
        ping_ms = monotonic_now_ms() - start
        slow = _read_all(parked)
    finally:
        servers.stop()
    assert_equal(ping, "pong")
    assert_true(ping_ms < 300, String("ping took ", ping_ms, " ms"))
    assert_true(slow.endswith("slow"), slow)


def test_a_slow_call_gets_503_at_the_handler_deadline() raises:
    var servers = _Servers(ServerConfig(handler_timeout_ms=200))
    var status: Int
    var took_ms: Int
    try:
        var start = monotonic_now_ms()
        status = _get(servers.url("/slow")).status
        took_ms = monotonic_now_ms() - start
    finally:
        servers.stop()
    assert_equal(status, 503)
    assert_true(took_ms < 500, String("503 took ", took_ms, " ms"))


def test_a_call_timeout_wakes_an_idle_worker_on_time() raises:
    var servers = _Servers()
    var body: String
    var took_ms: Int
    try:
        var start = monotonic_now_ms()
        body = _get(servers.url("/quick")).text()
        took_ms = monotonic_now_ms() - start
    finally:
        servers.stop()
    assert_equal(body, "gave up")
    # An idle worker polls for up to 100 ms; the call's deadline must
    # wake it sooner.
    assert_true(took_ms < 80, String("took ", took_ms, " ms"))


def test_a_step_that_raises_is_500() raises:
    var servers = _Servers()
    var status: Int
    try:
        status = _get(servers.url("/broken")).status
    finally:
        servers.stop()
    assert_equal(status, 500)


def test_a_client_that_leaves_does_not_hurt_the_worker() raises:
    var servers = _Servers()
    var after: String
    try:
        var parked = _send_raw(servers.port, "/slow")
        usleep(50_000)
        parked.close()
        usleep(50_000)
        after = _get(servers.url("/dash")).text()
    finally:
        servers.stop()
    assert_equal(after, "A:/a?t=tok|B")


def test_a_client_that_leaves_cancels_its_calls() raises:
    var watcher = _Watcher()
    var servers = _Servers(backend=watcher.base())
    var hung_up: Bool
    try:
        var parked = _send_raw(servers.port, "/slow")
        var call = watcher.take_call()
        parked.close()
        hung_up = _hung_up(call, 1_000)
    finally:
        servers.stop()
    assert_true(hung_up)


def test_the_handler_deadline_cancels_the_calls() raises:
    var watcher = _Watcher()
    var config = ServerConfig(handler_timeout_ms=200)
    var servers = _Servers(config^, backend=watcher.base())
    var hung_up: Bool
    var reply: String
    try:
        var parked = _send_raw(servers.port, "/slow")
        var call = watcher.take_call()
        hung_up = _hung_up(call, 1_000)
        reply = _read_all(parked)
    finally:
        servers.stop()
    assert_true(hung_up)
    assert_true(reply.startswith("HTTP/1.1 503"), reply)


def test_a_stop_still_answers_a_request_waiting_on_calls() raises:
    var config = ServerConfig(shutdown_timeout_ms=10_000)
    var servers = _Servers(config^, stop_after_us=300_000)
    var reply: String
    try:
        var parked = _send_raw(servers.port, "/slow")
        reply = _read_all(parked)
    finally:
        servers.stop()
    assert_true(reply.startswith("HTTP/1.1 200"), reply)
    assert_true(reply.endswith("slow"), reply)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
