#!/usr/bin/env python3
"""The syncer's batched apply (scripts/sync_embeddings.py) against a real
hivesense install: an op stream applied in batches leaves posts_vectors,
post_data, deleted_embeddings and (in reduced mode) posts_vectors_reduced
identical to the row-by-row apply the syncer used before it batched (kept here
as the reference), and a batch killed before its commit resumes without
duplicates or gaps.

    python3 tests/integration/sync_apply_test.py <postgres url>

Seeds its own hivemind rows (accounts 9301-9399, permlinks and posts
900301-900399), cleans them and the hivesense rows of their posts up, and puts
max_visible_sync_seq, skipped_op_count and the sync_seq sequence back as found.
"""
import os
import random
import struct
import sys
from typing import Any

import psycopg

os.environ.setdefault("HIVESENSE_API", "http://upstream")
os.environ.setdefault("POSTGRES_URI", sys.argv[1] if len(sys.argv) > 1 else "")
sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "..", "scripts"))
import sync_embeddings as s  # noqa: E402

# posts the stream touches: (author, permlink, [(counter_deleted, block_num_created)])
POSTS = [
    *[(f"sync-apply-{i}", f"sync-apply-post-{i}", [(0, 1000 + i)]) for i in range(20)],
    # deleted and re-created: the dead row and the re-post
    ("sync-apply-r1", "sync-apply-recreated-1", [(1, 100), (0, 300)]),
    ("sync-apply-r2", "sync-apply-recreated-2", [(1, 100), (2, 150), (0, 300)]),
    # deleted, not re-created
    ("sync-apply-d1", "sync-apply-deleted", [(1, 200)]),
]
# an author/permlink hivemind does not have: its inserts are skipped, its deletes ignored
ABSENT = ("sync-apply-absent", "sync-apply-never-synced")
ACCOUNT_IDS = range(9301, 9400)
POST_IDS = range(900301, 900400)


def seed(cur: Any) -> list[int]:
    cur.execute("SET LOCAL session_replication_role = replica")
    unseed(cur)
    post_ids = []
    post_id = POST_IDS.start
    for n, (author, permlink, rows) in enumerate(POSTS):
        account_id = ACCOUNT_IDS.start + n
        permlink_id = POST_IDS.start + n
        cur.execute("INSERT INTO hivemind_app.hive_accounts (id, name, created_at) VALUES (%s, %s, '2026-01-01')",
                    (account_id, author))
        cur.execute("INSERT INTO hivemind_app.hive_permlink_data (id, permlink) VALUES (%s, %s)",
                    (permlink_id, permlink))
        for counter_deleted, block in rows:
            cur.execute(
                "INSERT INTO hivemind_app.hive_posts (id, root_id, parent_id, author_id, permlink_id, category_id, "
                "created_at, depth, block_num, block_num_created, counter_deleted) "
                "VALUES (%s, %s, 0, %s, %s, 0, '2026-01-01', 0, %s, %s, %s)",
                (post_id, post_id, account_id, permlink_id, block, block, counter_deleted))
            post_ids.append(post_id)
            post_id += 1
    return post_ids


def unseed(cur: Any) -> None:
    ids = list(POST_IDS)
    clear_hivesense(cur, ids)
    cur.execute("DELETE FROM hivemind_app.hive_posts WHERE id = ANY(%s)", (ids,))
    cur.execute("DELETE FROM hivemind_app.hive_permlink_data WHERE id = ANY(%s)", (ids,))
    cur.execute("DELETE FROM hivemind_app.hive_accounts WHERE id = ANY(%s)", (list(ACCOUNT_IDS),))


def has_reduced(cur: Any) -> bool:
    cur.execute("SELECT to_regclass('hivesense_app.posts_vectors_reduced') IS NOT NULL")
    return bool(cur.fetchone()[0])


def clear_hivesense(cur: Any, ids: list[int]) -> None:
    if has_reduced(cur):
        cur.execute("DELETE FROM hivesense_app.posts_vectors_reduced WHERE post_id = ANY(%s)", (ids,))
    cur.execute("DELETE FROM hivesense_app.posts_vectors WHERE post_id = ANY(%s)", (ids,))
    cur.execute("DELETE FROM hivesense_app.deleted_embeddings WHERE post_id = ANY(%s)", (ids,))
    cur.execute("DELETE FROM hivesense_app.post_data WHERE post_id = ANY(%s)", (ids,))


