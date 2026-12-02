"""PostgreSQL and CockroachDB, over the PostgreSQL wire protocol v3.

```mojo
from dodo.db.postgres import Postgres

var db = Postgres("postgres://dodo:secret@localhost:5432/app")
var users = db.query("select id, name from users where active = $1", True).to[User]()
```

Parameters travel apart from the SQL text, so they can't change the
statement. Authentication: SCRAM-SHA-256, MD5, cleartext and trust. See
ADR-0009.

`PgListener` waits for `NOTIFY`s and `copy_in`/`copy_out` bulk-load and
dump rows with `COPY` (ADR-0011).
"""

from .client import PgTransaction, Postgres
from .connection import PgConfig, PgConnection
from .copy import PgCopyIn, PgCopyOut
from .listener import PgEvent, PgListener
from .protocol import PgNotification
