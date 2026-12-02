"""Tests for the connection pool every driver shares, on a fake connection
that counts how often it opens and closes."""

from std.memory import Pointer
from std.testing import TestSuite, assert_equal

from dodo.db import DbError, PoolOptions
from dodo.db.pool import Connection, Pool, Pooled


@fieldwise_init
struct Counts(Movable):
    var opened: Int
    var closed: Int


@fieldwise_init
struct FakeConfig(Copyable):
    var counts_address: Int
    """Where the test keeps its `Counts`; it outlives every pool."""

    def counts(self) -> Pointer[Counts, MutUntrackedOrigin]:
        return Pointer[Counts, MutUntrackedOrigin](
            unsafe_from_address=self.counts_address
        )


struct FakeConnection(Connection):
    comptime Config = FakeConfig

    var config: FakeConfig

    def __init__(out self, config: FakeConfig):
        self.config = config.copy()

    @staticmethod
    def open(config: FakeConfig) raises DbError -> FakeConnection:
        config.counts()[].opened += 1
        return FakeConnection(config)

    def ping(mut self) -> Bool:
        return True

    def broken(self) -> Bool:
        return False

    def reset(mut self) -> Bool:
        return True

    def close(mut self):
        self.config.counts()[].closed += 1


def pool_of(mut counts: Counts) -> Pool[FakeConnection]:
    var config = FakeConfig(Int(Pointer(to=counts)))
    return Pool[FakeConnection](config, PoolOptions())


def checked_out(mut counts: Counts) raises -> Pooled[FakeConnection]:
    """A connection whose pool handle is gone once this returns."""
    var pool = pool_of(counts)
    return pool.acquire()


def test_a_connection_given_back_is_reused() raises:
    var counts = Counts(0, 0)
    var pool = pool_of(counts)
    for _ in range(3):
        var conn = pool.acquire()
        _ = conn^
    assert_equal(pool.open_count(), 1)
    assert_equal(pool.idle_count(), 1)
    _ = pool^
    assert_equal(counts.opened, 1)
    assert_equal(counts.closed, 1, "the last pool handle closes idle ones")


def test_a_connection_can_outlive_its_pool() raises:
    # Giving it back after the last pool handle was gone once freed the
    # pool first, then appended the connection to the freed idle list:
    # it was never closed, and the heap was written after free.
    var counts = Counts(0, 0)
    var conn = checked_out(counts)
    assert_equal(counts.closed, 0)
    _ = conn^
    assert_equal(counts.opened, 1)
    assert_equal(counts.closed, 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
