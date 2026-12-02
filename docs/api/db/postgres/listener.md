# `dodo.db.postgres.listener`

LISTEN/NOTIFY: wake up when another session commits a `NOTIFY`.

A listener owns one connection, outside the pool, and reopens it by
itself when it breaks. See ADR-0011.

## Aliases

### `FIRST_BACKOFF_MS`

```mojo
comptime FIRST_BACKOFF_MS = 100
```

### `MAX_BACKOFF_MS`

```mojo
comptime MAX_BACKOFF_MS = 5000
```

## Structs

### `PgEvent`

```mojo
struct PgEvent
```

What `PgListener.wait` returns. Branch on `kind`.

Fields:

- `kind` (`Int`)
- `channel` (`String`)
- `payload` (`String`)
- `sender_pid` (`Int`)

Implemented traits: `AnyType`, `Copyable`, `Deinitable`, `Movable`, `Writable`

Aliases:

- `NOTIFICATION = 1`: A session ran `NOTIFY channel, payload` and committed.
- `TIMEOUT = 2`: Nothing came in time.
- `RECONNECTED = 3`: The connection broke and a new one listens on every channel again. Notifications sent in between are lost: read again what you watch.

#### `PgEvent.notification`

```mojo
def notification(note: PgNotification) -> Self
```

#### `PgEvent.timeout`

```mojo
def timeout() -> Self
```

#### `PgEvent.reconnected`

```mojo
def reconnected() -> Self
```

#### `PgEvent.write_to`

```mojo
def write_to[W: Writer](self, mut writer: W)
```

### `PgListener`

```mojo
struct PgListener
```

Waits for notifications on the channels it listens to.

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

Implemented traits: `AnyType`, `Deinitable`, `Movable`

#### `PgListener.__init__`

```mojo
def __init__(out self, url: String) raises
```

```mojo
def __init__(out self, config: PgConfig) raises
```

#### `PgListener.listen`

```mojo
def listen(mut self, channel: String) raises
```

Start getting the notifications sent on `channel`.

#### `PgListener.unlisten`

```mojo
def unlisten(mut self, channel: String) raises
```

#### `PgListener.unlisten_all`

```mojo
def unlisten_all(mut self) raises
```

#### `PgListener.channels`

```mojo
def channels(self) -> List[String]
```

#### `PgListener.wait`

```mojo
def wait(mut self, timeout_ms: Int) raises -> PgEvent
```

Block until a notification comes, `timeout_ms` passes, or the listener has reconnected. Notifications come in the order they were sent. While reconnecting it can run over `timeout_ms` by up to one `connect_timeout_ms`.

#### `PgListener.close`

```mojo
def close(mut self)
```

Close the connection for good. Later calls raise a `USAGE` error.

## Functions

### `can_retry`

```mojo
def can_retry(error: DbError) -> Bool
```

Whether reconnecting may fix `error`: the server was unreachable or the connection broke. Bad credentials and refused statements stay.

### `next_backoff_ms`

```mojo
def next_backoff_ms(current_ms: Int) -> Int
```