def float4(rng: random.Random) -> float:
    # the upstream serves float4 values (posts_vectors' vector/halfvec)
    value: float = struct.unpack("f", struct.pack("f", rng.uniform(-1, 1)))[0]
    return value


def op_stream(first_seq: int, dims: int) -> list[dict[str, Any]]:
    """Several ops per post, in sync_seq order, re-created posts' dead and live rows
    both addressed through last_vectors_block, and the absent post."""
    rng = random.Random(132)
    keys = [(a, p) for a, p, _ in POSTS] + [ABSENT]
    ops = []
    for seq in range(first_seq, first_seq + 400):
        author, permlink = rng.choice(keys)
        kind = rng.choice(["insert", "update", "update", "delete"])
        ops.append(dict(
            sync_seq=seq, op=kind, author=author, permlink=permlink,
            number_of_tokens=rng.randint(75, 2000),
            last_vectors_block=rng.choice([120, 160, 250, 300, 1005, 1100, 1300]),
            embeddings=[] if kind == "delete" else
            [[float4(rng) for _ in range(dims)] for _ in range(rng.randint(1, 4))]))
    return ops


# ---- the syncer's row-by-row apply before batching (the reference) ----------

_REF_LOOKUP_SQL = """
SELECT hp.id
  FROM hivemind_app.hive_posts       hp
  JOIN hivemind_app.hive_accounts    ha  ON ha.id  = hp.author_id
  JOIN hivemind_app.hive_permlink_data pd ON pd.id = hp.permlink_id
 WHERE ha.name = %s
   AND pd.permlink = %s
 ORDER BY hp.counter_deleted
 LIMIT 1;
"""

_REF_ROWS_SQL = """
SELECT hp.id, hp.counter_deleted, hp.block_num_created
  FROM hivemind_app.hive_posts       hp
  JOIN hivemind_app.hive_accounts    ha  ON ha.id  = hp.author_id
  JOIN hivemind_app.hive_permlink_data pd ON pd.id = hp.permlink_id
 WHERE ha.name = %s
   AND pd.permlink = %s
 ORDER BY hp.counter_deleted;
"""


def _ref_resolve_op_rows(cur: Any, op: dict[str, Any], post_id: int) -> tuple[int, list[int]]:
    cur.execute(_REF_ROWS_SQL, (op["author"], op["permlink"]))
    rows = cur.fetchall()
    dead = [row[0] for row in rows if row[1] > 0]
    live = next((row for row in rows if row[1] == 0), None)
    block = op.get("last_vectors_block")
    if live is not None and (not dead or block is None or block >= live[2]):
        return live[0], sorted({live[0], *dead})
    return (dead[-1] if dead else post_id), dead


