# `dodo.db.postgres.copy`

Streaming COPY: rows in and out in chunks, so neither side holds them all in memory. See ADR-0011.

## Structs

### `PgCopyIn`

```mojo
struct PgCopyIn[origin: MutOrigin]
```

A running `COPY ... FROM STDIN`. `write` the data in the format the SQL names (text or CSV), then `finish`. Rows may span writes.

```mojo
var copy = tx.copy_in_start("copy prices from stdin with (format csv)")
for line in lines:
    copy.write(line)
var rows = copy.finish()
```

It borrows a connection: start one on a transaction, or on a
connection checked out with `db.connection()`. `abort` ends it with
nothing kept and the connection still usable. Dropping it without
`finish` aborts.

Implemented traits: `AnyType`, `Deinitable`, `Movable`

#### `PgCopyIn.__init__`

```mojo
def __init__(out self, conn: Pointer[PgConnection, origin])
```

#### `PgCopyIn.__deinit__`

```mojo
def __deinit__(deinit self)
```

#### `PgCopyIn.write`

```mojo
def write(mut self, data: Span[UInt8]) raises
```

```mojo
def write(mut self, text: String) raises
```

#### `PgCopyIn.finish`

```mojo
def finish(mut self) raises -> Int
```

Send the rest and end the copy; return the rows copied. A bad row raises the server's error here.

#### `PgCopyIn.abort`

```mojo
def abort(mut self, reason: String = "aborted by the client") raises
```

End the copy keeping none of it.

### `PgCopyOut`

```mojo
struct PgCopyOut[origin: MutOrigin]
```

A running `COPY ... TO STDOUT`. Each `next_chunk` is a piece of the output (PostgreSQL sends one row per chunk); None after the last.

```mojo
var copy = tx.copy_out_start("copy prices to stdout with (format csv)")
while True:
    var chunk = copy.next_chunk()
    if not chunk:
        break
    file.write_bytes(chunk.value())
```

Dropping it early reads and drops the rest, so the connection can be
used again.

Implemented traits: `AnyType`, `Deinitable`, `Movable`

#### `PgCopyOut.__init__`

```mojo
def __init__(out self, conn: Pointer[PgConnection, origin])
```

#### `PgCopyOut.__deinit__`

```mojo
def __deinit__(deinit self)
```

#### `PgCopyOut.next_chunk`

```mojo
def next_chunk(mut self) raises -> Optional[List[UInt8]]
```
