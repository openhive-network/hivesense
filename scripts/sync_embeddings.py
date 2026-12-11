import sys
import os
import time
import logging
import requests
import json
import asyncio
import contextlib
import threading
from concurrent.futures import Future, ThreadPoolExecutor
from requests.exceptions import ChunkedEncodingError, ContentDecodingError, RequestException
import psycopg
from psycopg.rows import dict_row
from datetime import datetime, timezone
from collections.abc import Mapping
from typing import Any, NamedTuple

API_URL = os.environ.get("HIVESENSE_API")   # e.g. https://upstream/
DB_DSN  = os.environ.get("POSTGRES_URI")         # postgres://…  (same schema names)


# Endpoints
STATUS_URL = f"{API_URL}/sync-settings"
CHAINS_URL = f"{API_URL}/sync-chains"
# base of the chain we ended up following; /sync-chains may point us at another
# host (base_url) for chains served on behalf of another stack
EMBEDS_URL = f"{API_URL}/embedding-updates"

BATCH = 1000
# How often an early HNSW build is checked against hivemind's stage
EARLY_BUILD_WATCH_SECONDS = 10
# How long after a build is first seen building its launched parallel workers
# are counted
WORKER_CHECK_SECONDS = 60

# Set on the build's connection before its CALL: the backend then ends an early
# build within this long of losing this process, which the watchdog dies with.
# ensure_indexes_are_created() builds early only with it set.
BUILD_CLIENT_CHECK = "SET client_connection_check_interval = '10s'"
# Whether the end-of-sync HNSW build may start for the block a sync has
# reached, and which of its conditions holds, for the log
CAUGHT_UP_BUILD_DUE = """
    SELECT hivesense_app.caught_up_index_build_due(%s), hivesense_app.caught_up_index_build_condition()
"""
# How long after a failed HNSW build no new one starts
INDEX_BUILD_RETRY_SECONDS = 300
# Smallest page the syncer shrinks to while replies arrive truncated
MIN_PAGE_SIZE = 10
RETRY_SLEEP = 3
MAX_BACKOFF = 60
# How many times (1s apart) to re-check hivemind for a post that isn't there yet
# before treating it as permanently absent. We only reach the retry after
# already waiting for hivemind's head to pass the post's block, so a post still
# missing here will never appear (see #57); the retries only absorb a small
# settling window. 0 disables retrying.
MISSING_POST_RETRIES = int(os.environ.get("MISSING_POST_RETRIES", "30"))
# What to do once a post is deemed permanently absent:
#   skip - drop the op and keep syncing; the post will never have embeddings
#   exit - stop the syncer so the operator can repair hivemind (e.g. restore a
#          known-good snapshot); under docker the container will restart-loop
#          until the underlying hivemind problem is fixed
MISSING_POST_ACTION = os.environ.get("MISSING_POST_ACTION", "skip").strip().lower()

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO").upper(),
    format="%(asctime)s  %(levelname)s  %(message)s"
)

if MISSING_POST_ACTION not in ("skip", "exit"):
    logging.critical(
        "Invalid MISSING_POST_ACTION=%r; must be 'skip' or 'exit'", MISSING_POST_ACTION
    )
    sys.exit(1)

def notice_processor(diag) -> None:
    """Process PostgreSQL NOTICE messages and log them."""
    msg = diag.message_primary
    if msg:
        logging.info("PG NOTICE: %s", msg)
        if diag.message_detail:
            logging.info("  DETAIL: %s", diag.message_detail)
        if diag.message_hint:
            logging.info("  HINT: %s", diag.message_hint)

def setup_notice_handler(conn: psycopg.Connection[Any]) -> psycopg.Connection[Any]:
    """Attach notice processor to connection."""
    conn.add_notice_handler(notice_processor)
    return conn

# Apps this syncer reads from. Advisory locks are session-scoped, so this
# must be re-acquired on every reconnect (see ensure_connection_alive).
APP_LOCK_DEPS = ['hivemind', 'hivesense']

def acquire_app_locks(conn) -> None:
    """Take shared advisory locks for the apps this syncer reads from.
    Blocks (with NOTICE logs) until any active installer releases."""
    with conn.cursor() as cur:
        cur.execute("SELECT hive.acquire_app_block_processor_locks(%s)",
                    (APP_LOCK_DEPS,))

def ensure_connection_alive(conn: psycopg.Connection[Any]) -> psycopg.Connection[Any]:
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT 1")
        conn.rollback()  # release implicit txn opened by SELECT 1
        return conn
    except (psycopg.OperationalError, psycopg.DatabaseError) as e:
        logging.warning("PostgreSQL connection was lost (%s). Reconnecting.", type(e).__name__)
        try:
            conn.close()
        except Exception:
            pass
        new_conn = psycopg.connect(DB_DSN)
        new_conn = setup_notice_handler(new_conn)
        acquire_app_locks(new_conn)
        return new_conn

def fetch_server_status():
    backoff = RETRY_SLEEP
    while True:
        try:
            resp = requests.get(STATUS_URL, timeout=30)
            if not resp.ok:
                logging.warning("Server status API returned %s; retrying in %s s", resp.status_code, backoff)
                time.sleep(backoff)
                backoff = min(backoff * 2, MAX_BACKOFF)
                continue
            resp.raise_for_status()
            data = resp.json()
            break
        except (RequestException, json.JSONDecodeError) as e:
            logging.warning("Error fetching server status: %s; retrying in %s s", e, backoff)
            time.sleep(backoff)
            backoff = min(backoff * 2, MAX_BACKOFF)

    # Unwrap list response from PostgREST composite function
    if isinstance(data, list):
        if not data:
            logging.error("Server status endpoint returned an empty list")
            sys.exit(1)
        data = data[0]
    return data


# Config keys that must agree between our install and the chain we sync from:
# embeddings are only interchangeable when produced with the same model, the
# same prefixes and the same chunking parameters.
CONFIG_KEYS = [
    'llm', 'embedding_dimensionality', 'document_prefix', 'query_prefix',
    'tokens_per_chunk', 'overlap_amount', 'min_token_threshold', 'max_embeddings_per_post'
]


def config_mismatches(local, remote):
    """Keys in CONFIG_KEYS whose values differ between our status row and a
    remote chain/settings dict (float tolerance for overlap_amount)."""
    errors = []
    for k in CONFIG_KEYS:
        if k == 'overlap_amount':
            if abs(float(local[k]) - float(remote[k])) > 1e-6:
                errors.append(k)
        elif local[k] != remote[k]:
            errors.append(k)
    return errors


