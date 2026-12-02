"""Live tests: dodo.db.postgres against PostgreSQL and CockroachDB in Docker.

    docker compose -f tests/live/db/compose.yaml up -d --wait
    pixi run tests-db
"""

from std.collections import Optional
from std.os import getenv
from std.testing import assert_equal, assert_false, assert_true

from dodo.db import DbError, Param, PoolOptions
from dodo.db.postgres import PgEvent, PgListener, Postgres
from dodo.runtime._libc_time import monotonic_now_ms


def postgres_url() -> String:
    return getenv(
        "DODO_TEST_POSTGRES",
        "postgres://dodo:dodo-test@127.0.0.1:45432/dodo?sslmode=prefer",
    )


def cockroach_url() -> String:
    return getenv(
        "DODO_TEST_COCKROACH",
        "postgres://root@127.0.0.1:46257/defaultdb?sslmode=disable",
    )


@fieldwise_init
struct User(Movable):
    var id: Int
    var name: String
    var score: Float64
    var active: Bool
    var note: Optional[String]


def setup(db: Postgres) raises:
    _ = db.execute_script(
        "drop table if exists dodo_users;"
        " create table dodo_users (id int8 primary key, name text not null,"
        " score float8, active bool, note text, data bytea)"
    )


def check_round_trip(db: Postgres) raises:
    setup(db)
    var evil = String("bob'); drop table dodo_users;-- héllo 🦤")
    var inserted = db.execute(
        (
            "insert into dodo_users (id, name, score, active, note) values"
            " ($1, $2, $3, $4, $5), ($6, $7, $8, $9, $10)"
        ),
        1,
        "ada",
        9.5,
        True,
        Param.null(),
        2,
        evil,
        -1.25,
        False,
        Optional[String]("n"),
    )
    assert_equal(inserted, 2)
    var rows = db.query(
        "select * from dodo_users where id >= $1 order by id", 1
    )
    assert_equal(len(rows), 2)
    assert_equal(rows[0].int("id"), 1)
    assert_equal(rows[0].string("name"), "ada")
    assert_equal(rows[0].float("score"), 9.5)
    assert_true(rows[0].bool("active"))
    assert_true(rows[0].is_null("note"))
    assert_equal(rows[1].string("name"), evil)
    assert_false(rows[1].bool("active"))

    var users = rows.to[User]()
    assert_equal(len(users), 2)
    assert_equal(users[1].name, evil)
    assert_false(Bool(users[0].note))
    assert_equal(users[1].note.value(), "n")

    var count = 0
    for row in rows:
        count += row.int("id")
    assert_equal(count, 3)


def check_bytes(db: Postgres) raises:
    setup(db)
    var data = List[UInt8]()
    for i in range(256):
        data.append(UInt8(i))
    _ = db.execute(
        "insert into dodo_users (id, name, data) values ($1, $2, $3)",
        7,
        "bin",
        Param.bytes(data),
    )
    var back = db.query("select data from dodo_users where id = $1", 7)[
        0
    ].bytes("data")
    assert_equal(len(back), 256)
    for i in range(256):
        assert_equal(Int(back[i]), i)


def check_one_and_first(db: Postgres) raises:
    setup(db)
    _ = db.execute(
        "insert into dodo_users (id, name, active) values ($1, $2, $3)",
        5,
        "solo",
        True,
    )
    var rows = db.query(
        "select id, name, score, active, note from dodo_users where id = $1", 5
    )
    var failed = False
    try:
        _ = rows.one[User]()
    except e:
        failed = True
        assert_equal(e.kind, DbError.DECODE)
    assert_true(failed, "NULL score should not fill a Float64 field")
    var none = db.query(
        "select id, name, score, active, note from dodo_users where id = $1",
        999,
    )
    assert_false(Bool(none.first[User]()))
    failed = False
    try:
        _ = db.query("select id from dodo_users").to[User]()
    except e:
        failed = True
        assert_equal(e.kind, DbError.USAGE)
    assert_true(failed, "missing columns should fail")


