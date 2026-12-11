#!/usr/bin/env python3
"""The syncer's HNSW index build (scripts/sync_embeddings.py).

start_background_index_build runs ensure_indexes_are_created in a background
thread, on an autocommit connection of its own, while a second autocommit
connection polls stop_early_index_build until the CALL returns, and once per
build counts its launched workers with verify_index_build_workers. IndexBuild
decides after each batch, and while the syncer has caught up with hivemind,
whether to build, from the database's state. psycopg's connections
are stubbed: no database or network needed.
"""
import asyncio
import os
import sys
import threading
import time
import unittest
from datetime import datetime, timedelta, timezone
from concurrent.futures import Future
from typing import Any, Self
from unittest import mock

import psycopg

os.environ.setdefault("HIVESENSE_API", "http://upstream")
os.environ.setdefault("POSTGRES_URI", "postgresql://x")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "scripts"))
sys.path.insert(0, os.getcwd())  # the syncer image keeps sync_embeddings.py in its WORKDIR
import sync_embeddings as s

CALL = "CALL hivesense_app.ensure_indexes_are_created()"
CALL_CAUGHT_UP = "CALL hivesense_app.ensure_indexes_are_created(%s)"
CLIENT_CHECK = "SET client_connection_check_interval = '10s'"
STOP = "SELECT hivesense_app.stop_early_index_build()"
CANCELLED = "cancelled the early HNSW build (pid 7): hivemind is in stage MASSIVE_WITH_INDEXES, not MASSIVE_WITHOUT_INDEXES"
BUILDING = "SELECT pid, started FROM hivesense_app.building_index_build()"
VERIFY = "SELECT cancelled, message FROM hivesense_app.verify_index_build_workers(%s)"
SHORT = ("Cancelled the HNSW build (pid 7): it launched 0 parallel workers, fewer than the 8 it needs "
         "(hnsw_min_build_workers); it builds again once enough are free")
LAUNCHED = "The HNSW build (pid 7) launched 8 parallel workers (at least 8 needed)"


class FakeAsyncConnection:
    """An async connection of the build or of its watcher: records each
    statement with its autocommit mode. The CALL waits for `release`; each STOP
    answers the next of `stops`, then None; BUILDING answers `building` (a
    build's pid and start, or None), VERIFY the next of `verdicts`."""

    def __init__(self: Self, autocommit: bool, release: threading.Event, stops: list[str],
                 error: Exception | None, building: list[Any], verdicts: list[tuple[bool, str]]) -> None:
        self.autocommit = autocommit
        self.release = release
        self.stops = stops
        self.error = error
        self.building = building
        self.verdicts = verdicts
        self.calls: list[tuple[str, bool]] = []
        self.params: list[Any] = []
        self.closed = False
        self.result: Any = None

    async def __aenter__(self: Self) -> "FakeAsyncConnection":
        return self

    async def __aexit__(self: Self, *exc: object) -> None:
        self.closed = True

    def add_notice_handler(self: Self, handler: Any) -> None:
        pass

    def cursor(self: Self) -> "FakeAsyncConnection":
        return self

    async def execute(self: Self, sql: str, params: Any = None) -> "FakeAsyncConnection":
        self.calls.append((sql, self.autocommit))
        self.params.append(params)
        if sql == STOP:
            self.result = (self.stops.pop(0) if self.stops else None,)
        elif sql == BUILDING:
            self.result = self.building[0]
        elif sql == VERIFY:
            self.result = self.verdicts.pop(0)
        elif sql in (CALL, CALL_CAUGHT_UP):
            while not self.release.is_set():
                await asyncio.sleep(0.005)
            if self.error is not None:
                raise self.error
        return self

    async def fetchone(self: Self) -> Any:
        return self.result


class AsyncConnectionStubs(unittest.TestCase):
    def setUp(self: Self) -> None:
        self.release = threading.Event()
        self.stops: list[str] = []
        self.error: Exception | None = None
        self.building: list[Any] = [None]
        self.verdicts: list[tuple[bool, str]] = []
        self.connections: list[FakeAsyncConnection] = []

        async def connect(dsn: str, autocommit: bool = False) -> FakeAsyncConnection:
            conn = FakeAsyncConnection(autocommit, self.release, self.stops, self.error, self.building, self.verdicts)
            self.connections.append(conn)
            return conn

        self.enterContext(mock.patch.object(psycopg.AsyncConnection, "connect", connect))
        self.enterContext(mock.patch.object(s, "EARLY_BUILD_WATCH_SECONDS", 0.01))

    def of(self: Self, sql: str) -> list[FakeAsyncConnection]:
        return [c for c in self.connections if any(stmt == sql for stmt, _ in c.calls)]