def fetch_sync_chains():
    """GET /sync-chains. Returns the list of chains (most preferred first), or
    None when the upstream predates the endpoint (404), in which case the
    caller falls back to /sync-settings. Other failures retry like
    fetch_server_status()."""
    backoff = RETRY_SLEEP
    while True:
        try:
            resp = requests.get(CHAINS_URL, timeout=30)
            if resp.status_code == 404:
                return None
            if not resp.ok:
                logging.warning("Sync-chains API returned %s; retrying in %s s", resp.status_code, backoff)
                time.sleep(backoff)
                backoff = min(backoff * 2, MAX_BACKOFF)
                continue
            data = resp.json()
            if not isinstance(data, list):
                logging.error("Sync-chains endpoint returned a non-list response: %r", data)
                sys.exit(1)
            return data
        except (RequestException, json.JSONDecodeError) as e:
            logging.warning("Error fetching sync chains: %s; retrying in %s s", e, backoff)
            time.sleep(backoff)
            backoff = min(backoff * 2, MAX_BACKOFF)


def select_chain(chains, local, local_uuid):
    """Pick the chain to sync from.

    chains: list of dicts from /sync-chains, most preferred first
    local: our hivesense_app_status row (CONFIG_KEYS present)
    local_uuid: our stored sync_uuid, or None on a first sync

    Returns the chosen chain dict. Raises SystemExit with a diagnostic when
    no chain fits: a first sync needs at least one chain with a matching
    configuration (first match wins); a node that already follows a chain must
    find that chain listed AND matching -- anything else means the upstream
    changed under us and our data would silently diverge, so stop."""
    if not chains:
        logging.critical("Upstream lists no sync chains")
        sys.exit(1)

    def describe(c) -> str:
        return "%s (llm=%s dims=%s chunk=%s%s)" % (
            c.get('sync_uuid'), c.get('llm'), c.get('embedding_dimensionality'),
            c.get('tokens_per_chunk'),
            ", base_url=%s" % c['base_url'] if c.get('base_url') else "")

    if local_uuid is None:
        for c in chains:
            if not config_mismatches(local, c):
                logging.info("First sync: adopting chain %s", describe(c))
                return c
        logging.critical(
            "No upstream chain matches our configuration (llm=%s dims=%s chunk=%s). "
            "Chains offered: %s", local['llm'], local['embedding_dimensionality'],
            local['tokens_per_chunk'], "; ".join(describe(c) for c in chains))
        sys.exit(1)

    for c in chains:
        if str(c.get('sync_uuid')) == str(local_uuid):
            errors = config_mismatches(local, c)
            if errors:
                logging.critical(
                    "Our chain %s is listed upstream but its configuration differs "
                    "from ours for keys %s -- refusing to mix incompatible embeddings",
                    local_uuid, errors)
                sys.exit(1)
            logging.info("Continuing chain %s", describe(c))
            return c
    logging.critical(
        "Upstream no longer serves our sync chain %s. Chains offered: %s. "
        "Either point HIVESENSE_API at a server that still serves it, or wipe the "
        "local hivesense data to start over on one of the chains above.",
        local_uuid, "; ".join(describe(c) for c in chains))
    sys.exit(1)


def validate_local_state(conn, server, chains=None):
    """Reconcile our status row with the upstream. `server` is the
    /sync-settings dict (always fetched: it is what pre-/sync-chains upstreams
    offer, and a useful cross-check), `chains` the /sync-chains list or None.

    Returns (sync_uuid, chain) where chain is the dict describing the chain we
    follow (synthesised from `server` for old upstreams)."""
    with conn.cursor(row_factory=dict_row) as cur:
        cur.execute(
            "SELECT llm, embedding_dimensionality, document_prefix, query_prefix, "
            "tokens_per_chunk, overlap_amount, min_token_threshold, max_embeddings_per_post, "
            "syncing_embeddings, sync_uuid "
            "FROM hivesense_app.hivesense_app_status WHERE id = 1"
        )
        local = cur.fetchone()
        local_uuid = local['sync_uuid']

        if chains is not None:
            chain = select_chain(chains, local, local_uuid)
        else:
            # Pre-/sync-chains upstream: /sync-settings describes its only chain
            errors = config_mismatches(local, server)
            if errors:
                logging.error("Configuration mismatch for keys: %s", errors)
                sys.exit(1)
            server_uuid = server['sync_uuid']
            if local_uuid is not None and str(local_uuid) != str(server_uuid):
                logging.error("sync_uuid mismatch (local=%s server=%s)", local_uuid, server_uuid)
                sys.exit(1)
            chain = dict(server)
            chain.setdefault('base_url', None)

        if not chain.get('sync_uuid'):
            logging.critical(
                "Upstream advertises no sync_uuid (its block processor has not "
                "initialised one); refusing to sync until it does")
            sys.exit(1)
        chosen_uuid = str(chain['sync_uuid'])
        if local_uuid is None:
            cur.execute(
                "UPDATE hivesense_app.hivesense_app_status SET sync_uuid = %s WHERE id = 1",
                (chosen_uuid,)
            )
            conn.commit()
            logging.info("Set initial sync_uuid to %s", chosen_uuid)
        else:
            logging.info("sync_uuid matches upstream chain: %s", local_uuid)
        return chosen_uuid, chain


def get_last_seq(cur) -> int:
    # max_visible_sync_seq is a floor here: it is advanced to the batch max (in
    # the same transaction that applies the batch), so it also covers ops that
    # were skipped because their posts are permanently absent from hivemind
    # (#57). Those ops leave no rows in posts_vectors/deleted_embeddings, so
    # without the floor a skipped op at the tail of the stream would be
    # re-fetched (and re-retried) on every iteration and every restart.
    cur.execute("""
        SELECT GREATEST(
          COALESCE(MAX(sync_seq), 0),
          COALESCE((SELECT max_visible_sync_seq
                      FROM hivesense_app.hivesense_app_status WHERE id = 1), 0)
        ) FROM (
          SELECT MAX(sync_seq) AS sync_seq FROM hivesense_app.posts_vectors
          UNION ALL
          SELECT MAX(sync_seq)           FROM hivesense_app.deleted_embeddings
        ) AS t;
    """)
    return cur.fetchone()[0] or 0