def check_errors_keep_connection(db: Postgres) raises:
    var single = Postgres(postgres_url(), pool_of(1))
    _ = single  # keep the explicit pool alive in this scope
    var failed = False
    try:
        _ = db.query("selec 1")
    except e:
        failed = True
        assert_equal(e.kind, DbError.SERVER)
        assert_equal(e.code, "42601")
    assert_true(failed, "bad SQL should fail")
    assert_equal(db.query("select 1 + $1::int8 as two", 1)[0].int("two"), 2)


def check_duplicate(db: Postgres) raises:
    setup(db)
    _ = db.execute("insert into dodo_users (id, name) values ($1, $2)", 1, "a")
    var failed = False
    try:
        _ = db.execute(
            "insert into dodo_users (id, name) values ($1, $2)", 1, "b"
        )
    except e:
        failed = True
        assert_true(e.is_duplicate())
    assert_true(failed, "duplicate key should fail")


def abandon_transaction(db: Postgres) raises:
    """Dropped without commit: rolled back when it goes back to the pool."""
    var abandoned = db.transaction()
    _ = abandoned.execute(
        "insert into dodo_users (id, name) values ($1, $2)", 2, "dropped"
    )


def check_transactions(db: Postgres) raises:
    setup(db)
    var tx = db.transaction()
    _ = tx.execute(
        "insert into dodo_users (id, name) values ($1, $2)", 1, "kept"
    )
    tx.commit()
    abandon_transaction(db)
    var tx2 = db.transaction()
    _ = tx2.execute(
        "insert into dodo_users (id, name) values ($1, $2)", 3, "rolled back"
    )
    tx2.rollback()
    var rows = db.query("select id from dodo_users order by id")
    assert_equal(len(rows), 1)
    assert_equal(rows[0].int("id"), 1)


def check_large(db: Postgres) raises:
    var big = String()
    for _ in range(100_000):
        big += "0123456789"
    var echoed = db.query("select $1::text as big", big)[0].string("big")
    assert_equal(echoed.byte_length(), 1_000_000)
    var many = db.query("select g as n from generate_series(1, 20000) g")
    assert_equal(len(many), 20000)
    assert_equal(many[19999].int("n"), 20000)


def check_script(db: Postgres) raises:
    _ = db.execute_script(
        "drop table if exists dodo_script; create table dodo_script (n int8);"
        " insert into dodo_script values (1), (2), (3)"
    )
    assert_equal(
        db.query("select count(*) as c from dodo_script")[0].int("c"), 3
    )


def pool_of(size: Int) -> PoolOptions:
    var options = PoolOptions()
    options.max_size = size
    options.acquire_timeout_ms = 300
    return options^


def check_pool_limits(url: String) raises:
    var db = Postgres(url, pool_of(1))
    var held = db.connection()
    var failed = False
    try:
        _ = db.query("select 1")
    except e:
        failed = True
        assert_equal(e.kind, DbError.POOL_TIMEOUT)
    assert_true(failed, "second checkout should time out")
    _ = held^
    assert_equal(db.query("select 1 as one")[0].int("one"), 1)
    assert_equal(db.open_count(), 1)
    assert_equal(db.idle_count(), 1)


def check_bad_password() raises:
    var db = Postgres(
        "postgres://dodo:wrong@127.0.0.1:45432/dodo?sslmode=disable"
    )
    var failed = False
    try:
        _ = db.query("select 1")
    except e:
        failed = True
        assert_equal(e.kind, DbError.AUTH)
        assert_equal(e.code, "28P01")
    assert_true(failed, "wrong password should fail")
    assert_equal(db.open_count(), 0)


def check_unreachable() raises:
    var db = Postgres(
        "postgres://dodo@127.0.0.1:1/dodo?sslmode=disable&connect_timeout_ms=500"
    )
    var failed = False
    try:
        _ = db.query("select 1")
    except e:
        failed = True
        assert_equal(e.kind, DbError.CONNECT)
    assert_true(failed, "closed port should fail")


def uses_tls(db: Postgres) raises -> Bool:
    return db.query("select ssl from pg_stat_ssl where pid = pg_backend_pid()")[
        0
    ].bool("ssl")


def fails_to_connect(url: String, why: String) raises:
    var db = Postgres(url)
    var failed = False
    try:
        _ = db.query("select 1")
    except e:
        failed = True
        assert_equal(e.kind, DbError.CONNECT)
    assert_true(failed, why)


