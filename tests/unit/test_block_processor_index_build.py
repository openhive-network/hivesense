#!/usr/bin/env python3
"""The block processor's HNSW index build (scripts/hivesense_block_processor.py).

process_blocks runs inside haf_app_driver.py's transaction, where
ensure_indexes_are_created can neither wait for hivemind nor commit between its
steps: it must run on a connection of its own, in autocommit mode, without
holding up the range, while another connection watches an early build with
stop_early_index_build and counts each build's launched workers with
verify_index_build_workers. psycopg2.connect and the driver's connection are
stubbed. No database needed.
"""
import os
import sys
import threading
import time
from concurrent.futures import Future
import unittest
from types import SimpleNamespace
from typing import Any, Self
from unittest import mock

import psycopg2

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "scripts"))
import hivesense_block_processor as bp

CALL = "CALL hivesense_app.ensure_indexes_are_created()"
CALL_CAUGHT_UP = "CALL hivesense_app.ensure_indexes_are_created(%s)"
CLIENT_CHECK = "SET client_connection_check_interval = '10s'"
STOP = "SELECT hivesense_app.stop_early_index_build()"
CANCELLED = "cancelled the early HNSW build (pid 7): hivemind is in stage MASSIVE_WITH_INDEXES, not MASSIVE_WITHOUT_INDEXES"
BUILDING = "SELECT pid, started FROM hivesense_app.building_index_build()"
VERIFY = "SELECT cancelled, message FROM hivesense_app.verify_index_build_workers(%s)"
SHORT = ("Cancelled the HNSW build (pid 7): it launched 0 parallel workers, fewer than the 8 it needs "
         "(hnsw_min_build_workers); it builds again once enough are free")
CLEAR_FINALIZING = "SELECT hivesense_app.set_index_build_finalizing(FALSE)"


class DriverCursor:
    """The driver connection's cursor: answers process_blocks' queries for a
    range with no posts, in the live stage unless the connection is caught
    up no further than `early_due` allows, with the HNSW index as `index` has it."""

    def __init__(self: Self, statements: list[str], index: SimpleNamespace, caught_up: bool, early_due: bool,
                 caught_up_due: bool) -> None:
        self.statements = statements
        self.index = index
        self.caught_up = caught_up
        self.early_due = early_due
        self.caught_up_due = caught_up_due
        self.result: Any = None

    def execute(self: Self, sql: str, params: Any = None) -> None:
        self.statements.append(sql)
        if "get_current_stage_name" in sql:
            self.result = ("live" if self.caught_up else "MASSIVE_PROCESSING",)
        elif "get_hnsw_index_name" in sql:
            self.result = (not self.index.exists,)
        elif "massive_sync_finished" in sql:
            self.result = (self.caught_up,)
        elif "caught_up_index_build_due" in sql:
            self.result = (self.caught_up_due, 112363114, "HAF restores its indexes and hivemind, at HAF's last block, finalizes its massive sync (hivemind's committed block 112363114, HAF's last block 112363114, HAF ready false, HAF sync state LIVE)")
        elif "early_index_build_due" in sql:
            self.result = (self.early_due,)
        elif "posts_in_range" in sql:
            self.result = ([],)

    def fetchone(self: Self) -> Any:
        return self.result


class DriverConnection:
    def __init__(self: Self, password: str | None, index: SimpleNamespace,
                 caught_up: bool = True, early_due: bool = False, caught_up_due: bool = False) -> None:
        self.statements: list[str] = []
        self.index = index
        self.caught_up = caught_up
        self.early_due = early_due
        self.caught_up_due = caught_up_due
        self.info = SimpleNamespace(dsn_parameters={"host": "haf", "user": "hivesense_owner", "dbname": "haf_block_log"},
                                    password=password)

    def cursor(self: Self) -> DriverCursor:
        return DriverCursor(self.statements, self.index, self.caught_up, self.early_due, self.caught_up_due)