_warned_no_skip_count = False

def check_upstream_skip_count(count) -> None:
    """React to the upstream's advertised skip count (from /sync-settings or the
    X-Skipped-Op-Count header). `count` is None when the upstream predates skip
    reporting. In exit mode a nonzero count is fatal: the upstream chain admits
    to having dropped ops, so its stream can never be complete."""
    global _warned_no_skip_count
    if count is None:
        if not _warned_no_skip_count:
            logging.warning(
                "Upstream does not advertise a skipped-op count (older hivesense "
                "version); cannot verify that its embedding stream is complete"
            )
            _warned_no_skip_count = True
        return
    if count > 0 and MISSING_POST_ACTION == "exit":
        logging.critical(
            "Upstream reports %s skipped op(s): somewhere up the sync chain a "
            "node ran with MISSING_POST_ACTION=skip against a hivemind database "
            "that was missing posts, so the stream it serves is known to be "
            "incomplete. MISSING_POST_ACTION=exit: refusing to sync from it. "
            "Point HIVESENSE_API at a complete upstream, or set "
            "MISSING_POST_ACTION=skip to accept the incomplete stream.",
            count
        )
        sys.exit(1)


def store_upstream_skip_count(conn, count) -> None:
    """Persist the upstream's advertised skip count so we re-advertise it to our
    own downstreams (added to our local skip count by the endpoints). Only
    reached in skip mode -- exit mode dies before this on any nonzero count.

    Monotonic on purpose: once we have synced past a gap, the missing ops are
    below our after_seq and will never be back-filled, so our stream stays
    incomplete even if the upstream is later repaired and its count drops. (An
    exit-mode downstream halts before crossing a gap, so after an upstream
    repair it genuinely can resume complete -- but it never stores a nonzero
    count in the first place.)"""
    with conn.cursor() as cur:
        cur.execute(
            "UPDATE hivesense_app.hivesense_app_status "
            "SET upstream_skipped_op_count = GREATEST(upstream_skipped_op_count, %s) "
            "WHERE id = 1 AND upstream_skipped_op_count < %s",
            (count, count)
        )
    conn.commit()


# hivemind deletes a post by setting its row's counter_deleted > 0 and keeps
# the row; posting the same author/permlink again INSERTs a new row with
# counter_deleted = 0 (ids are never reused), so several local rows can match
# an op. One lookup returns every row of every author/permlink in a batch (the
# live row first); _op_rows decides which one an op is about.
POST_ROWS_SQL = """
SELECT k.author, k.permlink, hp.id, hp.counter_deleted, hp.block_num_created
  FROM unnest(%s::text[], %s::text[]) AS k(author, permlink)
  JOIN hivemind_app.hive_accounts    ha  ON ha.name     = k.author
  JOIN hivemind_app.hive_permlink_data pd ON pd.permlink = k.permlink
  JOIN hivemind_app.hive_posts       hp  ON hp.author_id = ha.id AND hp.permlink_id = pd.id
 ORDER BY hp.counter_deleted, hp.id;
"""

PostKey = tuple[str, str]
# (id, counter_deleted, block_num_created), ordered by counter_deleted
PostRow = tuple[int, int, int]


class ResolvedOp(NamedTuple):
    """An op with the local row it is about (post_id) and the local post ids
    whose vectors it removes when it is a delete (targets)."""
    op: dict[str, Any]
    post_id: int
    targets: list[int]


def _lookup_posts(cur: Any, keys: list[PostKey]) -> dict[PostKey, list[PostRow]]:
    """Every hive_posts row of each (author, permlink) in keys; a key with no
    row is absent from the result."""
    found: dict[PostKey, list[PostRow]] = {}
    if not keys:
        return found
    cur.execute(POST_ROWS_SQL, ([k[0] for k in keys], [k[1] for k in keys]))
    for author, permlink, post_id, counter_deleted, block_num_created in cur.fetchall():
        found.setdefault((author, permlink), []).append((post_id, counter_deleted, block_num_created))
    return found


def _op_rows(op: Mapping[str, Any], rows: list[PostRow]) -> tuple[int, list[int]]:
    """Return (row, delete_targets) for an op whose author/permlink has the
    local rows `rows` (at least one): the local row the op is about, and the
    local post ids whose vectors a delete op removes.

    The op does not say which row of its author/permlink it is about. It is
    about the live row (counter_deleted = 0) unless it cannot be: the op's
    last_vectors_block (the upstream post_data row's; for a deleted post at or
    before its deleting block) is below the live row's block_num_created, and
    then it is about a deleted row. A deleted row's vectors are dead anyway, so
    a delete removes those of every row with counter_deleted > 0, plus the live
    row's when the op is about it. That keeps a primary's purge tombstone for a
    long-dead post, which arrives after the re-post's own insert, from wiping
    the re-post (and a replica replaying the old row's insert from storing it
    on the re-post's row), while an under-threshold edit of the re-post
    (last_vectors_block at or after its creation) and a deletion the local
    hivemind has not processed yet (only the live row exists) still remove the
    live row's vectors. A deletion's tombstone always precedes the re-post's
    insert in sync_seq order (hivemind processes the deletion first and
    store_post_embeddings writes zero-chunk tombstones before inserts), so an
    insert is never undone by the delete of the row it replaced.

    Known gap: a post deleted and re-created in one block, whose dead row was
    embedded in that same block, has a last_vectors_block equal to the
    re-post's block_num_created, so a delete of the dead row that arrives
    after the re-post's insert (a purge tombstone) also removes the re-post's
    vectors here until the re-post's next edit.
    """
    dead = [row[0] for row in rows if row[1] > 0]
    live = next((row for row in rows if row[1] == 0), None)
    block = op.get("last_vectors_block")
    if live is not None and (not dead or block is None or block >= live[2]):
        return live[0], sorted({live[0], *dead})
    return (dead[-1] if dead else rows[0][0]), dead


def _key(op: Mapping[str, Any]) -> PostKey:
    return op["author"], op["permlink"]