def check_tls_modes() raises:
    """Modes as in libpq: prefer and require encrypt without checking the
    certificate; verify-full checks it against sslrootcert."""
    var base = "postgres://dodo:dodo-test@127.0.0.1:45432/dodo?sslmode="
    assert_true(uses_tls(Postgres(base + "prefer")), "prefer should encrypt")
    assert_true(uses_tls(Postgres(base + "require")), "require should encrypt")
    assert_false(uses_tls(Postgres(base + "disable")), "disable should not")
    fails_to_connect(
        base + "verify-full", "a self-signed cert should not verify"
    )
    var verified = Postgres(
        "postgres://dodo:dodo-test@localhost:45432/dodo?sslmode=verify-full&sslrootcert="
        + test_ca()
    )
    assert_true(uses_tls(verified), "verify-full should encrypt")
    # Trusted, but it names localhost, not 127.0.0.1.
    fails_to_connect(
        base + "verify-full&sslrootcert=" + test_ca(),
        "the cert does not name 127.0.0.1",
    )
    fails_to_connect(
        "postgres://root@127.0.0.1:46257/defaultdb?sslmode=require",
        "require must fail when the server has no TLS",
    )


# ── LISTEN/NOTIFY ───────────────────────────────────────────────────────────


def expect_event(event: PgEvent, kind: Int, payload: String = "") raises:
    assert_equal(event.kind, kind, String(event))
    assert_equal(event.payload, payload, String(event))


def check_notifications(db: Postgres) raises:
    var listener = db.listener()
    listener.listen("dodo jobs")
    listener.listen('odd "name" 🦤')
    db.notify("dodo jobs", "one")
    var event = listener.wait(5_000)
    expect_event(event, PgEvent.NOTIFICATION, "one")
    assert_equal(event.channel, "dodo jobs")
    assert_true(event.sender_pid > 0)
    db.notify('odd "name" 🦤', "two")
    var odd = listener.wait(5_000)
    expect_event(odd, PgEvent.NOTIFICATION, "two")
    assert_equal(odd.channel, 'odd "name" 🦤')

    # Sent on commit only, and duplicates in one transaction once.
    var tx = db.transaction()
    tx.notify("dodo jobs", "same")
    tx.notify("dodo jobs", "same")
    tx.notify("dodo jobs", "other")
    expect_event(listener.wait(300), PgEvent.TIMEOUT)
    tx.commit()
    expect_event(listener.wait(5_000), PgEvent.NOTIFICATION, "same")
    expect_event(listener.wait(5_000), PgEvent.NOTIFICATION, "other")
    expect_event(listener.wait(300), PgEvent.TIMEOUT)

    var rolled_back = db.transaction()
    rolled_back.notify("dodo jobs", "never")
    rolled_back.rollback()
    expect_event(listener.wait(300), PgEvent.TIMEOUT)

    listener.unlisten("dodo jobs")
    db.notify("dodo jobs", "unheard")
    db.notify('odd "name" 🦤', "heard")
    expect_event(listener.wait(5_000), PgEvent.NOTIFICATION, "heard")
    listener.unlisten_all()
    db.notify('odd "name" 🦤', "unheard")
    expect_event(listener.wait(300), PgEvent.TIMEOUT)

    var longest = String()
    for _ in range(7999):
        longest += "x"
    listener.listen("big")
    db.notify("big", longest)
    var big = listener.wait(5_000)
    assert_equal(big.payload.byte_length(), 7999)
    var failed = False
    try:
        db.notify("big", longest + "x")
    except e:
        failed = True
        assert_equal(e.kind, DbError.USAGE)
    assert_true(failed, "an 8000-byte payload should be refused")
    listener.close()


def check_listener_reconnects(db: Postgres) raises:
    var listener = PgListener(
        "postgres://dodo:dodo-test@127.0.0.1:45432/dodo?application_name=dodo-listener"
    )
    listener.listen("dodo jobs")
    var pids = db.query(
        "select pid from pg_stat_activity where application_name = $1",
        "dodo-listener",
    )
    assert_equal(len(pids), 1)
    _ = db.query("select pg_terminate_backend($1)", pids[0].int("pid"))
    var started = monotonic_now_ms()
    expect_event(listener.wait(5_000), PgEvent.RECONNECTED)
    print("    reconnected in", monotonic_now_ms() - started, "ms")
    db.notify("dodo jobs", "after")
    expect_event(listener.wait(5_000), PgEvent.NOTIFICATION, "after")
    listener.close()


