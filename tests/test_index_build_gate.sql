-- The HNSW build's host gate: index_build_min_workers() caps hnsw_min_build_workers
-- at the parallel workers the build requests (index_build_workers(), at most
-- hnsw_early_build_workers when capped) and needs none for a table below
-- min_parallel_table_scan_size; index_build_contention() names free vs needed
-- workers when too few are free; set_index_build_finalizing() sets and clears
-- hafd.contexts.is_finalizing, so that hive.finalizing_contexts() lists
-- hivesense_app (skipped on a HAF without the flag; an older HAF lists only
-- attached contexts, and the syncer keeps hivesense_app detached), and does
-- nothing without a hivesense_app context; hivemind_post_sync_wait_reason()
-- names hivemind's pending finalization (hivemind not live) and its owed
-- hive_posts compaction (with hivemind live, for hnsw_compaction_wait_minutes
-- after it was first seen live, then gives up once with a NOTICE
-- 'Gave up waiting for hivemind''s hive_posts compaction' and returns NULL),
-- and nothing on a hivemind without hive_state.hive_posts_compaction_owed.
-- Run as haf_admin against an installed database:
--   psql ... -v ON_ERROR_STOP=on -f tests/test_index_build_gate.sql
-- The settings and hivemind's and HAF's state changed are rolled back (HAF's
-- head is pinned in replica mode, its block row may be missing).
BEGIN;
DO $$
DECLARE
    __max_workers INT := CURRENT_SETTING('max_parallel_workers')::INT;
    __requested INT;
    __reason TEXT;
    __moved BOOLEAN := FALSE;
BEGIN
    SET LOCAL min_parallel_table_scan_size = 0;
    UPDATE hivesense_app.hivesense_app_status SET hnsw_min_build_workers = 1000, hnsw_early_build_workers = 2;
    __requested := hivesense_app.index_build_workers(FALSE);
    ASSERT __requested = LEAST(32, __max_workers), FORMAT('a build requests %s workers', __requested);
    ASSERT hivesense_app.index_build_min_workers(FALSE) = __requested,
        FORMAT('hnsw_min_build_workers above the request must be capped at it: %s',
               hivesense_app.index_build_min_workers(FALSE));
    ASSERT hivesense_app.index_build_workers(TRUE) = LEAST(2, __requested),
        FORMAT('a capped build requests %s workers', hivesense_app.index_build_workers(TRUE));
    ASSERT hivesense_app.index_build_min_workers(TRUE) = LEAST(2, __requested),
        FORMAT('the floor of a capped build must be capped at hnsw_early_build_workers: %s',
               hivesense_app.index_build_min_workers(TRUE));

    UPDATE hivesense_app.hivesense_app_status SET hnsw_min_build_workers = 1;
    ASSERT hivesense_app.index_build_min_workers(FALSE) = LEAST(1, __requested),
        FORMAT('the floor below the request: %s', hivesense_app.index_build_min_workers(FALSE));

    SET LOCAL min_parallel_table_scan_size = '1GB';
    ASSERT hivesense_app.index_build_min_workers(FALSE) = 0,
        FORMAT('a table pgvector builds without workers needs none: %s', hivesense_app.index_build_min_workers(FALSE));

    __reason := hivesense_app.index_build_contention(__max_workers + 1);
    ASSERT __reason LIKE FORMAT('%% of %s parallel workers free (need %s)', __max_workers, __max_workers + 1),
        FORMAT('the wait reason with too few parallel workers free: %s', COALESCE(__reason, 'none'));
    __reason := hivesense_app.index_build_contention(0);
    ASSERT __reason IS NULL OR __reason NOT LIKE '%parallel workers free%',
        FORMAT('the wait reason needing no workers: %s', __reason);

    IF NOT EXISTS (
        SELECT 1 FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
         WHERE n.nspname = 'hive' AND p.proname = 'app_set_finalizing'
    ) THEN
        RAISE NOTICE 'test_index_build_gate: SKIP the finalizing flag (HAF has no hive.app_set_finalizing)';
        RAISE NOTICE 'test_index_build_gate: PASS';
        RETURN;
    END IF;
    PERFORM hivesense_app.set_index_build_finalizing(TRUE);
    ASSERT (SELECT is_finalizing FROM hafd.contexts WHERE name = 'hivesense_app'), 'the flag was not set';
    IF hive.app_context_is_attached('hivesense_app')
       OR POSITION('is_attached' IN PG_GET_FUNCTIONDEF('hive.finalizing_contexts(integer)'::REGPROCEDURE)) = 0 THEN
        ASSERT 'hivesense_app' IN (SELECT name FROM hive.finalizing_contexts(0)),
            'hive.finalizing_contexts() does not list hivesense_app while its flag is set';
    ELSE
        RAISE NOTICE 'test_index_build_gate: SKIP hive.finalizing_contexts() (this HAF lists only attached contexts)';
    END IF;
    PERFORM hivesense_app.set_index_build_finalizing(FALSE);
    ASSERT NOT (SELECT is_finalizing FROM hafd.contexts WHERE name = 'hivesense_app'), 'the flag was not cleared';
    -- without a hivesense_app context it must not call hive.app_set_finalizing(),
    -- which raises for a missing context
    BEGIN
        BEGIN
            UPDATE hafd.contexts SET name = 'hivesense_app_test_moved' WHERE name = 'hivesense_app';
            __moved := TRUE;
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'test_index_build_gate: SKIP the missing context (hafd.contexts.name cannot be changed here: %)', SQLERRM;
        END;
        IF __moved THEN
            PERFORM hivesense_app.set_index_build_finalizing(TRUE);
        END IF;
        RAISE EXCEPTION USING ERRCODE = 'P0099', MESSAGE = 'roll the moved context back';
    EXCEPTION WHEN SQLSTATE 'P0099' THEN
        NULL;
    END;
    RAISE NOTICE 'test_index_build_gate: PASS';