def resolve_batch_posts(
    conn: Any, ops: list[dict[str, Any]], max_block: int | None
) -> tuple[list[ResolvedOp], int, int]:
    """Resolve the local rows of a batch's ops in the local hivemind.

    max_block is the highest last_vectors_block among the batch's non-delete ops
    (hivemind's head has already been waited past it). Returns
    (resolved, absent, ignored_deletes): resolved lists a ResolvedOp per applied
    op, in the batch's order; absent counts insert ops dropped under
    MISSING_POST_ACTION=skip; ignored_deletes counts delete ops whose post does
    not resolve. Posts an insert needs and the first lookup misses are
    re-queried, 1 s apart, up to MISSING_POST_RETRIES times. Exits the process
    under MISSING_POST_ACTION=exit when an insert's post stays missing.
    """
    with conn.cursor() as cur:
        found = _lookup_posts(cur, list(dict.fromkeys(_key(op) for op in ops)))
        initially_found = set(found)
        # Delete ops are not covered by the hivemind head wait, so a post
        # missing for a delete is usually just hivemind lag: not retried.
        missing = list(dict.fromkeys(
            _key(op) for op in ops if op.get("op") != "delete" and _key(op) not in found))
        attempts = 0
        while missing and attempts < MISSING_POST_RETRIES:
            attempts += 1
            logging.warning(
                "%s post(s) not found after block %s; retry %s/%s: %s",
                len(missing), max_block, attempts, MISSING_POST_RETRIES,
                ", ".join("%s/%s" % k for k in missing[:10]) + (" ..." if len(missing) > 10 else "")
            )
            # rollback to close the transaction and release the lock on hive_posts
            conn.rollback()
            time.sleep(1)
            found.update(_lookup_posts(cur, missing))
            missing = [k for k in missing if k not in found]

    resolved: list[ResolvedOp] = []
    absent = 0
    ignored_deletes = 0
    waited_for: set[PostKey] = set()
    for op in ops:
        key = _key(op)
        rows = found.get(key)
        if op.get("op") == "delete":
            # A post the first lookup missed counts for a delete only once an
            # earlier insert of the batch waited for it, as when each op was
            # looked up in turn.
            if rows is None or (key not in initially_found and key not in waited_for):
                # Local vectors only exist for posts that resolved on insert, so
                # there is nothing to delete.
                ignored_deletes += 1
                logging.warning(
                    "Ignoring delete for %s/%s: post not in the local hivemind, "
                    "so there are no local vectors to delete",
                    op["author"], op["permlink"]
                )
                continue
        elif rows is None:
            # We already waited for hivemind's head to reach max_block, so a
            # still-missing post is PERMANENTLY absent from hivemind -- e.g. a block
            # hivemind silently skipped after a mid-block crash (context pointer
            # advanced, work uncommitted; see hive/hivemind#336). The old unbounded
            # `while post_id is None` could then never terminate and stalled the
            # syncer for 17h on a single missing post.
            logging.error(
                "Post %s/%s has embeddings upstream but does not exist in the local "
                "hivemind database, even though hivemind has synced past its block "
                "(hivemind head > %s, re-checked %s times). This usually means the "
                "local hivemind database is inconsistent (e.g. hivemind skipped a "
                "block after a mid-block crash, see hive/hivemind#336); the reliable "
                "repair is to restore hivemind from a known-good snapshot and resync.",
                op["author"], op["permlink"], max_block, MISSING_POST_RETRIES
            )
            if MISSING_POST_ACTION == "exit":
                logging.critical(
                    "MISSING_POST_ACTION=exit: stopping the syncer without applying "
                    "this batch so the hivemind problem cannot go unnoticed. Repair "
                    "hivemind, or set MISSING_POST_ACTION=skip to sync past posts "
                    "hivemind is missing (they will never have embeddings)."
                )
                sys.exit(1)
            absent += 1
            logging.error(
                "MISSING_POST_ACTION=skip: dropping the op for %s/%s and continuing; "
                "this post will never have embeddings on this node. Set "
                "MISSING_POST_ACTION=exit to stop the syncer instead.",
                op["author"], op["permlink"]
            )
            continue
        else:
            waited_for.add(key)
        post_id, targets = _op_rows(op, rows)
        resolved.append(ResolvedOp(op, post_id, targets))
    if absent:
        logging.error(
            "Skipped %s op(s) whose posts are permanently absent from hivemind", absent
        )
    return resolved, absent, ignored_deletes

def next_context_block(resolved: list[ResolvedOp], current_block: int | None) -> int | None:
    """Return the hivesense_app context block after applying a batch.

    resolved is the batch's list of ResolvedOp; current_block is the block
    the context was last set to by this process, or None. The result is the
    highest last_vectors_block among the non-delete ops, but never lower than
    current_block; it is current_block when the batch has no non-delete ops.
    """
    # A delete's last_vectors_block is its post's latest-edit block (see the
    # hivemind wait in main()), possibly near head, so it says nothing about
    # how far the stream has progressed.
    blocks = [r.op["last_vectors_block"] for r in resolved if r.op.get("op") != "delete"]
    if current_block is not None:
        blocks.append(current_block)
    return max(blocks, default=None)


def empty_page_context_block(upstream_block: int, hivemind_head: int, current_block: int | None) -> int | None:
    """Return the block to set the hivesense_app context to after an empty page,
    or None when the context should be left unchanged.

    upstream_block is the upstream's X-Current-Block-Num, hivemind_head the
    local hivemind committed head (see hivemind_head_block()), current_block
    the block the context was last set to by this process, or None. The
    candidate is the lesser of upstream_block and hivemind_head; the result is
    None when that equals current_block or would move the context backwards.
    """
    # The upstream's HAF usually runs a few blocks ahead of ours; naming a block
    # our node has not processed makes /sync-status report a null timestamp.
    block = min(upstream_block, hivemind_head)
    if current_block is not None and block <= current_block:
        return None
    return block


def upstream_current_block(headers: Mapping[str, str]) -> int:
    """Return the upstream head block from an embedding-updates response's
    headers; exits when the X-Current-Block-Num header is missing."""
    header_block = headers.get("X-Current-Block-Num")
    if header_block is None:
        logging.error("Missing X-Current-Block-Num header")
        sys.exit(1)
    return int(header_block)


def hivemind_head_block(cur: Any) -> int:
    """Return the block up to which hivemind's data is committed."""
    # during its massive sync hivemind's context position runs ahead of the
    # flushed data by one batch; completed_block_num() (hivemind, haf#341)
    # accounts for that
    cur.execute("""
        SELECT CASE WHEN to_regprocedure('hivemind_app.completed_block_num()') IS NOT NULL
                    THEN hivemind_app.completed_block_num()
                    ELSE hive.app_get_current_block_num('hivemind_app') END
    """)
    head: int = cur.fetchone()[0]
    return head


