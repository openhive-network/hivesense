#!/usr/bin/env python3
"""Unit checks for how the syncer (scripts/sync_embeddings.py) applies ops for
posts hivemind deleted, including a deleted post re-created under the same
author/permlink (hivemind keeps the deleted row and adds a new one), and that
a batch applied as set statements ends where applying its ops one at a time in
sync_seq order does.

The database is a fake that holds hive_posts rows, post_data, posts_vectors,
posts_vectors_reduced and deleted_embeddings and answers the statements
resolve_batch_posts() and apply_batch() issue. Run like the other tests/unit
checks (no database or network needed).
"""
import io
import json
import logging
import os
import random
import sys
import unittest
from typing import Any
from unittest import mock

os.environ.setdefault("HIVESENSE_API", "http://upstream")
os.environ.setdefault("POSTGRES_URI", "postgresql://x")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "scripts"))
sys.path.insert(0, os.getcwd())  # the syncer image keeps sync_embeddings.py in its WORKDIR
import sync_embeddings as s  # noqa: E402

AUTHOR, PERMLINK = "alice", "hello-world"


Post = tuple[int, str, str, int, int]


class FakeDb:
    """hive_posts rows as (id, author, permlink, counter_deleted,
    block_num_created); posts_vectors as {(post_id, chunk): (sync_seq,
    embedding text)}; post_data as {post_id: (number_of_tokens,
    last_vectors_block)}."""

    def __init__(self, posts: list[Post], use_reduced: bool = False) -> None:
        self.posts = posts
        self.use_reduced = use_reduced
        self.chunks: dict[tuple[int, int], tuple[int, str]] = {}
        self.reduced: set[tuple[int, int]] = set()
        self.tombstones: list[tuple[int, int]] = []
        self.post_data_rows: dict[int, tuple[int, int]] = {}
        self.max_visible: int | None = None
        self.skipped = 0

    @property
    def vectors(self) -> dict[int, int]:
        """{post_id: sync_seq} of the posts that have vectors."""
        return {post_id: seq for (post_id, _), (seq, _) in self.chunks.items()}

    @vectors.setter
    def vectors(self, seqs: dict[int, int]) -> None:
        self.chunks = {(post_id, 0): (seq, "[0]") for post_id, seq in seqs.items()}

    @property
    def post_data(self) -> dict[int, int]:
        """{post_id: last_vectors_block}"""
        return {post_id: block for post_id, (_, block) in self.post_data_rows.items()}

    @post_data.setter
    def post_data(self, blocks: dict[int, int]) -> None:
        self.post_data_rows = {post_id: (0, block) for post_id, block in blocks.items()}

    def state(self) -> tuple[Any, ...]:
        return (self.chunks, self.reduced, sorted(self.tombstones), self.post_data_rows,
                self.max_visible, self.skipped)


class FakeCopy:
    def __init__(self, db: FakeDb) -> None:
        self.db = db

    def __enter__(self) -> "FakeCopy":
        return self

    def __exit__(self, *exc: object) -> None:
        return None

    def write(self, data: str) -> None:
        for line in io.StringIO(data):
            seq, post_id, chunk, embedding = line.rstrip("\n").split("\t")
            key = (int(post_id), int(chunk))
            assert key not in self.db.chunks, f"duplicate key {key}"
            assert int(post_id) in self.db.post_data_rows, "posts_vectors row without post_data"
            json.loads(embedding)
            self.db.chunks[key] = (int(seq), embedding)


class FakeCursor:
    def __init__(self, db: FakeDb) -> None:
        self.db = db
        self._rows: list[tuple[Any, ...]] = []

    def __enter__(self) -> "FakeCursor":
        return self

    def __exit__(self, *exc: object) -> None:
        return None

    def execute(self, sql: str, params: tuple[Any, ...] = ()) -> None:
        self._rows = []
        sql = " ".join(sql.split())
        if sql == " ".join(s.POST_ROWS_SQL.split()):
            keys = set(zip(*params))
            # ORDER BY counter_deleted, id
            self._rows = [(p[1], p[2], p[0], p[3], p[4])
                          for p in sorted(self.db.posts, key=lambda p: (p[3], p[0])) if (p[1], p[2]) in keys]
        elif "use_reduced_embeddings()" in sql:
            self._rows = [(self.db.use_reduced,)]
        elif sql.startswith("INSERT INTO hivesense_app.post_data"):
            assert len(set(params[0])) == len(params[0]), "post_data upsert touches a row twice"
            for post_id, tokens, block in zip(*params):
                self.db.post_data_rows[post_id] = (tokens, block)
        elif sql.startswith("DELETE FROM hivesense_app.posts_vectors_reduced WHERE post_id = ANY"):
            assert self.db.use_reduced
            self.db.reduced = {k for k in self.db.reduced if k[0] not in params[0]}
        elif sql.startswith("DELETE FROM hivesense_app.posts_vectors WHERE post_id = ANY"):
            assert not {k for k in self.db.reduced if k[0] in params[0]}, "reduced rows left behind"
            self.db.chunks = {k: v for k, v in self.db.chunks.items() if k[0] not in params[0]}
        elif sql.startswith("INSERT INTO hivesense_app.deleted_embeddings"):
            for row in zip(*params):
                assert row[0] in self.db.post_data_rows, "deleted_embeddings row without post_data"
                if row not in self.db.tombstones:
                    self.db.tombstones.append(row)
        elif sql.startswith("INSERT INTO hivesense_app.posts_vectors_reduced"):
            assert self.db.use_reduced
            self.db.reduced |= {k for k in self.db.chunks if k[0] in params[0]}
        elif sql.startswith("SELECT setval('hivesense_app.sync_seq'"):
            pass
        elif "SET max_visible_sync_seq" in sql:
            self.db.max_visible = params[0]
        elif "SET skipped_op_count" in sql:
            self.db.skipped += params[0]
        else:
            raise AssertionError(f"unexpected statement: {sql}")

    def copy(self, sql: str) -> FakeCopy:
        assert sql.startswith("COPY hivesense_app.posts_vectors (sync_seq, post_id, chunk_number, embedding)")
        return FakeCopy(self.db)

    def fetchone(self) -> tuple[Any, ...] | None:
        return self._rows[0] if self._rows else None

    def fetchall(self) -> list[tuple[Any, ...]]:
        return self._rows