def _ref_apply_op(cur: Any, op: dict[str, Any], post_id: int) -> None:
    post_id, targets = _ref_resolve_op_rows(cur, op, post_id)
    cur.execute(
        """
        INSERT INTO hivesense_app.post_data
          (post_id, number_of_tokens, last_vectors_block)
        VALUES (%s, %s, %s)
        ON CONFLICT (post_id) DO UPDATE
          SET number_of_tokens   = EXCLUDED.number_of_tokens,
              last_vectors_block = EXCLUDED.last_vectors_block
        """,
        (post_id, op.get("number_of_tokens", 0), op.get("last_vectors_block", 0)))
    cur.execute("""
        SELECT hivesense_app.use_reduced_embeddings()
               AND hivesense_app.reduction_mode() <> 'slice'
    """)
    use_reduced_embeddings = cur.fetchone()[0]
    if op["op"] == "delete":
        cur.execute("DELETE FROM hivesense_app.posts_vectors WHERE post_id = ANY(%s)", (targets,))
        if use_reduced_embeddings:
            cur.execute("DELETE FROM hivesense_app.posts_vectors_reduced WHERE post_id = ANY(%s)", (targets,))
        cur.execute(
            """
            INSERT INTO hivesense_app.deleted_embeddings(post_id, sync_seq)
            VALUES (%s, %s)
            ON CONFLICT (sync_seq, post_id) DO NOTHING
            """,
            (post_id, op["sync_seq"]))
    else:
        cur.execute("DELETE FROM hivesense_app.posts_vectors WHERE post_id = %s", (post_id,))
        if use_reduced_embeddings:
            cur.execute("DELETE FROM hivesense_app.posts_vectors_reduced WHERE post_id = %s", (post_id,))
        cur.executemany(
            """
            INSERT INTO hivesense_app.posts_vectors
              (sync_seq, post_id, chunk_number, embedding)
            VALUES (%s, %s, %s, %s)
            """,
            [(op["sync_seq"], post_id, idx, [float(x) for x in emb]) for idx, emb in enumerate(op["embeddings"])])
        if use_reduced_embeddings:
            cur.execute("""
                INSERT INTO hivesense_app.posts_vectors_reduced
                    (post_id, chunk_number, reduced_embedding)
                SELECT
                    post_id,
                    chunk_number,
                    CASE
                        WHEN hivesense_app.store_halfvec_embeddings()
                             THEN hivesense_app.reduce_embedding(embedding::public.vector)::public.halfvec
                        ELSE hivesense_app.reduce_embedding(embedding::public.vector)
                    END
                FROM hivesense_app.posts_vectors
                WHERE post_id = %s
                ORDER BY chunk_number
            """, (post_id,))


def apply_row_by_row(conn: Any, ops: list[dict[str, Any]]) -> None:
    with conn.cursor() as cur:
        for op in ops:
            cur.execute(_REF_LOOKUP_SQL, (op["author"], op["permlink"]))
            row = cur.fetchone()
            if row is not None:
                _ref_apply_op(cur, op, row[0])
    conn.commit()


# ---- the syncer's batched apply ---------------------------------------------

class KilledMidBatch(Exception):
    pass


class _KillingCursor:
    """A cursor that fails on the batch's setval, after its writes."""

    def __init__(self, cur: Any) -> None:
        self._cur = cur

    def __getattr__(self, name: str) -> Any:
        return getattr(self._cur, name)

    def execute(self, sql: str, params: Any = None) -> Any:
        if "setval('hivesense_app.sync_seq'" in sql:
            raise KilledMidBatch(sql)
        return self._cur.execute(sql, params)


def apply_batched(url: str, ops: list[dict[str, Any]], page_size: int, kill_pages: frozenset[int] = frozenset()) -> int:
    """Apply ops as the syncer's main loop does, page by page from get_last_seq();
    the pages numbered in kill_pages die before their commit (the connection is
    dropped, as when the process is killed) and are retried by a new connection.
    Returns the number of kills."""
    conn = psycopg.connect(url)
    page_no = kills = 0
    try:
        while True:
            with conn.cursor() as cur:
                after_seq = s.get_last_seq(cur)
            conn.rollback()
            page = [op for op in ops if op["sync_seq"] > after_seq][:page_size]
            if not page:
                return kills
            if page[0]["sync_seq"] != after_seq + 1 and after_seq >= ops[0]["sync_seq"]:
                raise AssertionError(f"resume after seq {after_seq} skips to {page[0]['sync_seq']}")
            page_no += 1
            resolved, absent, _ = s.resolve_batch_posts(conn, page, None)
            batch_max_seq = max(op["sync_seq"] for op in page)
            with conn.cursor() as cur:
                if page_no in kill_pages:
                    try:
                        s.apply_batch(_KillingCursor(cur), resolved, batch_max_seq, absent)
                    except KilledMidBatch:
                        kills += 1
                        conn.close()
                        conn = psycopg.connect(url)
                        continue
                    raise AssertionError("the batch was not killed")
                s.apply_batch(cur, resolved, batch_max_seq, absent)
            conn.commit()
    finally:
        conn.close()


# ---- checks -------------------------------------------------------------------