class _BatchPlan(NamedTuple):
    # post_id -> (number_of_tokens, last_vectors_block) of its last op
    post_data: dict[int, tuple[int, int]]
    # (post_id, sync_seq) of every delete op
    tombstones: list[tuple[int, int]]
    # post ids whose vectors the batch replaces or removes
    cleared: list[int]
    # post_id -> the op whose embeddings the post ends the batch with
    vectors: dict[int, dict[str, Any]]


def _plan_batch(resolved: list[ResolvedOp]) -> _BatchPlan:
    """The end state of applying resolved one op at a time in sync_seq order,
    reduced to one row per post (a set statement may not touch a row twice)."""
    post_data: dict[int, tuple[int, int]] = {}
    tombstones: list[tuple[int, int]] = []
    final: dict[int, dict[str, Any] | None] = {}
    for r in sorted(resolved, key=lambda r: r.op["sync_seq"]):
        op = r.op
        post_data[r.post_id] = (op.get("number_of_tokens", 0), op.get("last_vectors_block", 0))
        if op["op"] == "delete":
            for target in r.targets:
                final[target] = None
            tombstones.append((r.post_id, op["sync_seq"]))
        else:
            final[r.post_id] = op
    vectors = {post_id: op for post_id, op in final.items() if op is not None}
    return _BatchPlan(post_data, tombstones, sorted(final), vectors)


def _vectors_copy_text(vectors: Mapping[int, Mapping[str, Any]]) -> str:
    """posts_vectors rows (sync_seq, post_id, chunk_number, embedding) in COPY
    text format. JSON's float list is pgvector's text form, so json.dumps
    serialises an embedding without a Python loop over its elements."""
    dumps = json.JSONEncoder(separators=(",", ":")).encode
    return "".join(
        f"{op['sync_seq']}\t{post_id}\t{chunk}\t{dumps(embedding)}\n"
        for post_id, op in vectors.items()
        for chunk, embedding in enumerate(op["embeddings"])
    )


def apply_batch(cur: Any, resolved: list[ResolvedOp], batch_max_seq: int, absent: int) -> None:
    """Apply a batch's resolved ops with one statement per table, leaving the
    state applying them one at a time in sync_seq order would: post_data holds
    each post's last op, every delete op writes its deleted_embeddings row, and
    a post's vectors are those of its last insert unless a later delete targets
    it. Then publish the batch: advance sync_seq and max_visible_sync_seq to
    batch_max_seq, the highest sync_seq of the fetched batch, and add absent
    (its ops dropped under MISSING_POST_ACTION=skip) to skipped_op_count.
    Runs in the caller's transaction, which must commit it whole."""
    _apply_ops(cur, resolved)
    # advance local sequence & visibility to the batch max (covers skipped ops)
    cur.execute(
        "SELECT setval('hivesense_app.sync_seq', %s, true)",
        (batch_max_seq,)
    )
    cur.execute(
        "UPDATE hivesense_app.hivesense_app_status SET max_visible_sync_seq = %s WHERE id = 1",
        (batch_max_seq,)
    )
    if absent:
        # Bump our advertised skip count in the same transaction that
        # publishes the batch: any page a downstream fetches past this
        # gap already carries the raised count (X-Skipped-Op-Count /
        # /sync-settings), so an exit-mode downstream halts before
        # applying anything from beyond the gap.
        cur.execute(
            "UPDATE hivesense_app.hivesense_app_status "
            "SET skipped_op_count = skipped_op_count + %s WHERE id = 1",
            (absent,)
        )