class FakeConn:
    def __init__(self, db: FakeDb) -> None:
        self.db = db

    def cursor(self) -> FakeCursor:
        return FakeCursor(self.db)

    def rollback(self) -> None:
        return None


def op(kind: str, seq: int, last_vectors_block: int, author: str = AUTHOR,
       permlink: str = PERMLINK, chunks: int = 1) -> dict[str, Any]:
    return dict(op=kind, author=author, permlink=permlink, sync_seq=seq,
                number_of_tokens=300 + seq, last_vectors_block=last_vectors_block,
                embeddings=[] if kind == "delete" else [[0.1 * seq, -0.25, 1e-05 + c] for c in range(chunks)])


def apply(db: FakeDb, ops: list[dict[str, Any]]) -> None:
    """Apply ops as one batch, as the syncer's main loop does."""
    conn = FakeConn(db)
    resolved, absent, ignored = s.resolve_batch_posts(conn, ops, None)
    s.apply_batch(conn.cursor(), resolved, max(o["sync_seq"] for o in ops), absent)


def apply_one_at_a_time(db: FakeDb, ops: list[dict[str, Any]]) -> None:
    for o in ops:
        apply(db, [o])


# The old row (10) was created at block 100 and deleted at block 200; the
# re-post (20) was created at block 300.
DEAD, REPOST = (10, AUTHOR, PERMLINK, 1, 100), (20, AUTHOR, PERMLINK, 0, 300)


class DeletedPostOps(unittest.TestCase):
    def test_delete_of_old_row_keeps_the_reposts_vectors(self) -> None:
        # a primary's purge tombstones the old row after the re-post's insert;
        # its last_vectors_block is the old row's, before the re-post existed
        db = FakeDb([DEAD, REPOST])
        db.vectors = {10: 3, 20: 5}
        db.post_data = {20: 300}
        apply(db, [op("delete", 9, 100)])
        self.assertEqual(db.vectors, {20: 5})
        self.assertEqual(db.tombstones, [(10, 9)])
        self.assertEqual(db.post_data, {10: 100, 20: 300})

    def test_under_threshold_edit_of_repost_removes_the_live_rows_vectors(self) -> None:
        db = FakeDb([DEAD, REPOST])
        db.vectors = {10: 3, 20: 5}
        apply(db, [op("delete", 9, 300)])
        self.assertEqual(db.vectors, {})
        self.assertEqual(db.tombstones, [(20, 9)])

    def test_delete_before_local_hivemind_saw_the_deletion(self) -> None:
        # the delete is not covered by the hivemind head wait: the local row
        # can still be live, and it is that row's vectors that must go
        db = FakeDb([(10, AUTHOR, PERMLINK, 0, 100)])
        db.vectors = {10: 5}
        apply(db, [op("delete", 7, 200)])
        self.assertEqual(db.vectors, {})
        self.assertEqual(db.tombstones, [(10, 7)])

    def test_delete_of_deleted_post_removes_its_vectors(self) -> None:
        db = FakeDb([DEAD])
        db.vectors = {10: 5}
        apply(db, [op("delete", 7, 100)])
        self.assertEqual(db.vectors, {})
        self.assertEqual(db.tombstones, [(10, 7)])

    def test_delete_removes_every_deleted_row(self) -> None:
        db = FakeDb([DEAD, (15, AUTHOR, PERMLINK, 2, 150), REPOST])
        db.vectors = {10: 2, 15: 3, 20: 4}
        apply(db, [op("delete", 9, 150)])
        self.assertEqual(db.vectors, {20: 4})

    def test_insert_and_update_resolve_to_the_live_row(self) -> None:
        db = FakeDb([DEAD, REPOST])
        apply(db, [op("insert", 3, 300)])
        self.assertEqual(db.vectors, {20: 3})
        apply(db, [op("update", 4, 310)])
        self.assertEqual(db.vectors, {20: 4})
        self.assertEqual(db.post_data, {20: 310})

    def test_insert_of_the_old_row_lands_on_the_old_row(self) -> None:
        # a replica whose hivemind already holds both rows replays the chain
        db = FakeDb([DEAD, REPOST])
        apply(db, [op("insert", 1, 100)])
        self.assertEqual(db.vectors, {10: 1})

    def test_delete_then_recreate_stream(self) -> None:
        # the old row's delete precedes the re-post's insert in the chain, so
        # the re-post ends up with its own vectors only
        db = FakeDb([DEAD, REPOST])
        apply(db, [op("insert", 1, 100), op("delete", 2, 100), op("insert", 3, 300)])
        self.assertEqual(db.vectors, {20: 3})
        self.assertEqual(db.tombstones, [(10, 2)])

    def test_replay_never_leaves_the_old_body_on_an_unembedded_repost(self) -> None:
        # the re-post is under the token threshold: no op of its own follows
        db = FakeDb([DEAD, REPOST])
        apply(db, [op("insert", 1, 100), op("delete", 2, 100)])
        self.assertEqual(db.vectors, {})