def check_listen_unsupported(db: Postgres) raises:
    """CockroachDB has no LISTEN: the server's error comes back."""
    var listener = db.listener()
    var failed = False
    try:
        listener.listen("jobs")
    except e:
        failed = True
        assert_equal(e.kind, DbError.SERVER)
    assert_true(failed, "cockroach should refuse LISTEN")


# ── COPY ────────────────────────────────────────────────────────────────────


def setup_copy(db: Postgres) raises:
    _ = db.execute_script(
        "drop table if exists dodo_prices; create table dodo_prices (id int8"
        " primary key, symbol text not null, close float8, note text)"
    )


def check_copy_text_and_csv(db: Postgres) raises:
    setup_copy(db)
    var text = String(
        "1\tADA\t9.5\t\\N\n",
        "2\tBOB\t-1.25\ttab\\there\n",
    )
    assert_equal(db.copy_in("copy dodo_prices from stdin", text), 2)
    var csv = String(
        '3,CSV,1.5,"comma, quote "" and\nnewline"\n',
        "4,NUL,,\n",
    )
    assert_equal(
        db.copy_in("copy dodo_prices from stdin with (format csv)", csv), 2
    )
    var rows = db.query("select * from dodo_prices order by id")
    assert_equal(len(rows), 4)
    assert_true(rows[0].is_null("note"))
    assert_equal(rows[1].string("note"), "tab\there")
    assert_equal(rows[2].string("note"), 'comma, quote " and\nnewline')
    assert_true(rows[3].is_null("close"))
    var out = db.copy_out(
        "copy (select * from dodo_prices order by id) to stdout with (format"
        " csv)"
    )
    assert_equal(
        String(from_utf8_lossy=Span(out)),
        String(
            "1,ADA,9.5,\n",
            "2,BOB,-1.25,tab\there\n",
            '3,CSV,1.5,"comma, quote "" and\nnewline"\n',
            "4,NUL,,\n",
        ),
    )


def check_copy_failures(url: String) raises:
    var single = Postgres(url, pool_of(1))
    setup_copy(single)
    var failed = False
    try:
        _ = single.copy_in(
            "copy dodo_prices from stdin", "1\tA\t1\t\\N\nx\tB\t2\t\\N\n"
        )
    except e:
        failed = True
        assert_equal(e.kind, DbError.SERVER)
        assert_equal(e.code, "22P02")
    assert_true(failed, "a bad row should fail the copy")
    # Nothing was kept, and the one connection is still good.
    assert_equal(
        single.query("select count(*) as c from dodo_prices")[0].int("c"), 0
    )
    assert_equal(single.open_count(), 1)

    var conn = single.connection()
    var copy = conn.conn().copy_in_start("copy dodo_prices from stdin")
    copy.write("5\tE\t5\t\\N\n")
    copy.abort("changed my mind")
    _ = copy^
    _ = conn^
    assert_equal(
        single.query("select count(*) as c from dodo_prices")[0].int("c"), 0
    )

    failed = False
    try:
        _ = single.copy_in("copy no_such_table from stdin", "1\n")
    except e:
        failed = True
        assert_equal(e.code, "42P01")
    assert_true(failed, "a missing table should fail")
    failed = False
    try:
        _ = single.copy_out("copy dodo_prices from stdin")
    except e:
        failed = True
        assert_equal(e.kind, DbError.USAGE)
    assert_true(failed, "copy_out of a COPY FROM should fail")
    failed = False
    try:
        _ = single.execute_script("copy dodo_prices to stdout")
    except e:
        failed = True
        assert_equal(e.kind, DbError.USAGE)
    assert_true(failed, "COPY TO STDOUT through execute_script should fail")
    assert_equal(single.query("select 1 as one")[0].int("one"), 1)
    assert_equal(single.open_count(), 1)