class EarlyIndexBuild(AsyncConnectionStubs):
    def test_builds_in_the_background_while_a_watcher_polls_until_the_build_ends(self: Self) -> None:
        self.stops.append(CANCELLED)
        with self.assertLogs(level="WARNING") as logs:
            build = s.start_background_index_build()
            deadline = time.monotonic() + 5
            while not any(CANCELLED in line for line in logs.output) and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertFalse(build.done())  # the syncer is not held up meanwhile
            self.release.set()
            build.result(5)
        self.assertIn(f"WARNING:root:{CANCELLED}", logs.output)
        builds, watchers = self.of(CALL), self.of(STOP)
        self.assertEqual(len(builds), 1)
        self.assertEqual(builds[0].calls, [(CLIENT_CHECK, True), (CALL, True)])
        self.assertEqual(len(watchers), 1)
        self.assertEqual(set(watchers[0].calls), {(STOP, True), (BUILDING, True)})
        self.assertTrue(all(c.closed for c in self.connections))
        polls = len(watchers[0].calls)
        time.sleep(0.05)
        self.assertEqual(len(watchers[0].calls), polls)  # the watcher stopped with the build

    def wait_for_verifies(self: Self, count: int) -> list[Any]:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            verifies = [p for c in self.of(VERIFY) for (sql, _), p in zip(c.calls, c.params) if sql == VERIFY]
            if len(verifies) >= count:
                return verifies
            time.sleep(0.01)
        self.fail(f"fewer than {count} worker checks ran")

    def test_counts_each_builds_workers_once_after_the_check_delay_and_logs_a_cancel(self: Self) -> None:
        self.enterContext(mock.patch.object(s, "WORKER_CHECK_SECONDS", 0.05))
        self.verdicts.extend([(True, SHORT), (False, LAUNCHED)])
        started = datetime(2026, 12, 10, 22, 29, 42, tzinfo=timezone.utc)
        self.building[0] = (7, started)
        with self.assertLogs(level="INFO") as logs:
            build = s.start_background_index_build(112363114)
            self.assertEqual(self.wait_for_verifies(1), [(7,)])
            # the same session rebuilds after the cancel: a new transaction start
            self.building[0] = (7, started + timedelta(minutes=5))
            self.assertEqual(self.wait_for_verifies(2), [(7,), (7,)])
            time.sleep(0.15)  # no second check of either build
            self.release.set()
            build.result(5)
        self.assertEqual(len(self.wait_for_verifies(2)), 2)
        self.assertIn(f"WARNING:root:{SHORT}", logs.output)
        self.assertIn(f"INFO:root:{LAUNCHED}", logs.output)

    def test_checks_no_workers_before_the_build_has_built_for_the_check_delay(self: Self) -> None:
        self.building[0] = (7, datetime(2026, 12, 10, 22, 29, 42, tzinfo=timezone.utc))
        build = s.start_background_index_build()
        time.sleep(0.1)  # several polls, well within WORKER_CHECK_SECONDS
        self.release.set()
        build.result(5)
        self.assertEqual(self.of(VERIFY), [])
        self.assertTrue(self.of(BUILDING))

    def test_a_failed_build_is_raised_by_its_future_and_stops_the_watcher(self: Self) -> None:
        self.error = psycopg.errors.DiskFull("could not resize shared memory segment")
        self.release.set()
        build = s.start_background_index_build()
        with self.assertRaises(psycopg.errors.DiskFull):
            build.result(5)
        self.assertTrue(all(c.closed for c in self.connections))


class SyncConnection:
    """The syncer's main connection, answering IndexBuild's queries: whether an
    early build is `early_due`, whether an end-of-sync build is
    `caught_up_due`, and the creation time of a block `block_age` seconds old."""

    def __init__(self: Self, early_due: bool, block_age: float, caught_up_due: bool = False) -> None:
        self.early_due = early_due
        self.caught_up_due = caught_up_due
        self.block_age = block_age
        self.statements: list[str] = []
        self.params: list[Any] = []
        self.result: Any = None

    def cursor(self: Self) -> "SyncConnection":
        return self

    def __enter__(self: Self) -> "SyncConnection":
        return self

    def __exit__(self: Self, *exc: object) -> None:
        pass

    def execute(self: Self, sql: str, params: Any = None) -> None:
        self.statements.append(sql)
        self.params.append(params)
        if "early_index_build_due" in sql:
            self.result = (self.early_due,)
        elif "caught_up_index_build_due" in sql:
            self.result = (self.caught_up_due, "HAF restores its indexes and hivemind, at HAF's last block, finalizes its massive sync (hivemind's committed block 112363114, HAF's last block 112363114, HAF ready false, HAF sync state LIVE)")
        elif "hafd.blocks" in sql:
            created_at = datetime.now(timezone.utc) - timedelta(seconds=self.block_age)
            self.result = (created_at.replace(tzinfo=None),)

    def fetchone(self: Self) -> Any:
        return self.result

    def commit(self: Self) -> None:
        pass


class IndexBuildStubs(AsyncConnectionStubs):
    def setUp(self: Self) -> None:
        super().setUp()
        self.enterContext(mock.patch.object(s, "ensure_connection_alive", lambda conn: conn))
        self.early_builds: list[Future[None]] = []
        start = s.start_background_index_build

        def start_recorded(caught_up_block: int | None = None) -> Future[None]:
            self.early_builds.append(start(caught_up_block))
            return self.early_builds[-1]

        self.enterContext(mock.patch.object(s, "start_background_index_build", start_recorded))
        self.build = s.IndexBuild()


