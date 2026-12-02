"""epoll/kqueue server reactor loops.

The ``Reactor``-backed (epoll on Linux, kqueue on macOS) HTTP/1.1 loop,
for a ``Handler`` (the multi-worker scheduler) or a ``CancelHandler``
(``serve_cancellable``). The
connection-lifecycle helpers they build on (alloc/free/lookup of a
``ConnHandle``, ``_apply_step``, ``_cleanup_conn``, the accept drainers)
live in ``dodo.http._reactor.lifecycle`` and are re-exported here.
"""

from std.collections import Dict
from std.ffi import c_int
from std.memory import Pointer, alloc

from dodo.http.cancel import Cancel, CancelCell, CancelReason
from dodo.http.handler import Handler, CancelHandler
from dodo.http.server import ServerConfig

# Per-connection state-machine constants, ``StepResult``, ``ConnHandle``,
# the h2c-upgrade detector, and the byte-fast-path / keep-alive helpers
# live in ``dodo.http._reactor`` (split across ``conn_handle``,
# ``keepalive_scan``, and ``write_path`` modules). The sub-package's
# ``__init__`` aggregates them; we re-export every existing public
# symbol here for back-compat with imports across ``dodo.http``,
# ``dodo.http2``, ``dodo.runtime``, ``tests/``, ``fuzz/``.
from ._reactor import (
    STATE_READING,
    STATE_WRITING,
    STATE_CLOSING,
    StepResult,
    ConnHandle,
    _detect_h2c_upgrade_inline,
    _is_content_length,
    _is_date,
    _is_connection,
    _connection_is_keepalive,
    _connection_is_close,
    _compact_read_buf_drop_prefix,
    _compute_close_after,
    _wants_close,
)

from dodo.tcp import TcpListener
from dodo.runtime import (
    Reactor,
    Event,
    TimerWheel,
    INTEREST_READ,
    LISTENER_TOKEN,
)
from dodo.runtime.scheduler import (
    load_stop_flag,
    store_worker_stat,
    WORKER_STAT_INFLIGHT,
    WORKER_STAT_STATUS,
    WORKER_STATUS_CLEAN,
    WORKER_STATUS_CRASHED,
)


from dodo.http._offload_pool import (
    offload_outstanding,
    offload_port_open,
    offload_port_open_cancel,
)
from ._reactor.drain import (
    DRAIN_POLL_MS,
    DrainClock,
    begin_drain_h1,
    close_idle_h1,
    drain_done,
)
from ._reactor.offload_loop import (
    close_offload_port,
    deliver_offloads_h1,
    offload_timeout_h1,
)
from ._reactor.lifecycle import (
    _poll_timeout_ms,
    _collect_fired_timers,
    _expired_idle_conns,
    _conn_alloc_addr,
    _conn_free_addr,
    _conn_ptr_from_int,
    _apply_step,
    _cleanup_conn,
    _accept_errno_is_retry,
    _arm_accept_timer,
    _accept_loop_fd,
    ListenerGate,
)
from dodo.runtime._libc_time import monotonic_now_ms
from ._loop_calls.client import (
    call_limits,
    loop_client,
    loop_client_free,
    loop_client_new,
)
from ._loop_calls.task import handler_may_call, task_free, task_ptr


def _serve_readable[
    H: AnyType
](
    mut ch: ConnHandle, ref handler: H, config: ServerConfig
) raises -> StepResult:
    """Read and serve what ``ch`` received. A ``CancelHandler`` is handed
    the connection's cancel cell; a ``Handler`` is served as it is."""
    comptime if conforms_to(H, CancelHandler):
        return ch.on_readable_cancel(handler, config)
    else:
        comptime assert conforms_to(
            H, Handler
        ), "the HTTP/1.1 loop serves a Handler or a CancelHandler"
        return ch.on_readable(handler, config)


def _open_offload_port[
    H: AnyType
](ref handler: H, wake_fd: Int, config: ServerConfig) raises -> Int:
    """A port to the offload pool when ``handler`` may block, else 0."""
    comptime if conforms_to(H, CancelHandler):
        if not handler.may_block():
            return 0
        return offload_port_open_cancel(
            handler, wake_fd, config.offload_threads, config.offload_queue_depth
        )
    else:
        comptime assert conforms_to(
            H, Handler
        ), "the HTTP/1.1 loop serves a Handler or a CancelHandler"
        if not handler.may_block():
            return 0
        return offload_port_open(
            handler, wake_fd, config.offload_threads, config.offload_queue_depth
        )


