#!/usr/bin/env python3
"""Unit checks for the syncer's batch post resolution (scripts/sync_embeddings.py).

Run from the syncer image (no database or network needed):
    docker run --rm -v "$PWD/tests:/tests:ro" <syncer image> python /tests/unit/test_sync_missing_posts.py
or locally with scripts/ on the path.
"""
import os
import sys
import unittest
from typing import Any
from unittest import mock

os.environ.setdefault("HIVESENSE_API", "http://upstream")
os.environ.setdefault("POSTGRES_URI", "postgresql://x")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "scripts"))
sys.path.insert(0, os.getcwd())  # the syncer image keeps sync_embeddings.py in its WORKDIR
import sync_embeddings as s  # noqa: E402


class FakeCursor:
    """Answers the batch post lookup from a {(author, permlink): post_id} map
    of live posts; records the keys of each lookup."""

    def __init__(self, posts: dict[tuple[str, str], int]) -> None:
        self.posts = posts
        self.lookups: list[list[tuple[str, str]]] = []
        self._rows: list[tuple[Any, ...]] = []

    def __enter__(self) -> "FakeCursor":
        return self

    def __exit__(self, *exc: object) -> None:
        return None

    def execute(self, sql: str, params: tuple[list[str], list[str]]) -> None:
        assert sql is s.POST_ROWS_SQL, sql
        keys = list(zip(*params))
        self.lookups.append(keys)
        self._rows = [(*k, self.posts[k], 0, 1) for k in keys if k in self.posts]

    def fetchall(self) -> list[tuple[Any, ...]]:
        return self._rows


class FakeConn:
    def __init__(self, posts: dict[tuple[str, str], int]) -> None:
        self.cur = FakeCursor(posts)
        self.rollbacks = 0

    def cursor(self) -> FakeCursor:
        return self.cur

    def rollback(self) -> None:
        self.rollbacks += 1


def op(kind: str, author: str, permlink: str, block: int, seq: int = 1) -> dict[str, Any]:
    return dict(op=kind, author=author, permlink=permlink, last_vectors_block=block, sync_seq=seq)


