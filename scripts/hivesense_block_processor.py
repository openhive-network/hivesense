#!/usr/bin/env python3
"""
hivesense_block_processor - client-side range processor for haf_app_driver.py.

Run as:  haf_app_driver.py --app=hivesense \
             --process-python hivesense_block_processor [...]

For each block range delivered by hive.app_next_iteration (inside the driver's
transaction, on the driver's connection):

    1. SELECT hivesense_app.posts_in_range(first, last)
    2. SELECT ... FROM hivesense_app.prepare_post_chunks(ids)
       (leaves session temp tables behind for step 4)
    3. embed the chunk texts over HTTP - concurrently, from THIS process,
       replacing the scheduler/worker sessions that used to block PostgreSQL
       backends on network I/O via plpython (haf#341)
    4. fill temp table tmp_vectors and SELECT hivesense_app.store_post_embeddings()
    5. SELECT hivesense_app.publish_visible_sync_seq()

The driver then commits: vectors, bookkeeping and the context position become
durable atomically, so a crash re-delivers (at most) the current range.
Re-processing a post is idempotent - store_post_embeddings replaces its
vectors under a fresh sync_seq, exactly like an edit.

At the massive -> live transition, or earlier once
hivesense_app.caught_up_index_build_due() says hivesense has caught up with
hivemind's committed head once hivemind has every block HAF has while HAF
restores its indexes (hivemind finalizes or has finalized its massive sync),
or hivesense_app.early_index_build_due() says an early build may start, the HNSW
index build (hivesense_app.ensure_indexes_are_created) is started whenever the
index is missing and no build is in flight, on a connection of its own in a
background thread: the procedure waits for hivemind to be live (unless it
builds early) and commits between its steps, neither of which it can do inside
the driver's transaction. Meanwhile another connection
polls hivesense_app.stop_early_index_build(), which cancels an early build once
hivemind leaves the stage it may overlap, and WORKER_CHECK_SECONDS into each
build hivesense_app.verify_index_build_workers(), which cancels a build that
launched too few parallel workers (the procedure then waits and rebuilds).
The first range of a process clears hivesense's finalizing flag, which a build
that died with its client may have left set. Ranges keep being processed meanwhile
(their inserts wait while the index is being built). The next range after a build
ends logs it if it failed and decides afresh from the database, so an index
dropped or never built is built again, at most once per INDEX_BUILD_RETRY_SECONDS
after a failure.

Configuration (model, server, api style, batch size, parallelism, request
timeouts) comes from hivesense_app.hivesense_app_status, read once per process.
"""

import json
import logging
import os
import socket
import sys
import threading
import time
from concurrent.futures import Future, ThreadPoolExecutor
from http.client import HTTPException
from typing import Any
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

import psycopg2
from psycopg2.extensions import make_dsn
from psycopg2.extras import execute_values