END
$$;
ROLLBACK;

-- hivemind's finalization and its hive_posts compaction
-- (hivemind_post_sync_wait_reason())
CREATE FUNCTION pg_temp.set_hivemind(_finalized BOOLEAN, _live BOOLEAN, _owed BOOLEAN DEFAULT NULL)
RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    UPDATE hivemind_app.hive_state SET last_completed_block_num = CASE WHEN _finalized THEN 2 ELSE 1 END;
    IF _owed IS NOT NULL THEN
        UPDATE hivemind_app.hive_state SET hive_posts_compaction_owed = _owed;
    END IF;
    SET LOCAL session_replication_role = replica;
    UPDATE hafd.hive_state
       SET consistent_block = hive.app_get_current_block_num('hivemind_app') + CASE WHEN _live THEN 0 ELSE 1000 END;
    SET LOCAL session_replication_role = origin;
    ASSERT (hivesense_app.hivemind_live_wait_reason() IS NULL) = (_finalized AND _live),
        FORMAT('could not make hivemind %s: %s', CASE WHEN _finalized AND _live THEN 'live' ELSE 'not live' END,
               COALESCE(hivesense_app.hivemind_live_wait_reason(), 'live'));
END
$$;

BEGIN;
DO $$
DECLARE
    __reason TEXT;
BEGIN
    ASSERT (SELECT COUNT(*) FROM hivemind_app.hive_state) = 1, 'expected one hivemind_app.hive_state row';
    UPDATE hivesense_app.hivesense_app_status SET hnsw_compaction_wait_minutes = 45;

    PERFORM pg_temp.set_hivemind(FALSE, FALSE);
    __reason := hivesense_app.hivemind_post_sync_wait_reason();
    ASSERT __reason LIKE 'hivemind finalizes its massive sync%',
        FORMAT('the wait reason while hivemind finalizes: %s', COALESCE(__reason, 'none'));
    ASSERT (SELECT hivemind_live_since FROM hivesense_app.hivesense_app_status) IS NULL,
        'hivemind not live must clear hivemind_live_since';

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
         WHERE table_schema = 'hivemind_app' AND table_name = 'hive_state'
           AND column_name = 'hive_posts_compaction_owed'
    ) THEN
        PERFORM pg_temp.set_hivemind(TRUE, TRUE);
        __reason := hivesense_app.hivemind_post_sync_wait_reason();
        ASSERT __reason IS NULL,
            FORMAT('a hivemind without hive_posts_compaction_owed must not hold the build: %s', __reason);
        ALTER TABLE hivemind_app.hive_state ADD COLUMN hive_posts_compaction_owed BOOLEAN NOT NULL DEFAULT FALSE;
    END IF;

    PERFORM pg_temp.set_hivemind(TRUE, TRUE, FALSE);
    __reason := hivesense_app.hivemind_post_sync_wait_reason();
    ASSERT __reason IS NULL, FORMAT('hivemind live with no compaction owed: %s', __reason);
    ASSERT (SELECT hivemind_live_since FROM hivesense_app.hivesense_app_status) IS NOT NULL,
        'hivemind seen live must set hivemind_live_since';

    PERFORM pg_temp.set_hivemind(TRUE, FALSE, TRUE);
    __reason := hivesense_app.hivemind_post_sync_wait_reason();
    ASSERT __reason LIKE 'hivemind owes its hive_posts compaction%',
        FORMAT('the wait reason with the compaction owed before hivemind is live: %s', COALESCE(__reason, 'none'));

    PERFORM pg_temp.set_hivemind(TRUE, TRUE, TRUE);
    __reason := hivesense_app.hivemind_post_sync_wait_reason();
    ASSERT __reason LIKE 'hivemind, live since %, has not compacted hive_posts yet%',
        FORMAT('the wait reason with the compaction owed within the bound: %s', COALESCE(__reason, 'none'));

    UPDATE hivesense_app.hivesense_app_status SET hivemind_live_since = CLOCK_TIMESTAMP() - INTERVAL '46 minutes';
    __reason := hivesense_app.hivemind_post_sync_wait_reason();
    ASSERT __reason IS NULL, FORMAT('the compaction wait past the bound: %s', __reason);
    ASSERT (SELECT hivemind_compaction_wait_given_up FROM hivesense_app.hivesense_app_status),
        'giving up the compaction wait must be recorded';
    -- logged only once: run-checks.sh counts the NOTICE
    __reason := hivesense_app.hivemind_post_sync_wait_reason();
    ASSERT __reason IS NULL, FORMAT('the compaction wait once given up: %s', __reason);

    PERFORM pg_temp.set_hivemind(TRUE, FALSE, TRUE);
    PERFORM hivesense_app.hivemind_post_sync_wait_reason();
    ASSERT NOT (SELECT hivemind_compaction_wait_given_up FROM hivesense_app.hivesense_app_status),
        'hivemind not live must reset the given-up compaction wait';
    RAISE NOTICE 'test_index_build_gate: PASS hivemind_post_sync_wait_reason()';
END
$$;
ROLLBACK;