def check_copy_in_transaction(db: Postgres) raises:
    setup_copy(db)
    var tx = db.transaction()
    var copy = tx.copy_in_start("copy dodo_prices (id, symbol) from stdin")
    copy.write("1\tA\n")
    copy.write("2\t")
    copy.write("B\n")
    assert_equal(copy.finish(), 2)
    _ = copy^
    assert_equal(
        String(
            from_utf8_lossy=Span(tx.copy_out("copy dodo_prices (id) to stdout"))
        ),
        "1\n2\n",
    )
    tx.rollback()
    assert_equal(
        db.query("select count(*) as c from dodo_prices")[0].int("c"), 0
    )


def million_rows() -> String:
    var text = String()
    for i in range(1_000_000):
        text += String(i, "\tS", i % 500, "\t", i, ".5\n")
    return text^


def check_copy_million(db: Postgres, label: String) raises:
    setup_copy(db)
    var text = million_rows()
    var started = monotonic_now_ms()
    var conn = db.connection()
    var copy = conn.conn().copy_in_start(
        "copy dodo_prices (id, symbol, close) from stdin"
    )
    var at = 0
    var bytes = text.as_bytes()
    while at < len(bytes):
        var end = min(at + 10_000, len(bytes))
        copy.write(bytes[at:end])
        at = end
    assert_equal(copy.finish(), 1_000_000)
    _ = copy^
    var copy_ms = monotonic_now_ms() - started

    started = monotonic_now_ms()
    var out = conn.conn().copy_out_start(
        "copy dodo_prices (id, symbol, close) to stdout"
    )
    var back = 0
    var chunks = 0
    while True:
        var chunk = out.next_chunk()
        if not chunk:
            break
        back += len(chunk.value())
        chunks += 1
    _ = out^
    _ = conn^
    var out_ms = monotonic_now_ms() - started
    assert_equal(back, len(bytes))
    assert_equal(chunks, 1_000_000)

    setup_copy(db)
    started = monotonic_now_ms()
    insert_in_batches(db, 1_000_000, 1_000)
    var insert_ms = monotonic_now_ms() - started
    assert_equal(
        db.query("select count(*) as c from dodo_prices")[0].int("c"), 1_000_000
    )
    print(
        "    ",
        label,
        ": 1M rows: copy_in",
        copy_ms,
        "ms, copy_out",
        out_ms,
        "ms, multi-row insert (1000 rows each)",
        insert_ms,
        "ms",
    )


def insert_in_batches(db: Postgres, rows: Int, batch: Int) raises:
    """The same rows as one multi-row INSERT per `batch` rows, the way
    to bulk load without COPY."""
    var sql = String("insert into dodo_prices (id, symbol, close) values ")
    for row in range(batch):
        if row > 0:
            sql += ", "
        var first = row * 3 + 1
        sql += String("($", first, ", $", first + 1, ", $", first + 2, ")")
    var conn = db.connection()
    var start = 0
    while start < rows:
        var params = List[Param](capacity=batch * 3)
        for i in range(start, start + batch):
            params.append(Param(i))
            params.append(Param(String("S", i % 500)))
            params.append(Param(Float64(i) + 0.5))
        _ = conn.conn().execute(sql, params)
        start += batch


def test_ca() -> String:
    return getenv("DODO_TEST_CA", "build/db-certs/server.crt")


def run_suite(label: String, url: String) raises:
    var db = Postgres(url)
    check_copy_text_and_csv(db)
    check_copy_failures(url)
    check_copy_in_transaction(db)
    check_copy_million(db, label)
    check_round_trip(db)
    check_bytes(db)
    check_one_and_first(db)
    check_errors_keep_connection(db)
    check_duplicate(db)
    check_transactions(db)
    check_large(db)
    check_script(db)
    check_pool_limits(url)
    print("  ", label, ": ok")


def test_postgres() raises:
    run_suite("postgres", postgres_url())
    var db = Postgres(postgres_url())
    check_notifications(db)
    check_listener_reconnects(db)
    check_bad_password()
    check_unreachable()
    check_tls_modes()


def test_cockroach() raises:
    run_suite("cockroach", cockroach_url())
    check_listen_unsupported(Postgres(cockroach_url()))


def main() raises:
    test_postgres()
    test_cockroach()
    print("test_postgres: 2 passed")