def _conn_event[
    H: AnyType
](
    fd: Int,
    readable: Bool,
    writable: Bool,
    ref handler: H,
    config: ServerConfig,
    mut conns: Dict[Int, Int],
    mut reactor: Reactor,
    mut wheel: TimerWheel,
    mut timers: Dict[Int, UInt64],
):
    """Drive one connection through a readable or writable event,
    closing it when it is done."""
    var addr = conns.get(fd)
    if not addr:
        return
    var ch_ptr = _conn_ptr_from_int(addr.value())
    var step_done = False
    try:
        var last_step = StepResult()
        if readable:
            last_step = _serve_readable(ch_ptr[], handler, config)
            step_done = last_step.done
            # Fast path: while the state machine is cycling (readable ->
            # writable on request, writable -> readable on keep-alive),
            # drive the next step inline rather than bouncing through the
            # reactor. Capped at 3 cycles so pipelining can't starve
            # other fds.
            var cycles = 0
            while (not step_done) and cycles < 3:
                cycles += 1
                if (
                    last_step.want_write
                    and len(ch_ptr[].write_buf) > ch_ptr[].write_pos
                ):
                    last_step = ch_ptr[].on_writable(config)
                    step_done = last_step.done
                elif (
                    last_step.want_read
                    and len(ch_ptr[].read_buf) > 0
                    and ch_ptr[].state == STATE_READING
                ):
                    last_step = _serve_readable(ch_ptr[], handler, config)
                    step_done = last_step.done
                else:
                    break
        elif writable:
            last_step = ch_ptr[].on_writable(config)
            step_done = last_step.done
            # A response just finished flushing; any pipelined request
            # behind it is already in read_buf and will raise no readable
            # event of its own.
            if not step_done and ch_ptr[].has_buffered_request():
                last_step = _serve_readable(ch_ptr[], handler, config)
                step_done = last_step.done
        if (
            not step_done
            and last_step.want_read
            and ch_ptr[].has_buffered_request()
        ):
            # The cycle cap stopped us with a whole request still
            # buffered: ask for a writable edge, which a level-triggered
            # socket raises at once, so the branch above serves it on the
            # next poll.
            last_step.want_write = True
        if not step_done:
            _apply_step(fd, last_step, reactor, wheel, timers, ch_ptr)
    except:
        step_done = True
    if step_done:
        _cleanup_conn(fd, conns, timers, reactor, wheel)


def _deliver_calls[
    H: AnyType
](
    call_client: Int,
    ref handler: H,
    config: ServerConfig,
    mut conns: Dict[Int, Int],
    mut reactor: Reactor,
    mut wheel: TimerWheel,
    mut timers: Dict[Int, UInt64],
):
    """Run the worker's client, and hand each request whose round of
    calls is back to its connection, until no round finishes
    (ADR-0006)."""
    var client = loop_client(call_client)
    while True:
        client[].run(reactor)
        var tasks = client[].take_ready()
        if len(tasks) == 0:
            return
        for i in range(len(tasks)):
            _deliver_call_task(
                tasks[i], handler, config, conns, reactor, wheel, timers
            )


def _deliver_call_task[
    H: AnyType
](
    task: Int,
    ref handler: H,
    config: ServerConfig,
    mut conns: Dict[Int, Int],
    mut reactor: Reactor,
    mut wheel: TimerWheel,
    mut timers: Dict[Int, UInt64],
):
    """Run ``finish`` for ``task`` on its connection, then send what it
    answered. A task no connection waits for any more (the fd now
    belongs to another one) is freed."""
    var fd = task_ptr(task)[].fd
    var addr = conns.get(fd)
    if not addr:
        task_free(task)
        return
    var ch = _conn_ptr_from_int(addr.value())
    if ch[].call_task != task:
        task_free(task)
        return
    var queued = False
    var finished = False
    try:
        var step = ch[].calls_back(handler, task)
        if step:
            _apply_step(fd, step.value(), reactor, wheel, timers, ch)
            queued = True
    except:
        finished = True
    if finished:
        _cleanup_conn(fd, conns, timers, reactor, wheel)
        return
    if queued:
        # Send now rather than wait a poll for the writable edge.
        _conn_event(
            fd, False, True, handler, config, conns, reactor, wheel, timers
        )


def _poll_wait_ms(wheel: TimerWheel, cap_ms: Int, call_client: Int) -> Int:
    """How long one poll may wait: until the next timer, the cap, or
    the client's next call deadline, whichever comes first."""
    var wait_ms = _poll_timeout_ms(wheel, cap_ms)
    if call_client == 0:
        return wait_ms
    var calls_ms = loop_client(call_client)[].next_timeout_ms(cap_ms)
    return min(wait_ms, calls_ms)