class BatchedApply(unittest.TestCase):
    """A batch applied at once ends where its ops applied one at a time do."""

    def assert_same_as_one_at_a_time(self, posts: list[Post], ops: list[dict[str, Any]],
                                     use_reduced: bool = False) -> FakeDb:
        one, batched = FakeDb(posts, use_reduced), FakeDb(posts, use_reduced)
        apply_one_at_a_time(one, ops)
        apply(batched, ops)
        self.assertEqual(batched.state(), one.state())
        return batched

    def test_same_post_several_ops(self) -> None:
        db = self.assert_same_as_one_at_a_time([REPOST], [
            op("insert", 1, 300, chunks=3), op("update", 2, 310, chunks=2),
            op("delete", 3, 310), op("insert", 4, 320, chunks=1), op("update", 5, 330, chunks=2)])
        self.assertEqual(db.chunks.keys(), {(20, 0), (20, 1)})
        self.assertEqual(db.vectors, {20: 5})
        self.assertEqual(db.tombstones, [(20, 3)])
        self.assertEqual(db.post_data_rows, {20: (305, 330)})

    def test_delete_after_last_insert_leaves_no_vectors(self) -> None:
        db = self.assert_same_as_one_at_a_time([REPOST], [
            op("insert", 1, 300, chunks=2), op("delete", 2, 300)])
        self.assertEqual(db.chunks, {})
        self.assertEqual(db.post_data_rows, {20: (302, 300)})

    def test_recreated_post_with_purge_after_repost(self) -> None:
        db = self.assert_same_as_one_at_a_time([DEAD, REPOST], [
            op("insert", 1, 100, chunks=2), op("delete", 2, 100), op("insert", 3, 300, chunks=2),
            op("delete", 4, 100)], use_reduced=True)
        self.assertEqual(db.vectors, {20: 3})
        self.assertEqual(db.reduced, {(20, 0), (20, 1)})
        self.assertEqual(db.tombstones, [(10, 2), (10, 4)])

    def test_embeddings_reach_copy_unchanged(self) -> None:
        db = FakeDb([REPOST])
        embedding = [0.1, -2.5e-07, 3.0, 0.30000001192092896]
        apply(db, [dict(op("insert", 7, 300), embeddings=[embedding])])
        self.assertEqual(json.loads(db.chunks[(20, 0)][1]), embedding)
        self.assertEqual(db.max_visible, 7)

    def test_random_streams(self) -> None:
        # dave/absent is not in hivemind: its inserts are skipped, its deletes ignored
        mock.patch.object(s, "MISSING_POST_RETRIES", 0).start()
        mock.patch.object(s, "MISSING_POST_ACTION", "skip").start()
        self.addCleanup(mock.patch.stopall)
        logging.disable(logging.ERROR)
        self.addCleanup(logging.disable, logging.NOTSET)
        posts: list[Post] = [DEAD, REPOST, (15, AUTHOR, PERMLINK, 2, 150),
                             (30, "bob", "p", 0, 50), (40, "carol", "q", 1, 60), (41, "carol", "q", 0, 70)]
        keys = [(AUTHOR, PERMLINK), ("bob", "p"), ("carol", "q"), ("dave", "absent")]
        rng = random.Random(132)
        for _ in range(300):
            ops = []
            for seq in range(1, rng.randint(1, 25)):
                author, permlink = rng.choice(keys)
                kind = rng.choice(["insert", "update", "delete", "delete"])
                ops.append(op(kind, seq, rng.choice([40, 60, 100, 150, 300, 400]), author, permlink,
                              chunks=rng.randint(1, 3)))
            if ops:
                self.assert_same_as_one_at_a_time(posts, ops, use_reduced=rng.random() < 0.5)


if __name__ == "__main__":
    unittest.main()