class ResolveBatchPosts(unittest.TestCase):
    def setUp(self) -> None:
        self.sleep = mock.patch.object(s.time, "sleep").start()
        mock.patch.object(s, "MISSING_POST_RETRIES", 3).start()
        self.addCleanup(mock.patch.stopall)

    def resolve(self, posts: dict[tuple[str, str], int], ops: list[dict[str, Any]],
                max_block: int | None) -> tuple[FakeConn, Any]:
        conn = FakeConn(posts)
        return conn, s.resolve_batch_posts(conn, ops, max_block)

    def test_missing_delete_is_noop_under_exit(self) -> None:
        mock.patch.object(s, "MISSING_POST_ACTION", "exit").start()
        ops = [op("delete", "web2.support", "mvbv27cddaj1jr", 110842292)]
        with self.assertLogs(level="WARNING") as logs:
            conn, (resolved, absent, ignored) = self.resolve({}, ops, None)
        self.assertEqual((resolved, absent, ignored), ([], 0, 1))
        self.assertEqual(conn.cur.lookups, [[("web2.support", "mvbv27cddaj1jr")]])
        self.sleep.assert_not_called()
        self.assertTrue(any("web2.support/mvbv27cddaj1jr" in line for line in logs.output))
        self.assertFalse(any("None" in line for line in logs.output))

    def test_missing_delete_alongside_resolved_ops(self) -> None:
        mock.patch.object(s, "MISSING_POST_ACTION", "exit").start()
        ins = op("insert", "alice", "p1", 100, seq=1)
        gone = op("delete", "bob", "p2", 200, seq=2)
        dele = op("delete", "carol", "p3", 90, seq=3)
        conn, (resolved, absent, ignored) = self.resolve(
            {("alice", "p1"): 11, ("carol", "p3"): 33}, [ins, gone, dele], 100)
        self.assertEqual(resolved, [s.ResolvedOp(ins, 11, [11]), s.ResolvedOp(dele, 33, [33])])
        self.assertEqual((absent, ignored), (0, 1))
        self.sleep.assert_not_called()
        # one lookup for the whole batch
        self.assertEqual(conn.cur.lookups, [[("alice", "p1"), ("bob", "p2"), ("carol", "p3")]])

    def test_missing_insert_retries_then_exits(self) -> None:
        mock.patch.object(s, "MISSING_POST_ACTION", "exit").start()
        ops = [op("insert", "alice", "gone", 500)]
        with self.assertLogs(level="WARNING") as logs, self.assertRaises(SystemExit) as cm:
            self.resolve({}, ops, 500)
        self.assertEqual(cm.exception.code, 1)
        self.assertEqual(self.sleep.call_count, 3)
        retries = [line for line in logs.output if "not found after block" in line]
        self.assertEqual(len(retries), 3)
        self.assertTrue(all("after block 500;" in line and "alice/gone" in line for line in retries))

    def test_missing_insert_skipped_under_skip(self) -> None:
        mock.patch.object(s, "MISSING_POST_ACTION", "skip").start()
        ops = [op("insert", "alice", "gone", 500), op("insert", "bob", "here", 400, seq=2)]
        with self.assertLogs(level="WARNING"):
            conn, (resolved, absent, ignored) = self.resolve({("bob", "here"): 7}, ops, 500)
        self.assertEqual(resolved, [s.ResolvedOp(ops[1], 7, [7])])
        self.assertEqual((absent, ignored), (1, 0))
        self.assertEqual(self.sleep.call_count, 3)
        # each retry re-queries only the posts still missing, after a rollback
        self.assertEqual(conn.cur.lookups[1:], [[("alice", "gone")]] * 3)
        self.assertEqual(conn.rollbacks, 3)

    def test_missing_inserts_retry_together(self) -> None:
        mock.patch.object(s, "MISSING_POST_ACTION", "skip").start()
        ops = [op("insert", "alice", "gone", 500), op("insert", "bob", "gone", 400, seq=2),
               op("update", "alice", "gone", 500, seq=3)]
        with self.assertLogs(level="WARNING"):
            conn, (resolved, absent, ignored) = self.resolve({}, ops, 500)
        self.assertEqual((resolved, absent, ignored), ([], 3, 0))
        self.assertEqual(self.sleep.call_count, 3)
        self.assertEqual(conn.cur.lookups[1:], [[("alice", "gone"), ("bob", "gone")]] * 3)

    def test_delete_counts_a_late_post_only_after_an_insert_waited_for_it(self) -> None:
        mock.patch.object(s, "MISSING_POST_ACTION", "exit").start()
        posts: dict[tuple[str, str], int] = {}
        conn = FakeConn(posts)
        self.sleep.side_effect = lambda _: posts.setdefault(("alice", "late"), 42)
        before = op("delete", "alice", "late", 400, seq=1)
        ins = op("insert", "alice", "late", 500, seq=2)
        after = op("delete", "alice", "late", 500, seq=3)
        with self.assertLogs(level="WARNING"):
            resolved, absent, ignored = s.resolve_batch_posts(conn, [before, ins, after], 500)
        self.assertEqual(resolved, [s.ResolvedOp(ins, 42, [42]), s.ResolvedOp(after, 42, [42])])
        self.assertEqual((absent, ignored), (0, 1))

    def test_insert_found_during_retries(self) -> None:
        mock.patch.object(s, "MISSING_POST_ACTION", "exit").start()
        posts: dict[tuple[str, str], int] = {}
        conn = FakeConn(posts)
        self.sleep.side_effect = lambda _: posts.setdefault(("alice", "late"), 42)
        with self.assertLogs(level="WARNING"):
            resolved, absent, ignored = s.resolve_batch_posts(
                conn, [op("insert", "alice", "late", 500)], 500)
        self.assertEqual([r.post_id for r in resolved], [42])
        self.assertEqual((absent, ignored), (0, 0))
        self.assertEqual(self.sleep.call_count, 1)


class NextContextBlock(unittest.TestCase):
    def test_delete_with_latest_edit_block_does_not_advance(self) -> None:
        batch = [s.ResolvedOp(op("insert", "alice", "p1", 4_826_900), 1, [1]),
                 s.ResolvedOp(op("delete", "bob", "p2", 60_810_743, seq=2), 2, [2])]
        self.assertEqual(s.next_context_block(batch, 4_800_000), 4_826_900)

    def test_delete_only_batch_leaves_block_unchanged(self) -> None:
        batch = [s.ResolvedOp(op("delete", "bob", "p2", 60_810_743), 2, [2])]
        self.assertEqual(s.next_context_block(batch, 4_800_000), 4_800_000)
        self.assertIsNone(s.next_context_block(batch, None))

    def test_lower_batch_does_not_rewind(self) -> None:
        first = s.next_context_block([s.ResolvedOp(op("insert", "alice", "p1", 5_000_000), 1, [1])], None)
        second = s.next_context_block([s.ResolvedOp(op("insert", "carol", "p3", 4_961_302), 3, [3])], first)
        self.assertEqual((first, second), (5_000_000, 5_000_000))

    def test_empty_batch_keeps_current(self) -> None:
        self.assertEqual(s.next_context_block([], 123), 123)
        self.assertIsNone(s.next_context_block([], None))


if __name__ == "__main__":
    unittest.main(verbosity=2)