def _run_h1_loop[
    H: AnyType, is_shared: Bool
](
    listener_fd: Int,
    config: ServerConfig,
    ref handler: H,
    ref stopping: Bool,
    stats_addr: Int = 0,
) raises:
    """The epoll/kqueue HTTP/1.1 loop, for a ``Handler`` or a
    ``CancelHandler``.

    A ``CancelHandler`` gets a ``Cancel`` bound to its connection's
    ``CancelCell``, which the loop flips on ``PEER_CLOSED`` (the client
    left before the response was queued), ``TIMEOUT`` (an offloaded
    request outlived ``handler_timeout_ms``) and ``SHUTDOWN`` (the loop
    is stopping).

    With ``is_shared`` the listener is shared by several workers and
    registered with ``EPOLLEXCLUSIVE`` (Linux >= 4.5; plain register on
    macOS), so the kernel wakes one worker per accept event.

    A handler that may block gets a port to the offload pool, as on the
    unified loop: an offloaded request parks its connection until the
    pool answers. A stop drains: no new connections, and each open one
    is answered and closed, for up to ``shutdown_timeout_ms``
    (``_reactor/drain.mojo``).

    Args:
        listener_fd: Non-blocking listener fd, owned by the caller and
            never closed here.
        config: Per-worker ``ServerConfig``.
        handler: Per-request handler, borrowed for the whole loop.
        stopping: Stop flag, re-read every iteration through a fresh
            pointer so the optimiser cannot hoist the load. Flipping it
            starts the drain.
        stats_addr: Address of this worker's stats block, or ``0`` for
            none. Inflight and exit-status counters are published to it.
    """
    var reactor = Reactor()
    # Lets the scheduler wake this loop the moment it sets the stop flag.
    reactor.advertise_wake_fd(stats_addr)
    var wheel = TimerWheel(now_ms=UInt64(monotonic_now_ms()))
    var conns = Dict[Int, Int]()
    var timers = Dict[Int, UInt64]()

    comptime if is_shared:
        reactor.register_exclusive(
            c_int(listener_fd), LISTENER_TOKEN, INTEREST_READ
        )
    else:
        reactor.register(c_int(listener_fd), LISTENER_TOKEN, INTEREST_READ)

    var gate = ListenerGate(exclusive=is_shared)
    gate.add(Int(listener_fd), LISTENER_TOKEN)
    var events = List[Event]()
    var exit_status = WORKER_STATUS_CLEAN
    var stopping_addr = Int(Pointer[Bool, _](to=stopping))
    var offload_port = _open_offload_port(handler, reactor.wake_fd(), config)
    # A handler that makes outgoing calls gets a client of its own on
    # this loop (ADR-0006).
    var call_client = 0
    if handler_may_call(handler):
        call_client = loop_client_new(call_limits(config))
    # Set once the stop flag is seen: the loop then stops accepting and
    # finishes what its connections sent (``_reactor/drain.mojo``).
    var draining = False
    var clock = DrainClock(0, 0)
    var listeners: List[Int] = [Int(listener_fd)]
    var poll_cap_ms = 100
    while True:
        if not draining and load_stop_flag(stopping_addr):
            draining = True
            clock = DrainClock(monotonic_now_ms(), config.shutdown_timeout_ms)
            poll_cap_ms = DRAIN_POLL_MS
            begin_drain_h1(offload_port, listeners, conns, reactor)
        if draining and drain_done(monotonic_now_ms(), clock, len(conns)):
            break
        store_worker_stat(stats_addr, WORKER_STAT_INFLIGHT, len(conns))
        events.clear()
        try:
            _ = reactor.poll(
                _poll_wait_ms(wheel, poll_cap_ms, call_client), events
            )
        except:
            exit_status = WORKER_STATUS_CRASHED
            break

        var now_ms = UInt64(monotonic_now_ms())
        var fired_fds = List[Int]()
        var fired_ids = List[UInt64]()
        _collect_fired_timers(now_ms, wheel, timers, fired_fds, fired_ids)

        for i in range(len(events)):
            var evt = events[i]
            if evt.is_wakeup():
                continue
            if evt.token == LISTENER_TOKEN:
                if not draining:
                    _accept_loop_fd(
                        listener_fd,
                        reactor,
                        conns,
                        wheel,
                        timers,
                        config.idle_timeout_ms,
                        config.max_connections,
                        offload_port=offload_port,
                        call_client=call_client,
                    )
                continue
            var fd = Int(evt.token)
            if fd not in conns:
                # One of the client's own sockets, for an outgoing call.
                if call_client != 0 and loop_client(call_client)[].owns(fd):
                    loop_client(call_client)[].on_event(
                        fd, evt.is_readable(), evt.is_writable(), reactor
                    )
                continue
            _conn_event(
                fd,
                evt.is_readable(),
                evt.is_writable(),
                handler,
                config,
                conns,
                reactor,
                wheel,
                timers,
            )

        if offload_outstanding(offload_port) > 0:
            var ready = deliver_offloads_h1(
                offload_port, conns, reactor, wheel, timers
            )
            for i in range(len(ready)):
                # Flush now rather than wait a poll for the writable edge.
                _conn_event(
                    ready[i],
                    False,
                    True,
                    handler,
                    config,
                    conns,
                    reactor,
                    wheel,
                    timers,
                )

        if call_client != 0:
            _deliver_calls(
                call_client, handler, config, conns, reactor, wheel, timers
            )

        # Deadlines that passed while this poll's events were pending are
        # enforced only now: a connection that had a request waiting was
        # served above and re-armed its timer, so it is spared.
        var expired = _expired_idle_conns(fired_fds, fired_ids, conns, timers)
        var parks = offload_port != 0 or call_client != 0
        for i in range(len(expired)):
            var fd = expired[i]
            if parks and offload_timeout_h1(fd, conns, reactor, wheel, timers):
                _conn_event(
                    fd,
                    False,
                    True,
                    handler,
                    config,
                    conns,
                    reactor,
                    wheel,
                    timers,
                )
                continue
            _cleanup_conn(fd, conns, timers, reactor, wheel)
        if draining:
            close_idle_h1(
                monotonic_now_ms(), clock, conns, reactor, wheel, timers
            )
        else:
            gate.sync(reactor, len(conns), config.max_connections)

    store_worker_stat(stats_addr, WORKER_STAT_STATUS, exit_status)

    # Flip every live connection's cell to SHUTDOWN before closing it, so
    # a handler still running on the pool sees the stop. The listener fd
    # belongs to the caller and stays open.
    var leftover = List[Int]()
    for kv in conns.items():
        leftover.append(kv.key)
    for i in range(len(leftover)):
        var ch_ptr = _conn_ptr_from_int(conns[leftover[i]])
        ch_ptr[].cancel_cell.flip(CancelReason.SHUTDOWN)
        ch_ptr[].offload_abandon(CancelReason.SHUTDOWN)
        _cleanup_conn(leftover[i], conns, timers, reactor, wheel)
    close_offload_port(offload_port)
    if call_client != 0:
        loop_client(call_client)[].close(reactor)
        loop_client_free(call_client)