def _apply_ops(cur: Any, resolved: list[ResolvedOp]) -> None:
    plan = _plan_batch(resolved)
    cur.execute("""
        SELECT hivesense_app.use_reduced_embeddings()
               AND hivesense_app.reduction_mode() <> 'slice'
    """)
    use_reduced_embeddings = cur.fetchone()[0]
    if plan.post_data:
        # ① metadata rows first: posts_vectors and deleted_embeddings reference them
        cur.execute(
            """
            INSERT INTO hivesense_app.post_data
              (post_id, number_of_tokens, last_vectors_block)
            SELECT * FROM unnest(%s::int[], %s::int[], %s::int[])
            ON CONFLICT (post_id) DO UPDATE
              SET number_of_tokens   = EXCLUDED.number_of_tokens,
                  last_vectors_block = EXCLUDED.last_vectors_block
            """,
            (list(plan.post_data),
             [v[0] for v in plan.post_data.values()],
             [v[1] for v in plan.post_data.values()])
        )
    if plan.cleared:
        if use_reduced_embeddings:
            cur.execute(
                "DELETE FROM hivesense_app.posts_vectors_reduced WHERE post_id = ANY(%s::int[])",
                (plan.cleared,)
            )
        cur.execute(
            "DELETE FROM hivesense_app.posts_vectors WHERE post_id = ANY(%s::int[])",
            (plan.cleared,)
        )
    if plan.tombstones:
        cur.execute(
            """
            INSERT INTO hivesense_app.deleted_embeddings(post_id, sync_seq)
            SELECT * FROM unnest(%s::int[], %s::int[])
            ON CONFLICT (sync_seq, post_id) DO NOTHING
            """,
            ([t[0] for t in plan.tombstones], [t[1] for t in plan.tombstones])
        )
    if not plan.vectors:
        return
    with cur.copy(
        "COPY hivesense_app.posts_vectors (sync_seq, post_id, chunk_number, embedding) FROM STDIN"
    ) as copy:
        copy.write(_vectors_copy_text(plan.vectors))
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
            WHERE post_id = ANY(%s::int[])
            ORDER BY post_id, chunk_number
        """, (list(plan.vectors),))


class WorkerCheck:
    """Which build's launched parallel workers to count: each build (a session's
    pid and transaction start) once, WORKER_CHECK_SECONDS after it is first seen
    building."""

    def __init__(self) -> None:
        self._build: tuple[Any, ...] | None = None
        self._seen_at = 0.0
        self._checked = False

    def due(self, build: tuple[Any, ...] | None) -> int | None:
        """The pid to check now, given the build seen building now, or None."""
        if build != self._build:
            self._build, self._seen_at, self._checked = build, time.monotonic(), False
        if build is None or self._checked or time.monotonic() - self._seen_at < WORKER_CHECK_SECONDS:
            return None
        self._checked = True
        pid: int = build[0]
        return pid


async def watch_build_while_running(dsn: str) -> None:
    """Poll, on a connection of its own until cancelled,
    hivesense_app.stop_early_index_build() and, once per build,
    hivesense_app.verify_index_build_workers(), logging what they report."""
    check = WorkerCheck()
    async with await psycopg.AsyncConnection.connect(dsn, autocommit=True) as aconn:
        while True:
            await asyncio.sleep(EARLY_BUILD_WATCH_SECONDS)
            cur = await aconn.execute("SELECT hivesense_app.stop_early_index_build()")
            row = await cur.fetchone()
            if row is not None and row[0]:
                logging.warning("%s", row[0])
            cur = await aconn.execute("SELECT pid, started FROM hivesense_app.building_index_build()")
            pid = check.due(await cur.fetchone())
            if pid is None:
                continue
            cur = await aconn.execute(
                "SELECT cancelled, message FROM hivesense_app.verify_index_build_workers(%s)", (pid,))
            row = await cur.fetchone()
            if row is not None and row[1]:
                logging.log(logging.WARNING if row[0] else logging.INFO, "%s", row[1])


async def create_indexes_with_live_notices(dsn: str, caught_up_block: int | None = None) -> None:
    """Run index creation in async mode with live notice output, while
    watch_build_while_running() watches the build. With caught_up_block, the
    block the syncer's sync has reached, it builds the end-of-sync index instead
    of an early one."""
    watcher = asyncio.create_task(watch_build_while_running(dsn))
    try:
        # autocommit: the procedure commits between its steps, which it cannot do
        # inside an explicit transaction block
        async with await psycopg.AsyncConnection.connect(dsn, autocommit=True) as aconn:
            # Register notice handler for async connection
            aconn.add_notice_handler(notice_processor)

            async with aconn.cursor() as acur:
                await acur.execute(BUILD_CLIENT_CHECK)
                if caught_up_block is None:
                    await acur.execute("CALL hivesense_app.ensure_indexes_are_created()")
                else:
                    await acur.execute("CALL hivesense_app.ensure_indexes_are_created(%s)", (caught_up_block,))
    finally:
        watcher.cancel()
        with contextlib.suppress(asyncio.CancelledError):
            await watcher


def start_background_index_build(caught_up_block: int | None = None) -> Future[None]:
    """Run create_indexes_with_live_notices(caught_up_block) in a background
    thread: a cancelled early build waits there for hivemind to be live, while
    the syncer applies on."""
    executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="hnsw-build")
    try:
        return executor.submit(lambda: asyncio.run(create_indexes_with_live_notices(DB_DSN or "", caught_up_block)))
    finally:
        executor.shutdown(wait=False)


class IndexBuild:
    """The syncer's HNSW index build: at most one background build (an early or
    an end-of-sync one) in flight, and after it ends, each batch or wait for
    hivemind decides afresh from the database whether to build."""

    def __init__(self) -> None:
        self._background: Future[None] | None = None
        self._failed_at: float | None = None

    def _collect_background_build(self) -> None:
        if self._background is None or not self._background.done():
            return
        try:
            self._background.result()
        except psycopg.Error as e:
            logging.error("The background HNSW build failed (retrying in %ss if the index is still missing): %s",
                          INDEX_BUILD_RETRY_SECONDS, e)
            self._failed_at = time.monotonic()
        self._background = None

    def _backing_off(self) -> bool:
        return self._failed_at is not None and time.monotonic() - self._failed_at < INDEX_BUILD_RETRY_SECONDS

    def when_caught_up(self, conn: psycopg.Connection[Any], block: int, hivemind_head: int, trigger: str) -> None:
        """Start the end-of-sync HNSW build in the background if the index is
        missing and the syncer, whose sync has reached block, may build it
        (caught_up_index_build_due()); trigger says how the syncer came to be
        caught up with hivemind_head, for the log."""
        self._collect_background_build()
        if self._background is not None or self._backing_off():
            return
        with conn.cursor() as cur:
            cur.execute(CAUGHT_UP_BUILD_DUE, (block,))
            row = cur.fetchone()
        conn.commit()
        if row is not None and row[0]:
            logging.info("Building the HNSW index in the background: hivesense has caught up with hivemind's "
                         "committed head %s (%s), and %s", hivemind_head, trigger, row[1])
            self._background = start_background_index_build(block)

    def after_batch(self, conn: psycopg.Connection[Any], max_block: int | None) -> psycopg.Connection[Any]:
        """Start the HNSW index build if it is missing and may start after a batch
        whose highest block is max_block; returns the (possibly reconnected)
        connection."""
        self._collect_background_build()
        if self._background is not None or self._backing_off():
            return conn

        # Build the index early, in the background, while hivemind syncs
        # without indexes and we are close enough to the chain's estimated head
        with conn.cursor() as cur:
            cur.execute("SELECT hivesense_app.early_index_build_due()")
            early_row = cur.fetchone()
        conn.commit()
        if early_row is not None and early_row[0]:
            logging.info("Building the HNSW index early in the background, while hivemind syncs without indexes")
            self._background = start_background_index_build()
            return conn

        # Optionally create indexes if caught up (a background build in flight
        # builds them itself)
        if max_block is None:
            return conn
        with conn.cursor() as cur:
            cur.execute(
                "SELECT created_at FROM hafd.blocks WHERE num = %s",
                (max_block,)
            )
            row = cur.fetchone()
        if row:
            created_at = row[0].replace(tzinfo=timezone.utc)
            age = datetime.now(timezone.utc) - created_at
            if age.total_seconds() <= 60:
                logging.debug(
                    "Latest block %s is recent (%.1fs old); creating indexes",
                    max_block, age.total_seconds()
                )
                # don't leave this connection's transaction open
                # through the wait for hivemind and the build
                conn.commit()
                # Use async function for index creation with live notices
                asyncio.run(create_indexes_with_live_notices(DB_DSN or ""))

                # Ensure main connection is still alive after long async operation
                conn = ensure_connection_alive(conn)
        return conn


def ensure_context_detached(conn) -> None:
    # Park hivesense_app's events_id at hive.unreachable_event_id() so it does
    # not pin hafd.events_queue cleanup. Called every iteration so that if
    # anything ever attaches the context (operator action, install ordering,
    # etc.), the next pass re-parks it.
    #
    # The syncer never consumes HAF events (it advances current_block_num
    # itself via app_set_current_block_num), so hivesense_app must never hold
    # the events_queue trim floor. HAF trims events_queue up to min(events_id)
    # across all contexts, and treats events_id = 0 as uninitialized -> a
    # context left at 0 pins the shared queue at 0 forever, starving every
    # other HAF app on the instance. The UPDATE runs unconditionally each pass
    # (not only when attached); the events_id guard makes it a no-op write
    # after the first pass so we don't churn hafd.contexts every iteration.
    with conn.cursor() as cur:
        cur.execute("SELECT hive.app_context_is_attached('hivesense_app')")
        if cur.fetchone()[0]:
            cur.execute("SELECT hive.app_context_detach('hivesense_app')")
        cur.execute(
            "UPDATE hafd.contexts SET events_id = hive.unreachable_event_id() "
            "WHERE name = 'hivesense_app' AND events_id <> hive.unreachable_event_id()"
        )
    conn.commit()


def reduced_page_size(page_size: int) -> int:
    """Page size to request after a truncated reply: half, at least MIN_PAGE_SIZE."""
    return max(page_size // 2, MIN_PAGE_SIZE)


def recovered_page_size(page_size: int) -> int:
    """Page size to request after a complete reply: double, at most BATCH."""
    return min(page_size * 2, BATCH)


def fetch_ops(after_seq: int, sync_uuid: str, page_size: int) -> tuple[requests.Response, list[dict[str, Any]], int]:
    """Fetch the page of ops after after_seq, retrying until one arrives whole.

    Returns the response, its ops and the page size to request next. A reply
    whose body arrives truncated or unreadable halves the page size: a broken
    proxy on the upstream (e.g. one spooling to a full disk) may cut only large
    replies, and resending the same page would never get through. Each complete
    page doubles it back toward BATCH. Other failures retry at the same size.
    """
    backoff = RETRY_SLEEP

    def shrink(reason: str) -> None:
        nonlocal page_size
        smaller = reduced_page_size(page_size)
        if smaller != page_size:
            logging.warning("page_size %d -> %d after %s", page_size, smaller, reason)
            page_size = smaller

    while True:
        try:
            params: dict[str, str | int] = {"after_seq": after_seq, "page_size": page_size, "sync_uuid": sync_uuid}
            response = requests.get(EMBEDS_URL, params=params, timeout=60)
            if not response.ok:
                logging.warning("Embedding-updates API returned %s; retrying in %s s",
                                response.status_code, backoff)
            else:
                try:
                    ops = response.json()
                except (ValueError, json.JSONDecodeError) as e:
                    logging.warning("Invalid JSON from embedding-updates: %s; retrying in %s s", e, backoff)
                    shrink("an unreadable reply")
                else:
                    larger = recovered_page_size(page_size)
                    if larger != page_size:
                        logging.info("page_size %d -> %d after a complete reply", page_size, larger)
                    return response, ops, larger
        except (ChunkedEncodingError, ContentDecodingError) as e:
            logging.warning("Error fetching embeddings: %s; retrying in %s s", e, backoff)
            shrink("a truncated reply")
        except RequestException as e:
            logging.warning("Error fetching embeddings: %s; retrying in %s s", e, backoff)
        time.sleep(backoff)
        backoff = min(backoff * 2, MAX_BACKOFF)


class _Prefetch:
    """fetch_ops(after_seq, ...) running on a daemon thread (one that never
    holds up the process's exit while the upstream is unreachable)."""

    def __init__(self, after_seq: int, sync_uuid: str, page_size: int) -> None:
        self.after_seq = after_seq
        self.page_size = page_size
        self._result: tuple[requests.Response, list[dict[str, Any]], int] | None = None
        self._thread = threading.Thread(
            target=self._run, args=(after_seq, sync_uuid, page_size), daemon=True)
        self._thread.start()

    def _run(self, after_seq: int, sync_uuid: str, page_size: int) -> None:
        self._result = fetch_ops(after_seq, sync_uuid, page_size)

    def result(self) -> tuple[requests.Response, list[dict[str, Any]], int]:
        self._thread.join()
        if self._result is None:
            raise RuntimeError(f"prefetch of the page after seq {self.after_seq} failed; see the log")
        return self._result


def main() -> None:
    # keep a copy of the log in the datadir when asked to (haf_api_node sets
    # LOG_FILE to a file under logs/apps, which survives docker compose down)
    log_file = os.environ.get("LOG_FILE", "")
    if log_file and log_file != "STDOUT":
        handler = logging.FileHandler(log_file)
        handler.setFormatter(logging.Formatter("%(asctime)s %(levelname)s %(message)s"))
        logging.getLogger().addHandler(handler)

    conn = psycopg.connect(DB_DSN)
    conn = setup_notice_handler(conn)
    acquire_app_locks(conn)
    # a build that died with an earlier run of the syncer may have left it set
    with conn.cursor() as cur:
        cur.execute("SELECT hivesense_app.set_index_build_finalizing(FALSE)")
    conn.commit()

    # fetch server status and validate. /sync-chains (newer upstreams) lists
    # every chain the server can supply; /sync-settings describes its primary
    # chain and is all an older upstream offers.
    server_status = fetch_server_status()
    chains = fetch_sync_chains()
    if chains is None:
        logging.info("Upstream does not offer /sync-chains (older hivesense); using /sync-settings")

    conn = ensure_connection_alive(conn)
    sync_uuid, chain = validate_local_state(conn, server_status, chains)
    check_upstream_skip_count(chain.get("skipped_op_count"))

    global EMBEDS_URL
    if chain.get("base_url"):
        EMBEDS_URL = chain["base_url"].rstrip("/") + "/embedding-updates"
        logging.info("Chain %s is served from %s", sync_uuid, chain["base_url"])

    ensure_context_detached(conn)

    last_seen_current_block_num = None
    last_seen_upstream_skips = None
    page_size = BATCH
    prefetch: _Prefetch | None = None
    index_build = IndexBuild()
    while True:
        conn = ensure_connection_alive(conn)
        ensure_context_detached(conn)

        # determine how far we've synced
        with conn.cursor() as cur:
            after_seq = get_last_seq(cur)
        # we may sleep just below, so rollback to avoid holding any locks
        conn.rollback()

        if prefetch is not None and prefetch.after_seq == after_seq:
            requested = prefetch.page_size
            response, ops, page_size = prefetch.result()
        else:
            # a prefetch past a batch that did not commit is dropped: only the
            # committed sync_seq decides what comes next
            requested = page_size
            response, ops, page_size = fetch_ops(after_seq, sync_uuid, page_size)
        prefetch = None

        # Make sure the DB handle is still alive after the (potentially long) HTTP loop above
        conn = ensure_connection_alive(conn)

        # React to the upstream's skip count BEFORE applying anything from this
        # page. The upstream bumps its count in the same transaction that
        # publishes a batch containing a gap, so checking here guarantees an
        # exit-mode node never applies ops from beyond a gap: our local data
        # stays a complete prefix of the upstream stream.
        header_skips = response.headers.get("X-Skipped-Op-Count")
        upstream_skips = int(header_skips) if header_skips is not None else None
        check_upstream_skip_count(upstream_skips)
        if upstream_skips is not None and upstream_skips != last_seen_upstream_skips:
            store_upstream_skip_count(conn, upstream_skips)
            last_seen_upstream_skips = upstream_skips

        # manage the current_block_num stored in the context.  The way we manage it isn't perfect, but it's
        # probably fine for our usage.
        # When we get a list of ops from the server, we set our current_block_num to the highest one among
        # the applied non-delete ops, never moving it backwards (see next_context_block()).
        # When we get an empty list, we update the current_block_num to match the API server's, capped at
        # our local hivemind head (see empty_page_context_block()).
        # That way, when we're well out-of-sync, we'll keep our current_block_num matching the last embedding
        # we've synced.  Once we're in sync, we'll advance our current_block_num to match the server, even if
        # blocks are going by without generating any new embedding-related events.
        if not ops:
            upstream_block = upstream_current_block(response.headers)
            with conn.cursor() as cur:
                head = hivemind_head_block(cur)
                context_block = empty_page_context_block(upstream_block, head, last_seen_current_block_num)
                if context_block is not None:
                    cur.execute("SELECT hive.app_set_current_block_num('hivesense_app', %s)", (context_block,))
            conn.commit()
            if context_block is not None:
                last_seen_current_block_num = context_block
            index_build.when_caught_up(conn, min(upstream_block, head), head,
                                       f"the upstream, at block {upstream_block}, has no more ops")
            time.sleep(3)
            continue

        if len(ops) >= requested:
            # a full page: fetch the next one while this one applies. Its
            # after_seq is this page's last seq, not yet committed; the next
            # iteration uses it only if get_last_seq() then agrees.
            prefetch = _Prefetch(max(op["sync_seq"] for op in ops), sync_uuid, page_size)

        # wait until hivemind has caught up to the highest block in this batch.
        # Delete ops are excluded: deleted_embeddings is never pruned, so a post
        # edited twice yields a delete op at the first edit's seq whose
        # last_vectors_block (read from post_data) is the block of the LATEST edit,
        # possibly near head. The deletion's own block is not stored anywhere, so
        # there is no correct value to wait for, and waiting on the latest-edit
        # block would park a node in initial sync until hivemind caught up to it.
        # resolve_batch_posts() treats a delete whose post is missing as a no-op.
        block_nums = [op.get('last_vectors_block') for op in ops if op.get('last_vectors_block') is not None and op.get('op') != 'delete']
        max_block = max(block_nums) if block_nums else None
        if max_block is not None:
            while True:
                conn = ensure_connection_alive(conn)
                with conn.cursor() as cur:
                    head = hivemind_head_block(cur)

                # rollback to avoid hold any locks on the context if we sleep below
                conn.rollback()

                if head >= max_block:
                    break
                logging.info(
                    "Waiting for hivemind head block %s (currently at %s)",
                    max_block, head
                )
                # the syncer can go no further until hivemind passes its head:
                # it has caught up with hivemind
                index_build.when_caught_up(conn, max_block, head,
                                           f"the next batch waits for hivemind to reach block {max_block}")
                time.sleep(1)

        resolved, absent, ignored_deletes = resolve_batch_posts(conn, ops, max_block)

        # Advance the sequence past EVERY op in this batch -- resolved AND skipped.
        # A skipped op is permanently absent, so it must never be re-fetched; the seq
        # has to reach the batch maximum regardless of which ops resolved. Taking the
        # max over `resolved` alone would (a) raise ValueError and crash-loop when a
        # whole batch is skipped, and (b) leave a skipped op whose sync_seq is higher
        # than the last resolved op un-cleared, re-fetching it forever -- both revive
        # the exact permanent stall this fix removes. get_last_seq() reads
        # max_visible_sync_seq back as a floor for after_seq, which is what actually
        # keeps skipped ops from being re-fetched (the data tables alone can't cover
        # a skipped op at the tail of the stream).
        batch_max_seq = max(op["sync_seq"] for op in ops)

        batch_start = time.monotonic()
        deletes = sum(1 for r in resolved if r.op["op"] == "delete")
        inserts = len(resolved) - deletes
        skipped = absent
        # apply the resolved operations in one batch transaction
        with conn.cursor() as cur:
            apply_batch(cur, resolved, batch_max_seq, absent)
            context_block = next_context_block(resolved, last_seen_current_block_num)
            if context_block is not None and context_block != last_seen_current_block_num:
                cur.execute("SELECT hive.app_set_current_block_num('hivesense_app', %s)", (context_block,))
                last_seen_current_block_num = context_block

        conn.commit()

        elapsed = time.monotonic() - batch_start
        total_ops = inserts + deletes + skipped + ignored_deletes
        ops_per_sec = total_ops / elapsed if elapsed > 0 else 0
        skip_part = f", {skipped} skipped" if skipped else ""
        if ignored_deletes:
            skip_part += f", {ignored_deletes} deletes of absent posts ignored"
        logging.info(
            "Applied %d ops (%d inserts, %d deletes%s) in %.1fs (%.1f ops/s) | seq=%s block=%s",
            total_ops, inserts, deletes, skip_part,
            elapsed, ops_per_sec, batch_max_seq, last_seen_current_block_num
        )

        conn = index_build.after_batch(conn, max_block)


if __name__ == "__main__":
    main()