class BuildConnection:
    """A connection of the build or of its watcher: records the autocommit mode
    each statement ran in. The CALL sends a server notice, and `release` holds
    it until set; then it fails with `error` or creates the index. Each STOP
    answers the next of `stops`, then None; BUILDING answers `building` (a
    build's pid and start, or None), VERIFY the next of `verdicts`."""

    def __init__(self: Self, dsn: str, error: Exception | None, release: threading.Event, stops: list[str],
                 index: SimpleNamespace, building: list[Any], verdicts: list[tuple[bool, str]]) -> None:
        self.dsn = dsn
        self.index = index
        self.autocommit = False
        self.notices: Any = []
        self.calls: list[tuple[str, bool]] = []
        self.params: list[Any] = []
        self.closed = False
        self.error = error
        self.release = release
        self.stops = stops
        self.building = building
        self.verdicts = verdicts
        self.result: Any = None

    def cursor(self: Self) -> "BuildConnection":
        return self

    def __enter__(self: Self) -> "BuildConnection":
        return self

    def __exit__(self: Self, *exc: object) -> None:
        pass

    def execute(self: Self, sql: str, params: Any = None) -> None:
        self.calls.append((sql, self.autocommit))
        self.params.append(params)
        if sql == STOP:
            self.result = (self.stops.pop(0) if self.stops else None,)
            return
        if sql == BUILDING:
            self.result = self.building[0]
            return
        if sql == VERIFY:
            self.result = self.verdicts.pop(0)
            return
        if sql not in (CALL, CALL_CAUGHT_UP):
            return
        self.notices.append("NOTICE:  Waiting to build the HNSW index (for 00:00:00): hivemind is busy\n")
        self.release.wait(5)
        if self.error is not None:
            raise self.error
        self.index.exists = True

    def fetchone(self: Self) -> Any:
        return self.result

    def close(self: Self) -> None:
        self.closed = True


def build_future() -> Future[None]:
    """The block processor's started build."""
    future = bp._INDEX_BUILD
    assert future is not None, "no index build was started"
    return future