def run_reactor_loop_shared[
    H: Handler
](
    listener_fd: Int,
    config: ServerConfig,
    ref handler: H,
    ref stopping: Bool,
    stats_addr: Int = 0,
) raises:
    """One worker of the multi-worker HTTP/1.1 loop, on a listener fd
    the ``Scheduler`` shares between workers.

    Every new connection is offered to a worker waiting in
    ``epoll_wait`` (``EPOLLEXCLUSIVE``), so idle workers absorb spikes.

    Args:
        listener_fd: Listener fd, owned by the ``Scheduler`` and already
            non-blocking. This worker never closes it.
        config: Per-worker copy of ``ServerConfig``.
        handler: Per-worker copy of ``H``.
        stopping: Stop flag the ``Scheduler`` flips from another thread.
        stats_addr: Address of this worker's stats block, or ``0`` for
            none.
    """
    _run_h1_loop[H, is_shared=True](
        listener_fd, config, handler, stopping, stats_addr
    )


def run_reactor_loop_cancel[
    CH: CancelHandler
](
    mut listener: TcpListener,
    config: ServerConfig,
    ref handler: CH,
    ref stopping: Bool,
    stats_addr: Int = 0,
) raises:
    """The cancel-aware HTTP/1.1 loop behind ``serve_cancellable``: one
    worker on ``listener``, handing ``CH.serve`` a ``Cancel`` per request
    (see :func:`_run_h1_loop`).

    Args:
        listener: Bound and listening ``TcpListener``, owned by the caller.
        config: Server configuration.
        handler: Per-request cancel-aware handler.
        stopping: Checked each iteration; flipping it starts the drain.
        stats_addr: Address of this worker's stats block, or ``0`` for
            none.
    """
    listener._socket.set_nonblocking(True)
    _run_h1_loop[CH, is_shared=False](
        Int(listener._socket.fd), config, handler, stopping, stats_addr
    )