log = logging.getLogger("hivesense")
if not logging.getLogger().handlers:
    # match the driver's timestamp format (ISO-8601 UTC, ms) so interleaved
    # driver and processor lines read as one log
    class _UtcIsoFormatter(logging.Formatter):
        def formatTime(self, record, datefmt=None):
            import datetime
            return datetime.datetime.fromtimestamp(record.created, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.") + f"{int(record.msecs):03d}Z"
    _handler = logging.StreamHandler(sys.stdout)
    _handler.setFormatter(_UtcIsoFormatter("%(asctime)s %(levelname)s %(message)s"))
    logging.getLogger().addHandler(_handler)
    logging.getLogger().setLevel(logging.INFO)

_CONFIG = None
_INDEX_BUILD: Future[None] | None = None
_INDEX_BUILD_FAILED_AT: float | None = None
_FINALIZING_CLEARED = False

INITIAL_RETRY_DELAY = 5
MAX_RETRY_DELAY = 120

# Floor for a batch's first request timeout: the schedule's defaults (30s base,
# 1s per text) would cut a 100-text batch to 100s, while a loaded GPU pool can
# legitimately take minutes on it.
MIN_REQUEST_TIMEOUT = 300

# How often an early HNSW build is checked against hivemind's stage.
EARLY_BUILD_WATCH_SECONDS = 10

# How long after a build is first seen building its launched parallel workers
# are counted
WORKER_CHECK_SECONDS = 60

# Set on the build's connection before its CALL: the backend then ends an early
# build within this long of losing this process, which the watchdog above dies
# with. ensure_indexes_are_created() builds early only with it set.
BUILD_CLIENT_CHECK = "SET client_connection_check_interval = '10s'"

# How long after a failed HNSW build no new one starts
INDEX_BUILD_RETRY_SECONDS = 300

_HNSW_INDEX_MISSING = "SELECT TO_REGCLASS(FORMAT('hivesense_app.%I', hivesense_app.get_hnsw_index_name())) IS NULL"

# Posts per prep slice. Preparing (SQL chunking) and embedding (HTTP) run
# pipelined: while the workers embed slice N's chunks, the main thread runs
# prepare_post_chunks for slice N+1 on the driver's connection - the GPUs no
# longer sit idle through a whole-range serial prep phase.
PREP_SLICE_POSTS = max(1, int(os.environ.get("HIVESENSE_PREP_SLICE_POSTS", "200")))


def _load_config(conn):
    global _CONFIG
    if _CONFIG is not None:
        return _CONFIG
    with conn.cursor() as cur:
        cur.execute(
            """SELECT llm, ollama, coalesce(embedding_api, 'ollama'),
                      embedding_batch_size, parallel_workers, NULLIF(num_ctx, 0),
                      embedding_timeout_base, embedding_timeout_per_text, embedding_timeout_max
               FROM hivesense_app.hivesense_app_status WHERE id = 1"""
        )
        (llm, host, api_style, batch_size, workers, num_ctx,
         timeout_base, timeout_per_text, timeout_max) = cur.fetchone()
        # Mint this node's sync_uuid on the first run (the legacy scheduler did
        # this in its start-up; the driver path has no other hook). Runs inside
        # the driver's transaction, so it commits with the first range.
        cur.execute("SELECT hivesense_app.init_local_sync_identity()")
        log.info("local sync identity: sync_uuid=%s", cur.fetchone()[0])
    _CONFIG = {
        "model": llm,
        "host": (host or "http://localhost:11434").rstrip("/"),
        "api_style": (api_style or "ollama").lower(),
        "batch_size": batch_size or 100,
        "workers": max(1, workers or 1),
        "options": {"num_ctx": num_ctx} if num_ctx else None,
        "timeout_base": timeout_base,
        "timeout_per_text": timeout_per_text,
        "timeout_max": timeout_max,
    }
    log.info(
        "embedding config: model=%(model)s host=%(host)s api=%(api_style)s "
        "batch=%(batch_size)s workers=%(workers)s timeout_base=%(timeout_base)gs "
        "timeout_per_text=%(timeout_per_text)gs timeout_max=%(timeout_max)gs", _CONFIG
    )
    return _CONFIG


def _initial_timeout(cfg: dict[str, Any], n_texts: int) -> float:
    """A batch's first request timeout in seconds, never below MIN_REQUEST_TIMEOUT."""
    return float(max(MIN_REQUEST_TIMEOUT, cfg["timeout_base"], cfg["timeout_per_text"] * n_texts))


def _next_timeout(current: float, timed_out: bool, cap: float) -> float:
    """The request timeout after an attempt: doubled up to `cap` if it timed out,
    unchanged otherwise (waiting longer can't fix a refused connection or a 5xx)."""
    return min(current * 2, cap) if timed_out else current


class EmbeddingRejected(RuntimeError):
    """The embedding server answered a 4xx other than 408/429: deterministic,
    the same request fails the same way every time."""

    def __init__(self, status: int, body: str) -> None:
        super().__init__(f"HTTP {status}: {body}")
        self.status = status
        self.body = body


def _response_body(err: HTTPError) -> str:
    """An HTTPError's response body, shortened for the log."""
    try:
        text = err.read().decode("utf-8", errors="replace").strip()
    except (OSError, HTTPException):
        text = ""
    finally:
        err.close()
    return text[:500] or "(empty body)"


def _embed_batch(cfg: dict[str, Any], texts: list[str], label: str) -> list[list[float]]:
    """One HTTP embedding request; retries transient failures (network, 5xx,
    408, 429) forever with backoff (the sync path must never drop posts - same
    policy as the old in-database embedder). Raises EmbeddingRejected on any
    other 4xx, and ValueError for a host urllib cannot use as an http(s) URL,
    without retrying."""
    payload = {"model": cfg["model"], "input": texts}
    if cfg["api_style"] == "openai":
        url = cfg["host"] + "/v1/embeddings"
    else:
        if cfg["options"]:
            payload["options"] = cfg["options"]
        url = cfg["host"] + "/api/embed"
    # Built before the retry loop: a URL urllib cannot use is a configuration
    # error, raised at once rather than retried.
    req = Request(url, data=json.dumps(payload).encode(), headers={"Content-Type": "application/json"})
    if req.type not in ("http", "https"):
        raise ValueError(f"unknown url type: {req.type!r} in embedding URL {url!r}")
    delay = INITIAL_RETRY_DELAY
    timeout = _initial_timeout(cfg, len(texts))
    timeout_cap = max(cfg["timeout_max"], timeout)
    attempts = 0
    reply_key = "data" if cfg["api_style"] == "openai" else "embeddings"
    while True:
        timed_out = False
        # The body is read inside the try: a reply can stall or break off
        # after its status line, which is as transient as a failed connect.
        try:
            with urlopen(req, timeout=timeout) as resp:
                if resp.getcode() == 200:
                    data = json.loads(resp.read().decode())
                    if isinstance(data, dict) and reply_key in data:
                        break
                    last_err = f"malformed reply: no {reply_key!r} in the JSON body"
                else:
                    last_err = f"HTTP {resp.getcode()}"
        except HTTPError as e:
            reply = _response_body(e)
            if 400 <= e.code < 500 and e.code not in (408, 429):
                log.error("[%s] HTTP %s, not retrying: %s", label, e.code, reply)
                raise EmbeddingRejected(e.code, reply) from e
            last_err = f"HTTP {e.code} ({reply})"
        except (URLError, OSError, HTTPException) as e:
            # A timeout while connecting arrives wrapped in URLError, one
            # while waiting for or reading the response arrives bare.
            timed_out = isinstance(e, socket.timeout) or isinstance(getattr(e, "reason", None), socket.timeout)
            last_err = f"network error: timed out after {timeout:g}s" if timed_out else f"network error: {str(e) or repr(e)}"
        except ValueError as e:
            # Not UTF-8 or not JSON: most likely a reply cut short.
            last_err = f"malformed reply: {e}"
        attempts += 1
        log.warning("[%s] %s, retrying in %ss (attempt %s)", label, last_err, delay, attempts)
        time.sleep(delay)
        delay = min(delay * 2, MAX_RETRY_DELAY)
        timeout = _next_timeout(timeout, timed_out, timeout_cap)
    if cfg["api_style"] == "openai":
        return [item["embedding"] for item in sorted(data.get("data", []), key=lambda o: o.get("index", 0))]
    embeddings: list[list[float]] = data.get("embeddings", [])
    return embeddings


def _rejected_text(cfg: dict[str, Any], batch: list[tuple[int, int, str]], label: str,
                   rejected: EmbeddingRejected) -> EmbeddingRejected:
    """The error for a batch the server rejected, naming the text it refuses:
    each text of a larger batch is resent alone to find it."""
    if len(batch) > 1:
        for post_id, chunk_number, text in batch:
            try:
                _embed_batch(cfg, [text], f"{label} post_id {post_id} chunk_number {chunk_number}")
            except EmbeddingRejected as single:
                return EmbeddingRejected(single.status, f"post_id {post_id} chunk_number {chunk_number}: {single.body}")
        return EmbeddingRejected(rejected.status, f"{rejected.body} (each of the batch's {len(batch)} texts is accepted alone)")
    post_id, chunk_number, _ = batch[0]
    return EmbeddingRejected(rejected.status, f"post_id {post_id} chunk_number {chunk_number}: {rejected.body}")


def _embed_one(cfg: dict[str, Any], batch: list[tuple[int, int, str]], label: str) -> list[tuple[int, int, str]]:
    """batch: [(post_id, chunk_number, text)] -> [(post_id, chunk_number, vec_text)]"""
    try:
        vecs = _embed_batch(cfg, [c[2] for c in batch], label)
    except EmbeddingRejected as rejected:
        raise _rejected_text(cfg, batch, label, rejected) from rejected
    if len(vecs) != len(batch):
        raise RuntimeError(f"embedding server returned {len(vecs)} vectors for {len(batch)} inputs")
    return [(c[0], c[1], "[" + ",".join(map(str, v)) + "]") for c, v in zip(batch, vecs)]


class _NoticeLog:
    """psycopg2 connection.notices replacement: logs each server notice as it
    arrives instead of keeping it in a list."""

    def append(self, notice: str) -> None:
        log.info("%s", notice.strip())


class _WorkerCheck:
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


def _watch_build_until(dsn: str, done: threading.Event) -> None:
    """Poll, on a connection of its own until `done` is set,
    hivesense_app.stop_early_index_build() and, once per build,
    hivesense_app.verify_index_build_workers(), logging what they report."""
    conn = psycopg2.connect(dsn)
    try:
        conn.autocommit = True
        check = _WorkerCheck()
        with conn.cursor() as cur:
            while not done.wait(EARLY_BUILD_WATCH_SECONDS):
                cur.execute("SELECT hivesense_app.stop_early_index_build()")
                stopped = cur.fetchone()[0]
                if stopped:
                    log.warning("%s", stopped)
                cur.execute("SELECT pid, started FROM hivesense_app.building_index_build()")
                pid = check.due(cur.fetchone())
                if pid is None:
                    continue
                cur.execute("SELECT cancelled, message FROM hivesense_app.verify_index_build_workers(%s)", (pid,))
                cancelled, message = cur.fetchone()
                if message:
                    log.log(logging.WARNING if cancelled else logging.INFO, "%s", message)
    finally:
        conn.close()


def _build_indexes(dsn: str, caught_up_block: int | None) -> None:
    done = threading.Event()
    watcher = threading.Thread(target=_watch_build_until, args=(dsn, done),
                               name="hnsw-build-watch", daemon=True)
    watcher.start()
    try:
        conn = psycopg2.connect(dsn)
        try:
            conn.autocommit = True
            conn.notices = _NoticeLog()
            with conn.cursor() as cur:
                cur.execute(BUILD_CLIENT_CHECK)
                if caught_up_block is None:
                    cur.execute("CALL hivesense_app.ensure_indexes_are_created()")
                else:
                    cur.execute("CALL hivesense_app.ensure_indexes_are_created(%s)", (caught_up_block,))
        finally:
            conn.close()
    finally:
        done.set()
        watcher.join()
    log.info("HNSW indexes ensured")


def _start_index_build(conn: psycopg2.extensions.connection, caught_up_block: int | None = None) -> Future[None]:
    """Run ensure_indexes_are_created(caught_up_block) in a background thread,
    on a new autocommit connection with the driver connection's parameters."""
    params = conn.info.dsn_parameters
    if conn.info.password is not None:
        params["password"] = conn.info.password
    executor = ThreadPoolExecutor(max_workers=1, thread_name_prefix="hnsw-build")
    try:
        return executor.submit(_build_indexes, make_dsn(**params), caught_up_block)
    finally:
        executor.shutdown(wait=False)


def _collect_index_build() -> None:
    """Forget a finished build, logging its error, so the next range decides afresh."""
    global _INDEX_BUILD, _INDEX_BUILD_FAILED_AT
    if _INDEX_BUILD is None or not _INDEX_BUILD.done():
        return
    try:
        _INDEX_BUILD.result()
    except psycopg2.Error as e:
        log.error("HNSW index build failed (retrying in %ss if the index is still missing): %s",
                  INDEX_BUILD_RETRY_SECONDS, e)
        _INDEX_BUILD_FAILED_AT = time.monotonic()
    _INDEX_BUILD = None


def _index_build_backing_off() -> bool:
    return (_INDEX_BUILD_FAILED_AT is not None
            and time.monotonic() - _INDEX_BUILD_FAILED_AT < INDEX_BUILD_RETRY_SECONDS)


def _fetch_flag(cur: psycopg2.extensions.cursor) -> bool:
    row = cur.fetchone()
    return row is not None and bool(row[0])


def _decide_index_build(conn: psycopg2.extensions.connection, cur: psycopg2.extensions.cursor,
                        stage: str, last_block: int) -> Future[None] | None:
    """Start the missing HNSW index's build if one may start after this range."""
    # Build the HNSW indexes at the massive -> live transition, or as soon as
    # this range reaches HAF's synced head (covers a --stop-at-block run that
    # ends inside the massive stage - the legacy scheduler built them on its
    # block-limit exit); never while hived still replays. Or once this range
    # reaches hivemind's committed head once hivemind has every block HAF has
    # while HAF restores its indexes (caught_up_index_build_due()). Or earlier, while hivemind
    # syncs without indexes and hivesense is close enough to the chain's
    # estimated head (early_index_build_due()).
    cur.execute("SELECT hivesense_app.massive_sync_finished('hivesense_app', %s)", (last_block,))
    if _fetch_flag(cur):
        log.info("caught up (stage %s, block %s): ensuring HNSW indexes exist in the background "
                 "(waits for hivemind to be live; may take a while the first time)", stage, last_block)
        return _start_index_build(conn)
    cur.execute("""
        SELECT hivesense_app.caught_up_index_build_due(%s), hivesense_app.hivemind_committed_block(),
               hivesense_app.caught_up_index_build_condition()
    """, (last_block,))
    due, hivemind_head, condition = cur.fetchone()
    if due:
        log.info("block %s: hivesense has caught up with hivemind's committed head %s, and %s: building "
                 "the HNSW indexes in the background", last_block, hivemind_head, condition)
        return _start_index_build(conn, last_block)
    cur.execute("SELECT hivesense_app.early_index_build_due()")
    if _fetch_flag(cur):
        log.info("block %s: building the HNSW indexes early in the background, while hivemind "
                 "syncs without indexes", last_block)
        return _start_index_build(conn)
    return None


def process_blocks(conn, first_block, last_block) -> None:
    """Entry point called by haf_app_driver.py inside its transaction."""
    global _INDEX_BUILD, _FINALIZING_CLEARED
    cfg = _load_config(conn)
    cur = conn.cursor()
    if not _FINALIZING_CLEARED:
        cur.execute("SELECT hivesense_app.set_index_build_finalizing(FALSE)")
        _FINALIZING_CLEARED = True
    # hivemind's pg_search BM25 index on hive_post_data makes paradedb emit
    # "Aggregate Scan (DataFusion) not used" warnings for our joins on every
    # range; not actionable here, so silence it (placeholder GUC, harmless
    # when pg_search isn't installed)
    cur.execute("SET paradedb.check_aggregate_scan = off")

    cur.execute("SELECT hive.get_current_stage_name('hivesense_app')")
    stage = cur.fetchone()[0]
    # massive sync tolerates redoing the range after a crash; skip the WAL flush wait
    cur.execute("SET LOCAL synchronous_commit = %s", ("off" if stage == "MASSIVE_PROCESSING" else "on",))

    _collect_index_build()
    if _INDEX_BUILD is None and not _index_build_backing_off():
        cur.execute(_HNSW_INDEX_MISSING)
        if cur.fetchone()[0]:
            _INDEX_BUILD = _decide_index_build(conn, cur, stage, last_block)

    cur.execute("SELECT hivesense_app.posts_in_range(%s, %s)", (first_block, last_block))
    post_ids = cur.fetchone()[0]
    if not post_ids:
        return

    # Pipeline: prep slice N+1 (SQL, main thread, driver's connection) while
    # the pool embeds slice N's chunks (HTTP only - the connection is free).
    # tmp_pre/tmp_chunks accumulate across slices (_append) so the store step
    # still sees the whole range.
    slices = [post_ids[i:i + PREP_SLICE_POSTS] for i in range(0, len(post_ids), PREP_SLICE_POSTS)]
    prep_secs = 0.0
    embed_started = None
    futures = []
    vectors = []
    pool = ThreadPoolExecutor(max_workers=cfg["workers"])
    try:
        for slice_no, slice_ids in enumerate(slices):
            t0 = time.monotonic()
            cur.execute(
                "SELECT post_id, chunk_number, chunk_text FROM hivesense_app.prepare_post_chunks(%s, %s)",
                (slice_ids, slice_no > 0),
            )
            chunks = cur.fetchall()
            prep_secs += time.monotonic() - t0
            if not chunks:
                continue
            if embed_started is None:
                embed_started = time.monotonic()
            for b in range(0, len(chunks), cfg["batch_size"]):
                batch = chunks[b:b + cfg["batch_size"]]
                futures.append(pool.submit(_embed_one, cfg, batch, f"slice {slice_no + 1}/{len(slices)} batch {len(futures) + 1}"))
        for f in futures:
            vectors.extend(f.result())  # re-raises worker errors
    finally:
        pool.shutdown(wait=False, cancel_futures=True)
    embed_secs = (time.monotonic() - embed_started) if embed_started is not None else 0.0

    cur.execute("CREATE TEMP TABLE tmp_vectors(post_id INT, chunk_number INT, vec public.vector) ON COMMIT DROP")
    if vectors:
        execute_values(
            cur,
            "INSERT INTO tmp_vectors(post_id, chunk_number, vec) VALUES %s",
            vectors,
            template="(%s, %s, %s::public.vector)",
            page_size=500,
        )
    cur.execute("SELECT * FROM hivesense_app.store_post_embeddings()")
    discarded, processed, stored_chunks, total_tokens = cur.fetchone()
    cur.execute("SELECT * FROM hivesense_app.pop_chunker_counters()")
    truncated, regex_fallback = cur.fetchone()
    cur.execute("SELECT hivesense_app.publish_visible_sync_seq()")
    cur.execute("DROP TABLE tmp_vectors")
    cur.execute("DROP TABLE tmp_chunks")
    cur.execute("DROP TABLE tmp_pre")

    # truncated = sentences hard-cut with no split point found; regex-split =
    # posts sentence-split by the simple regex instead of pySBD. Only shown
    # when nonzero - a rising rate against the chunk count means the splitter
    # is failing on too much real content (per-post detail is in DEBUG).
    splitter_notes = ""
    if truncated:
        splitter_notes += f", {truncated} truncated"
    if regex_fallback:
        splitter_notes += f", {regex_fallback} regex-split"
    log.info(
        "blocks %s..%s: %s post(s), %s chunk(s), %s discarded, %s tokens%s; "
        "prep %.2fs, embed %.2fs overlapped (%.1f chunks/s)",
        first_block, last_block, processed, stored_chunks, discarded, total_tokens,
        splitter_notes, prep_secs, embed_secs,
        (stored_chunks / embed_secs) if embed_secs > 0 else 0.0,
    )
