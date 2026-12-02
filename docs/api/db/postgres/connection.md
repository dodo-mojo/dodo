# `dodo.db.postgres.connection`

One blocking connection to PostgreSQL or CockroachDB.

## Aliases

### `COPY_FLUSH_BYTES`

```mojo
comptime COPY_FLUSH_BYTES = 65536
```

`copy_in` sends what it was given in CopyData messages of this size.

## Structs

### `PgConfig`

```mojo
struct PgConfig
```

Where and how to connect.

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

Fields:

- `host` (`String`)
- `port` (`Int`)
- `user` (`String`)
- `password` (`String`)
- `database` (`String`)
- `sslmode` (`String`)
- `tls` (`TlsConfig`)
- `connect_timeout_ms` (`Int`)
- `timeout_ms` (`Int`)
- `application` (`String`)

Implemented traits: `AnyType`, `Copyable`, `Deinitable`, `Movable`, `Writable`

#### `PgConfig.__init__`

```mojo
def __init__(out self)
```

#### `PgConfig.from_url`

```mojo
def from_url(url: String) raises -> Self
```

#### `PgConfig.write_to`

```mojo
def write_to[W: Writer](self, mut writer: W)
```

### `PgConnection`

```mojo
struct PgConnection
```

A session with the server. Not safe to share between threads; a `Postgres` pool hands each caller its own.

Fields:

- `server_version` (`String`)
- `keep_notifications` (`Bool`): Queue the notifications that arrive, for a `PgListener`. Pooled connections never listen, so they drop them.
- `notifications` (`Deque[PgNotification]`)

Implemented traits: `AnyType`, `Connection`, `Deinitable`, `Movable`

Aliases:

- `Config = PgConfig`

#### `PgConnection.__init__`

```mojo
def __init__(out self, var stream: DbStream, timeout_ms: Int)
```

#### `PgConnection.open`

```mojo
def open(config: PgConfig) raises -> Self
```

#### `PgConnection.query`

```mojo
def query(mut self, sql: String, params: List[Param]) raises -> Rows
```

Run one statement with `$1`-style parameters; return its rows.

#### `PgConnection.execute`

```mojo
def execute(mut self, sql: String, params: List[Param]) raises -> Int
```

Run one statement; return how many rows it changed.

#### `PgConnection.execute_script`

```mojo
def execute_script(mut self, sql: String) raises -> Int
```

Run several `;`-separated statements without parameters, as one implicit transaction. Returns the last statement's row count.

#### `PgConnection.copy_in`

```mojo
def copy_in(mut self, sql: String, data: Span[UInt8]) raises -> Int
```

Run `COPY ... FROM STDIN` with `data` in the format the SQL names (text or CSV); return the number of rows copied.

#### `PgConnection.copy_out`

```mojo
def copy_out(mut self, sql: String) raises -> List[UInt8]
```

Run `COPY ... TO STDOUT`; return everything it wrote.

#### `PgConnection.copy_in_start`

```mojo
def copy_in_start(mut self, sql: String) raises -> PgCopyIn[origin_of(self)]
```

Start `COPY ... FROM STDIN`; stream the data through the result.

#### `PgConnection.copy_out_start`

```mojo
def copy_out_start(mut self, sql: String) raises -> PgCopyOut[origin_of(self)]
```

Start `COPY ... TO STDOUT`; read it in chunks from the result.

#### `PgConnection.next_notification`

```mojo
def next_notification(mut self, timeout_ms: Int) raises -> Optional[PgNotification]
```

The next notification, waiting at most `timeout_ms`; None when none came. Needs `keep_notifications`.

#### `PgConnection.copy_running`

```mojo
def copy_running(self) -> Bool
```

#### `PgConnection.in_transaction`

```mojo
def in_transaction(self) -> Bool
```

#### `PgConnection.ping`

```mojo
def ping(mut self) -> Bool
```

#### `PgConnection.broken`

```mojo
def broken(self) -> Bool
```

#### `PgConnection.reset`

```mojo
def reset(mut self) -> Bool
```

#### `PgConnection.close`

```mojo
def close(mut self)
```

## Functions

### `pop_notification`

```mojo
def pop_notification(mut queue: Deque[PgNotification]) -> Optional[PgNotification]
```

The oldest notification in `queue`, or None.