class IndexBuild(unittest.TestCase):
    def setUp(self: Self) -> None:
        self.enterContext(mock.patch.object(bp, "_CONFIG", {}))
        self.enterContext(mock.patch.object(bp, "_INDEX_BUILD", None))
        self.enterContext(mock.patch.object(bp, "_INDEX_BUILD_FAILED_AT", None))
        self.enterContext(mock.patch.object(bp, "_FINALIZING_CLEARED", False))
        self.index = SimpleNamespace(exists=False)
        self.builds: list[BuildConnection] = []
        self.release = threading.Event()
        self.error: Exception | None = None
        self.stops: list[str] = []
        self.building: list[Any] = [None]
        self.verdicts: list[tuple[bool, str]] = []

        def connect(dsn: str) -> BuildConnection:
            conn = BuildConnection(dsn, self.error, self.release, self.stops, self.index, self.building,
                                   self.verdicts)
            self.builds.append(conn)
            return conn

        self.enterContext(mock.patch.object(psycopg2, "connect", connect))

    def build_connections(self: Self) -> list[BuildConnection]:
        """The connections that ran the CALL."""
        return [c for c in self.builds if any(sql in (CALL, CALL_CAUGHT_UP) for sql, _ in c.calls)]

    def test_builds_once_on_its_own_autocommit_connection_without_holding_the_range(self: Self) -> None:
        driver = DriverConnection("secret", self.index)
        with self.assertLogs("hivesense", "INFO") as logs:
            bp.process_blocks(driver, 1, 10)  # returns while the build is still running
            self.assertFalse(build_future().done())
            self.release.set()
            build_future().result(5)
            bp.process_blocks(driver, 11, 20)
        self.assertNotIn(CALL, driver.statements)
        self.assertEqual(len(self.build_connections()), 1)
        build = self.build_connections()[0]
        self.assertEqual(build.calls, [(CLIENT_CHECK, True), (CALL, True)])
        self.assertTrue(all(c.closed for c in self.builds))
        self.assertEqual(psycopg2.extensions.parse_dsn(build.dsn),
                         {"host": "haf", "user": "hivesense_owner", "dbname": "haf_block_log", "password": "secret"})
        self.assertIn("INFO:hivesense:NOTICE:  Waiting to build the HNSW index (for 00:00:00): hivemind is busy",
                      logs.output)
        self.assertEqual(sum("massive_sync_finished" in s for s in driver.statements), 1)

    def test_connects_without_a_password_when_the_driver_has_none(self: Self) -> None:
        self.release.set()
        bp.process_blocks(DriverConnection(None, self.index), 1, 10)
        build_future().result(5)
        self.assertNotIn("password", psycopg2.extensions.parse_dsn(self.build_connections()[0].dsn))

    def test_a_failed_build_is_logged_and_retried_once_the_backoff_ends(self: Self) -> None:
        self.error = psycopg2.errors.DiskFull("could not resize shared memory segment")
        self.release.set()
        driver = DriverConnection("secret", self.index)
        bp.process_blocks(driver, 1, 10)
        with self.assertRaises(psycopg2.errors.DiskFull):
            build_future().result(5)
        with self.assertLogs("hivesense", "ERROR") as logs:
            bp.process_blocks(driver, 11, 20)  # the range goes on
        self.assertIn("could not resize shared memory segment", logs.output[0])
        self.assertIsNone(bp._INDEX_BUILD)
        bp.process_blocks(driver, 21, 30)
        self.assertEqual(len(self.build_connections()), 1)  # no retry before the backoff ends

        self.error = None
        with mock.patch.object(bp, "INDEX_BUILD_RETRY_SECONDS", 0):
            bp.process_blocks(driver, 31, 40)
        build_future().result(5)
        self.assertEqual(len(self.build_connections()), 2)
        self.assertTrue(self.index.exists)
        self.assertTrue(all(c.closed for c in self.builds))

    def test_rebuilds_an_index_dropped_after_its_build_ended(self: Self) -> None:
        self.release.set()
        driver = DriverConnection("secret", self.index, caught_up=False, early_due=True)
        bp.process_blocks(driver, 1, 10)
        build_future().result(5)
        bp.process_blocks(driver, 11, 20)
        self.assertEqual(len(self.build_connections()), 1)

        self.index.exists = False  # dropped by the operator, who turned early builds off
        driver.early_due = False
        driver.caught_up = True
        bp.process_blocks(driver, 21, 30)
        build_future().result(5)
        self.assertEqual(len(self.build_connections()), 2)
        self.assertTrue(self.index.exists)

    def test_starts_no_second_build_while_one_is_in_flight(self: Self) -> None:
        driver = DriverConnection("secret", self.index)
        bp.process_blocks(driver, 1, 10)
        bp.process_blocks(driver, 11, 20)
        self.release.set()
        build_future().result(5)
        self.assertEqual(len(self.build_connections()), 1)
        self.assertEqual(sum("massive_sync_finished" in s for s in driver.statements), 1)

    def test_builds_early_once_due_before_the_massive_sync_ends(self: Self) -> None:
        self.release.set()
        driver = DriverConnection("secret", self.index, caught_up=False)
        bp.process_blocks(driver, 1, 10)
        self.assertIsNone(bp._INDEX_BUILD)
        driver.early_due = True
        bp.process_blocks(driver, 11, 20)
        build_future().result(5)
        bp.process_blocks(driver, 21, 30)
        self.assertEqual(len(self.build_connections()), 1)
        self.assertEqual(sum("early_index_build_due" in s for s in driver.statements), 2)

    def test_builds_the_end_of_sync_index_once_caught_up_with_hivemind_before_haf_is_live(self: Self) -> None:
        self.release.set()
        driver = DriverConnection("secret", self.index, caught_up=False, early_due=True, caught_up_due=True)
        with self.assertLogs("hivesense", "INFO") as logs:
            bp.process_blocks(driver, 112363100, 112363114)
            build_future().result(5)
        self.assertIn("block 112363114: hivesense has caught up with hivemind's committed head 112363114, and "
                      "HAF restores its indexes and hivemind, at HAF's last block, finalizes its massive sync "
                      "(hivemind's committed block 112363114, HAF's last block 112363114, HAF ready false, "
                      "HAF sync state LIVE): building", "\n".join(logs.output))
        build = self.build_connections()[0]
        self.assertEqual(build.calls, [(CLIENT_CHECK, True), (CALL_CAUGHT_UP, True)])
        self.assertEqual(build.params, [None, (112363114,)])
        self.assertFalse(any("early_index_build_due" in s for s in driver.statements))  # not an early build

    def test_builds_nothing_before_caught_up_with_a_finalized_hivemind(self: Self) -> None:
        driver = DriverConnection("secret", self.index, caught_up=False)
        bp.process_blocks(driver, 1, 10)
        self.assertIsNone(bp._INDEX_BUILD)
        self.assertEqual(sum("caught_up_index_build_due" in s for s in driver.statements), 1)

    def test_watches_the_build_on_its_own_autocommit_connection_until_it_ends(self: Self) -> None:
        self.enterContext(mock.patch.object(bp, "EARLY_BUILD_WATCH_SECONDS", 0.01))
        self.stops.append(CANCELLED)
        with self.assertLogs("hivesense", "INFO") as logs:
            bp.process_blocks(DriverConnection("secret", self.index, caught_up=False, early_due=True), 1, 10)
            deadline = time.monotonic() + 5
            while not any(CANCELLED in line for line in logs.output) and time.monotonic() < deadline:
                time.sleep(0.01)
            self.release.set()
            build_future().result(5)
        self.assertIn(f"WARNING:hivesense:{CANCELLED}", logs.output)
        watchers = [c for c in self.builds if c not in self.build_connections()]
        self.assertEqual(len(watchers), 1)
        self.assertTrue(watchers[0].calls)
        self.assertEqual(set(watchers[0].calls), {(STOP, True), (BUILDING, True)})
        self.assertTrue(all(c.closed for c in self.builds))

    def test_cancels_a_build_short_of_workers_once_after_the_check_delay(self: Self) -> None:
        self.enterContext(mock.patch.object(bp, "EARLY_BUILD_WATCH_SECONDS", 0.01))
        self.enterContext(mock.patch.object(bp, "WORKER_CHECK_SECONDS", 0.05))
        self.building[0] = (7, "2026-12-10 22:29:42+00")
        self.verdicts.append((True, SHORT))
        with self.assertLogs("hivesense", "INFO") as logs:
            bp.process_blocks(DriverConnection("secret", self.index, caught_up_due=True, caught_up=False), 1, 10)
            deadline = time.monotonic() + 5
            while not any(SHORT in line for line in logs.output) and time.monotonic() < deadline:
                time.sleep(0.01)
            time.sleep(0.15)  # the same build is not checked again
            self.release.set()
            build_future().result(5)
        self.assertIn(f"WARNING:hivesense:{SHORT}", logs.output)
        watchers = [c for c in self.builds if c not in self.build_connections()]
        self.assertEqual([p for (sql, _), p in zip(watchers[0].calls, watchers[0].params) if sql == VERIFY], [(7,)])

    def test_the_first_range_of_a_process_clears_the_finalizing_flag(self: Self) -> None:
        self.index.exists = True
        driver = DriverConnection("secret", self.index)
        bp.process_blocks(driver, 1, 10)
        bp.process_blocks(driver, 11, 20)
        self.assertEqual(driver.statements.count(CLEAR_FINALIZING), 1)


if __name__ == "__main__":
    unittest.main()