class IndexBuildDecision(IndexBuildStubs):
    def test_builds_an_index_dropped_after_an_early_build_completed_within_one_batch(self: Self) -> None:
        self.release.set()
        conn = SyncConnection(early_due=True, block_age=3600)
        self.build.after_batch(conn, 100)
        self.early_builds[0].result(5)
        self.assertEqual(len(self.of(CALL)), 1)

        # the operator drops the index and turns early builds off; hivemind is
        # live and the syncer caught up, so index_build_wait_reason() is NULL
        conn.early_due = False
        conn.block_age = 3
        self.build.after_batch(conn, 101)
        self.assertEqual(len(self.of(CALL)), 2)
        self.assertEqual(self.of(CALL)[1].calls, [(CLIENT_CHECK, True), (CALL, True)])
        self.assertEqual(len(self.early_builds), 1)

    def test_starts_an_early_build_again_once_the_last_one_ended(self: Self) -> None:
        self.release.set()
        conn = SyncConnection(early_due=True, block_age=3600)
        self.build.after_batch(conn, 100)
        self.early_builds[0].result(5)
        self.build.after_batch(conn, 101)  # the index went missing again
        self.early_builds[1].result(5)
        self.assertEqual(len(self.of(CALL)), 2)

    def test_starts_no_second_build_while_an_early_build_is_in_flight(self: Self) -> None:
        conn = SyncConnection(early_due=True, block_age=3)
        self.build.after_batch(conn, 100)
        self.build.after_batch(conn, 101)
        self.assertEqual(len(self.early_builds), 1)
        self.assertEqual(sum("early_index_build_due" in sql for sql in conn.statements), 1)
        self.assertNotIn("hafd.blocks", " ".join(conn.statements))
        self.release.set()
        self.early_builds[0].result(5)

    def test_a_failed_early_build_is_logged_and_retried_once_the_backoff_ends(self: Self) -> None:
        self.error = psycopg.errors.DiskFull("could not resize shared memory segment")
        self.release.set()
        conn = SyncConnection(early_due=True, block_age=3600)
        self.build.after_batch(conn, 100)
        with self.assertRaises(psycopg.errors.DiskFull):
            self.early_builds[0].result(5)
        with self.assertLogs(level="ERROR") as logs:
            self.build.after_batch(conn, 101)  # the syncer goes on
        self.assertIn("could not resize shared memory segment", logs.output[0])
        self.assertEqual(len(self.early_builds), 1)  # no retry before the backoff ends

        self.error = None
        with mock.patch.object(s, "INDEX_BUILD_RETRY_SECONDS", 0):
            self.build.after_batch(conn, 102)
        self.early_builds[1].result(5)
        self.assertEqual(len(self.early_builds), 2)


class CaughtUpIndexBuild(IndexBuildStubs):
    def test_builds_the_end_of_sync_index_in_the_background_once_due(self: Self) -> None:
        conn = SyncConnection(early_due=False, block_age=3600, caught_up_due=True)
        with self.assertLogs(level="INFO") as logs:
            self.build.when_caught_up(conn, 112363170, 112363114, "the next batch waits for hivemind to reach block 112363170")
        self.assertFalse(self.early_builds[0].done())  # the syncer is not held up meanwhile
        self.assertEqual(conn.params, [(112363170,)])
        self.assertIn("hivesense has caught up with hivemind's committed head 112363114 "
                      "(the next batch waits for hivemind to reach block 112363170), and HAF restores its indexes "
                      "and hivemind, at HAF's last block, finalizes its massive sync (hivemind's committed block "
                      "112363114, HAF's last block 112363114, HAF ready false, HAF sync state LIVE)", logs.output[0])
        self.release.set()
        self.early_builds[0].result(5)
        builds = self.of(CALL_CAUGHT_UP)
        self.assertEqual(len(builds), 1)
        self.assertEqual(builds[0].calls, [(CLIENT_CHECK, True), (CALL_CAUGHT_UP, True)])
        self.assertEqual(builds[0].params, [None, (112363170,)])
        self.assertEqual(self.of(CALL), [])

    def test_starts_no_build_while_not_due(self: Self) -> None:
        conn = SyncConnection(early_due=False, block_age=3600, caught_up_due=False)
        self.build.when_caught_up(conn, 100, 100, "the upstream, at block 105, has no more ops")
        self.assertEqual(self.early_builds, [])
        self.assertEqual(sum("caught_up_index_build_due" in sql for sql in conn.statements), 1)

    def test_starts_no_second_build_while_one_is_in_flight(self: Self) -> None:
        conn = SyncConnection(early_due=True, block_age=3, caught_up_due=True)
        self.build.when_caught_up(conn, 100, 100, "the upstream, at block 105, has no more ops")
        self.build.when_caught_up(conn, 100, 100, "the upstream, at block 105, has no more ops")
        self.build.after_batch(conn, 101)  # neither an early nor a synchronous build
        self.assertEqual(len(self.early_builds), 1)
        self.assertEqual(conn.statements, [s.CAUGHT_UP_BUILD_DUE])
        self.release.set()
        self.early_builds[0].result(5)


if __name__ == "__main__":
    unittest.main()
