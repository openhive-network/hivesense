#!/usr/bin/env python3
"""The syncer's early HNSW index build (scripts/sync_embeddings.py).

start_early_index_build runs ensure_indexes_are_created in a background thread,
on an autocommit connection of its own, while a second autocommit connection
polls stop_early_index_build until the CALL returns. psycopg's async
connections are stubbed: no database or network needed.
"""
import asyncio
import os
import sys
import threading
import time
import unittest
from typing import Any, Self
from unittest import mock

import psycopg

os.environ.setdefault("HIVESENSE_API", "http://upstream")
os.environ.setdefault("POSTGRES_URI", "postgresql://x")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "scripts"))
sys.path.insert(0, os.getcwd())  # the syncer image keeps sync_embeddings.py in its WORKDIR
import sync_embeddings as s

CALL = "CALL hivesense_app.ensure_indexes_are_created()"
CLIENT_CHECK = "SET client_connection_check_interval = '10s'"
STOP = "SELECT hivesense_app.stop_early_index_build()"
CANCELLED = "cancelled the early HNSW build (pid 7): hivemind is in stage MASSIVE_WITH_INDEXES, not MASSIVE_WITHOUT_INDEXES"


class FakeAsyncConnection:
    """An async connection of the build or of its watcher: records each
    statement with its autocommit mode. The CALL waits for `release`; each STOP
    answers the next of `stops`, then None."""

    def __init__(self: Self, autocommit: bool, release: threading.Event, stops: list[str],
                 error: Exception | None) -> None:
        self.autocommit = autocommit
        self.release = release
        self.stops = stops
        self.error = error
        self.calls: list[tuple[str, bool]] = []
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

    async def execute(self: Self, sql: str) -> "FakeAsyncConnection":
        self.calls.append((sql, self.autocommit))
        if sql == STOP:
            self.result = (self.stops.pop(0) if self.stops else None,)
        elif sql == CALL:
            while not self.release.is_set():
                await asyncio.sleep(0.005)
            if self.error is not None:
                raise self.error
        return self

    async def fetchone(self: Self) -> Any:
        return self.result


class EarlyIndexBuild(unittest.TestCase):
    def setUp(self: Self) -> None:
        self.release = threading.Event()
        self.stops: list[str] = []
        self.error: Exception | None = None
        self.connections: list[FakeAsyncConnection] = []

        async def connect(dsn: str, autocommit: bool = False) -> FakeAsyncConnection:
            conn = FakeAsyncConnection(autocommit, self.release, self.stops, self.error)
            self.connections.append(conn)
            return conn

        self.enterContext(mock.patch.object(psycopg.AsyncConnection, "connect", connect))
        self.enterContext(mock.patch.object(s, "EARLY_BUILD_WATCH_SECONDS", 0.01))

    def of(self: Self, sql: str) -> list[FakeAsyncConnection]:
        return [c for c in self.connections if any(stmt == sql for stmt, _ in c.calls)]

    def test_builds_in_the_background_while_a_watcher_polls_until_the_build_ends(self: Self) -> None:
        self.stops.append(CANCELLED)
        with self.assertLogs(level="WARNING") as logs:
            build = s.start_early_index_build()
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
        self.assertEqual(set(watchers[0].calls), {(STOP, True)})
        self.assertTrue(all(c.closed for c in self.connections))
        polls = len(watchers[0].calls)
        time.sleep(0.05)
        self.assertEqual(len(watchers[0].calls), polls)  # the watcher stopped with the build

    def test_a_failed_build_is_raised_by_its_future_and_stops_the_watcher(self: Self) -> None:
        self.error = psycopg.errors.DiskFull("could not resize shared memory segment")
        self.release.set()
        build = s.start_early_index_build()
        with self.assertRaises(psycopg.errors.DiskFull):
            build.result(5)
        self.assertTrue(all(c.closed for c in self.connections))


if __name__ == "__main__":
    unittest.main()
