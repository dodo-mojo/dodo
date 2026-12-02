# Outgoing calls

A handler that calls other services (another API, a model server) is
written in steps, so the worker can run its calls on the event loop and
serve other requests while they are out (ADR-0006).

## Writing one

```mojo
from std.collections import Optional
from dodo.http import Calling, Calls, OnLoop, Request, Response, Router, ok


@fieldwise_init
struct Dash(Calling, Copyable):
    def start(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        _ = calls.get("http://auth.internal/token")
        return None  # wait for the reply

    def finish(
        self, req: Request, mut calls: Calls
    ) raises -> Optional[Response]:
        if calls.round() == 1:
            var token = calls.reply(0).text()
            _ = calls.get("http://api.internal/a?token=" + token)
            _ = calls.get("http://api.internal/b?token=" + token)
            return None  # one more round
        return ok(calls.reply(1).text() + calls.reply(2).text())


def main() raises:
    var r = Router()
    r.get("/dash", OnLoop(Dash()))
```

- `start` runs first. It returns the response, or asks for calls and
  returns `None`.
- The calls of one round run side by side. When every reply is back,
  `finish` runs. It returns the response, or asks for the next round.
- `calls.get(url)`, `calls.post(url, body)` and `calls.send(request)`
  return the reply's number. Numbers count across rounds: the first call
  of round two follows the last call of round one.
- Each call has a `timeout_ms` (30 s by default).
- A request may make at most 32 rounds (`MAX_ROUNDS`).
- `App` takes the same handler: `app.get["/dash"](OnLoop(Dash()))`.

## Replies

A failed call does not raise. Its reply says why, so `finish` decides
what the client sees.

| `reply.error` | Meaning |
|---|---|
| `CallError.NONE` | A response came back; `status`, `headers`, `body`, `text()` |
| `CallError.CONNECT` | DNS failed, the connection was refused, or connect timed out |
| `CallError.TIMEOUT` | The call took longer than its `timeout_ms` |
| `CallError.CANCELLED` | The request was cancelled first (client left, handler timeout, stop) |
| `CallError.BAD_URL` | Not a full `http://` or `https://` URL |
| `CallError.FAILED` | Anything else: TLS, a broken reply, a reset |

`reply.ok()` is true for a 2xx response. `reply.failed()` is true when
there is no response at all.

## Middleware

Every built-in middleware takes part in both steps. Its before-part
(checks, limits, a cache lookup, a CORS preflight) runs once in `start`
and can answer early, so no call goes out. Its after-part (headers,
logging, compression, metrics) runs once on the response, whichever step
returns it. `Retry` starts the inner steps over on a 5xx.

A custom middleware that wraps a calling handler forwards five methods:

```mojo
struct Tagged[Inner: Handler & Copyable](Copyable, Handler):
    var inner: Self.Inner

    def serve(self, req: Request) raises -> Response:
        return _tag(self.inner.serve(req).lower())

    def may_call(self) -> Bool:
        return self.inner.may_call()

    def calling(self, req: Request) raises -> Bool:
        return self.inner.calling(req)

    def start(self, req: Request, mut calls: Calls) raises -> Optional[Response]:
        var answer = self.inner.start(req, calls)
        if answer:
            return _tag(answer.take())
        return None

    def finish(self, req: Request, mut calls: Calls) raises -> Optional[Response]:
        var answer = self.inner.finish(req, calls)
        if answer:
            return _tag(answer.take())
        return None
```

State that the after-part needs from the before-part goes in a note:
`calls.note("my.key", value)` in `start`, `calls.note("my.key")` in
`finish`.

A middleware that forwards none of them still works: its `calling` says
no, so the server calls its `serve`, which runs the steps with blocking
calls.

## How a call is made

A call behaves like one made with `HttpClient`:

- It follows up to 10 redirects and drops `Authorization`, `Cookie` and
  `Proxy-Authorization` when a redirect changes origin.
- It asks for gzip, deflate and br and hands `finish` the unzipped body.
- It goes through `HTTP_PROXY`, `HTTPS_PROXY` or `ALL_PROXY` (a
  `CONNECT` tunnel), except for hosts in `NO_PROXY`.
- A request that failed on a reused connection before any reply byte is
  sent again once on a new connection, but only when its method is safe
  to repeat (RFC 9112 sec 9.3.1).

TLS for the calls is set on `OnLoop`. The default checks certificates
against OpenSSL's default CA bundle:

```mojo
from dodo.tls import TlsConfig

r.get("/dash", OnLoop(Dash(), tls=TlsConfig(ca_bundle="internal-ca.pem")))
```

## Where the calls run

On every server loop (`serve`, `App.run`, the HTTP/1.1-only loop,
`serve_cancellable` and `serve_streaming`), each worker has its own
client for calls. The request parks (the HTTP/1.1 connection, or one
HTTP/2 stream) while its calls run, and the worker serves other
requests:

- Connects never block. A host name is looked up on the offload pool;
  an address is used as it is.
- Connections are kept per host and reused. `ServerConfig` sets the
  limits: `call_conns_per_host` (64) open at once, `call_idle_per_host`
  (16) kept idle, closed after `call_idle_timeout_ms` (4 s) unused.
  Calls past the open limit wait for a connection.
- `handler_timeout_ms` bounds the whole request, calls included: at the
  deadline the client gets 503 and the calls are cancelled. A client
  that leaves cancels them too.
- A graceful stop still answers a parked request, then closes its
  connection.

A `CancelHandler` has the same steps. `WithCancel` passes them on to the
handler it wraps; one written as a `CancelHandler` sets `may_call`,
`calling`, `start` and `finish` itself. The steps take no `Cancel`: a
request that is cancelled has its calls cancelled, and `finish` never
runs.

A streaming front hands such a request to `conn.offload(stack, req)`,
as it does a `blocking` one. When `stack.calling(req)` is true and the
request is not `blocking`, `start` and `finish` run on the worker and
the calls on its client. The answer comes to `on_offload_done`, in the
order the requests were offloaded, as an answer from the pool does.

`OnLoop.serve` runs the steps with the blocking `HttpClient`, one call
after another, where there is no loop: a direct `serve` call, or
`run_stream_connection`. `TestClient` runs the steps the way a
server will.

## HTTP/2

An `https://` call offers `h2` and `http/1.1` through ALPN, and the
server picks. Calls to an origin that picked `h2`
share one connection, each on its own stream:

- While the first call to an origin is still finding out which protocol
  it gets, the others wait for it, so a burst opens one connection.
- Calls past the server's `SETTINGS_MAX_CONCURRENT_STREAMS` wait for a
  stream to free up.
- A cancelled call resets its stream; the connection and the other
  calls go on.
- After a `GOAWAY`, new calls go to a new connection. A call the server
  refused (`REFUSED_STREAM`, or a stream past the `GOAWAY`) is sent
  again once, whatever its method. A dropped connection replays a call
  only when it is safe to repeat and no reply had started.
- An HTTP/2 connection with no open streams closes after
  `call_idle_timeout_ms`.

An origin that picked `http/1.1` once is not asked again. To use HTTP/1.1
only, set `TlsConfig(alpn=["http/1.1"])`.

`http://` calls use HTTP/1.1 unless you opt in to h2c, HTTP/2 from the
first byte with no upgrade. Only do that for a server you know speaks it:

```mojo
r.get("/dash", OnLoop(Dash(), h2c=True))
```

`calls.use_h2c()` does the same from inside a handler, for the calls it
sends after.