def snapshot(cur: Any, ids: list[int]) -> dict[str, tuple[int, str]]:
    """(row count, md5 of the rows in key order) per table, for the test's posts."""
    tables = {
        "posts_vectors": ("post_id, chunk_number, sync_seq, embedding::text", "post_id, chunk_number"),
        "post_data": ("post_id, number_of_tokens, last_vectors_block", "post_id"),
        "deleted_embeddings": ("post_id, sync_seq", "sync_seq, post_id"),
    }
    if has_reduced(cur):
        tables["posts_vectors_reduced"] = ("post_id, chunk_number, reduced_embedding::text", "post_id, chunk_number")
    result = {}
    for table, (columns, order) in tables.items():
        cur.execute(
            f"SELECT count(*), coalesce(md5(string_agg(row({columns})::text, ';' ORDER BY {order})), '') "
            f"FROM hivesense_app.{table} WHERE post_id = ANY(%s)", (ids,))
        count, digest = cur.fetchone()
        result[table] = (count, digest)
    return result


def main() -> int:
    url = os.environ["POSTGRES_URI"]
    s.MISSING_POST_RETRIES = 0
    s.MISSING_POST_ACTION = "skip"
    conn = psycopg.connect(url)
    failures = 0
    with conn.cursor() as cur:
        cur.execute("SELECT max_visible_sync_seq, skipped_op_count FROM hivesense_app.hivesense_app_status WHERE id = 1")
        visible, skipped = cur.fetchone()
        cur.execute("SELECT last_value, is_called FROM hivesense_app.sync_seq")
        seq_value, seq_called = cur.fetchone()
        cur.execute("SELECT atttypmod FROM pg_attribute "
                    "WHERE attrelid = 'hivesense_app.posts_vectors'::regclass AND attname = 'embedding'")
        dims = cur.fetchone()[0]
        ids = seed(cur)
        first_seq = s.get_last_seq(cur) + 1000
    conn.commit()

    def reset() -> None:
        with conn.cursor() as cur:
            clear_hivesense(cur, list(POST_IDS))
            cur.execute("UPDATE hivesense_app.hivesense_app_status SET max_visible_sync_seq = %s, skipped_op_count = %s "
                        "WHERE id = 1", (visible, skipped))
            cur.execute("SELECT setval('hivesense_app.sync_seq', %s, %s)", (seq_value, seq_called))
        conn.commit()

    try:
        ops = op_stream(first_seq, dims)
        absent_inserts = sum(1 for op in ops if (op["author"], op["permlink"]) == ABSENT and op["op"] != "delete")
        print(f"{len(ops)} ops from seq {first_seq}, {dims} dims, reduced={has_reduced(conn.cursor())}, "
              f"{absent_inserts} inserts of an absent post")

        apply_row_by_row(conn, ops)
        with conn.cursor() as cur:
            expected = snapshot(cur, ids)
        print(f"row by row: {expected}")
        if any(count == 0 for count, _ in expected.values()):
            print("FAIL: the reference left a table empty; the stream does not exercise it")
            failures += 1

        for label, page_size, kill_pages in [
            ("one batch", len(ops), frozenset()),
            ("pages of 37", 37, frozenset()),
            ("pages of 37, killed before commit on pages 2, 5 and 6", 37, frozenset({2, 5, 6})),
        ]:
            reset()
            kills = apply_batched(url, ops, page_size, kill_pages)
            with conn.cursor() as cur:
                got = snapshot(cur, ids)
                cur.execute("SELECT max_visible_sync_seq, skipped_op_count FROM hivesense_app.hivesense_app_status "
                            "WHERE id = 1")
                got_visible, got_skipped = cur.fetchone()
            conn.rollback()
            problems = []
            if got != expected:
                problems.append(f"tables differ: {got}")
            if kills != len(kill_pages):
                problems.append(f"{kills} kills, expected {len(kill_pages)}")
            if got_visible != ops[-1]["sync_seq"]:
                problems.append(f"max_visible_sync_seq {got_visible}, expected {ops[-1]['sync_seq']}")
            if got_skipped != skipped + absent_inserts:
                problems.append(f"skipped_op_count {got_skipped}, expected {skipped + absent_inserts}")
            if problems:
                failures += 1
                print(f"FAIL: {label}: " + "; ".join(problems))
            else:
                print(f"ok: {label}: identical to row by row")
    finally:
        reset()
        with conn.cursor() as cur:
            cur.execute("SET LOCAL session_replication_role = replica")
            unseed(cur)
        conn.commit()
        conn.close()
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
