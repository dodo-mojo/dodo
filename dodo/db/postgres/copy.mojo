"""Streaming COPY: rows in and out in chunks, so neither side holds them
all in memory. See ADR-0011."""

from std.collections import Optional
from std.memory import Pointer

from ..error import DbError
from .connection import PgConnection


struct PgCopyIn[origin: MutOrigin](Movable):
    """A running `COPY ... FROM STDIN`. `write` the data in the format the
    SQL names (text or CSV), then `finish`. Rows may span writes.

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
    """

    var _conn: Pointer[PgConnection, Self.origin]
    var _open: Bool

    def __init__(out self, conn: Pointer[PgConnection, Self.origin]):
        self._conn = conn
        self._open = True

    def write(mut self, data: Span[UInt8, _]) raises DbError:
        self._check_open()
        self._conn[]._copy_write(data)

    def write(mut self, text: String) raises DbError:
        self.write(text.as_bytes())

    def finish(mut self) raises DbError -> Int:
        """Send the rest and end the copy; return the rows copied. A bad
        row raises the server's error here."""
        self._check_open()
        self._open = False
        return self._conn[]._copy_in_end()

    def abort(
        mut self, reason: String = "aborted by the client"
    ) raises DbError:
        """End the copy keeping none of it."""
        self._check_open()
        self._open = False
        self._conn[]._copy_in_fail(reason)

    def _check_open(self) raises DbError:
        if not self._open:
            raise DbError.usage("postgres", "this COPY has already ended")

    def __deinit__(deinit self):
        if self._open:
            try:
                self._conn[]._copy_in_fail("dropped without finish")
            except:
                pass  # the connection marked itself broken


struct PgCopyOut[origin: MutOrigin](Movable):
    """A running `COPY ... TO STDOUT`. Each `next_chunk` is a piece of the
    output (PostgreSQL sends one row per chunk); None after the last.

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
    """

    var _conn: Pointer[PgConnection, Self.origin]

    def __init__(out self, conn: Pointer[PgConnection, Self.origin]):
        self._conn = conn

    def next_chunk(mut self) raises DbError -> Optional[List[UInt8]]:
        return self._conn[]._copy_out_next()

    def __deinit__(deinit self):
        try:
            self._conn[]._copy_out_drain()
        except:
            pass  # the connection marked itself broken
