-- The HNSW build's host gate: index_build_min_workers() caps hnsw_min_build_workers
-- at the parallel workers the build requests (index_build_workers(), at most
-- hnsw_early_build_workers when capped) and needs none for a table below
-- min_parallel_table_scan_size; index_build_contention() names free vs needed
-- workers when too few are free; set_index_build_finalizing() sets and clears
-- hafd.contexts.is_finalizing, so that hive.finalizing_contexts() lists
-- hivesense_app (skipped on a HAF without the flag; an older HAF lists only
-- attached contexts, and the syncer keeps hivesense_app detached).
-- Run as haf_admin against an installed database:
--   psql ... -v ON_ERROR_STOP=on -f tests/test_index_build_gate.sql
-- The settings changed are rolled back.
BEGIN;
DO $$
DECLARE
    __max_workers INT := CURRENT_SETTING('max_parallel_workers')::INT;
    __requested INT;
    __reason TEXT;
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
    RAISE NOTICE 'test_index_build_gate: PASS';
END
$$;
ROLLBACK;
