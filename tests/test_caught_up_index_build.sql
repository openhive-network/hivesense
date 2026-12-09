-- The end-of-sync HNSW build's trigger, caught_up_index_build_wait_reason(): it
-- may start once hivesense has caught up with hivemind's committed head and
-- either hivemind is live, or hivemind has left its massive sync (its stage is
-- live: it finalizes, or has finalized) while HAF is not live; not while
-- hivesense is behind hivemind, nor while hivemind is still in a massive stage.
-- Run as haf_admin against an installed database:
--   psql ... -v ON_ERROR_STOP=on -f tests/test_caught_up_index_build.sql
-- hivemind's marker and HAF's state are changed inside transactions that are
-- rolled back. HAF's head is pinned without the block row its foreign key wants
-- (the test database may hold no blocks), hence replica mode. A HAF without
-- early block processing (released 1.28.8) cannot be made not live here, so
-- there the cases that need it are skipped.
CREATE FUNCTION pg_temp.haf_can_be_made_not_live() RETURNS BOOLEAN LANGUAGE sql AS $$
    SELECT EXISTS (
        SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'hive' AND p.proname = 'app_context_set_early_block_processing'
    )
$$;

-- hivemind finalized, HAF's head 1000 blocks past hivemind's (so hivemind is
-- not live): _hivemind_finalized FALSE puts the marker back to its seed 1;
-- _stage, unless NULL, becomes hivemind's context's current stage
CREATE FUNCTION pg_temp.set_hivemind(_hivemind_finalized BOOLEAN, _hivemind_live BOOLEAN, _stage TEXT DEFAULT NULL)
RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF _stage IS NOT NULL THEN
        UPDATE hafd.contexts SET loop.current_stage.name = _stage WHERE name = 'hivemind_app';
        ASSERT hive.get_current_stage_name('hivemind_app') = _stage, 'could not set hivemind''s stage';
    END IF;
    ASSERT (SELECT COUNT(*) FROM hivemind_app.hive_state) = 1, 'expected one hivemind_app.hive_state row';
    UPDATE hivemind_app.hive_state
       SET last_completed_block_num = CASE WHEN _hivemind_finalized THEN 2 ELSE 1 END;
    SET LOCAL session_replication_role = replica;
    UPDATE hafd.hive_state
       SET consistent_block = hive.app_get_current_block_num('hivemind_app') + CASE WHEN _hivemind_live THEN 0 ELSE 1000 END;
    SET LOCAL session_replication_role = origin;
END
$$;

-- HAF not live (hived replays or HAF restores its indexes)
BEGIN;
DO $$
DECLARE
    __head INT;
    __reason TEXT;
BEGIN
    IF NOT pg_temp.haf_can_be_made_not_live() THEN
        RAISE NOTICE 'test_caught_up_index_build: SKIP the cases with HAF not live (HAF has no early block processing)';
        RETURN;
    END IF;
    -- hivemind has left its massive sync and finalizes (marker at its seed 1)
    PERFORM pg_temp.set_hivemind(FALSE, FALSE, 'live');
    PERFORM hive.disable_fk_of_irreversible();
    PERFORM hive.disable_indexes_of_irreversible('keep-monotonic');
    ASSERT NOT hive.is_instance_ready(), 'deferred indexes are missing, the instance must not be ready';
    __head := hivesense_app.hivemind_committed_block();

    ASSERT hivesense_app.hivemind_finalization_pending(), 'the marker at 1 must leave the finalization pending';
    __reason := hivesense_app.caught_up_index_build_wait_reason(__head);
    ASSERT __reason IS NULL,
        FORMAT('caught up with hivemind, hivemind finalizing and HAF not live: no build (%s)', __reason);
    __reason := hivesense_app.caught_up_index_build_wait_reason(__head + 5);
    ASSERT __reason IS NULL,
        FORMAT('past hivemind''s head, hivemind finalizing and HAF not live: no build (%s)', __reason);

    __reason := hivesense_app.caught_up_index_build_wait_reason(__head - 1);
    ASSERT __reason = FORMAT('hivesense is at block %s, 1 blocks behind hivemind''s committed head %s', __head - 1, __head),
        FORMAT('a build with hivesense behind a finalizing hivemind: %s', COALESCE(__reason, 'no wait reason'));

    PERFORM pg_temp.set_hivemind(TRUE, FALSE);
    ASSERT NOT hivesense_app.hivemind_finalization_pending(), 'the marker past 1 must end the pending finalization';
    __reason := hivesense_app.caught_up_index_build_wait_reason(__head);
    ASSERT __reason IS NULL,
        FORMAT('caught up with hivemind, hivemind finalized and HAF not live: no build (%s)', __reason);

    -- hivemind still syncs: caught up with it is no reason to build
    PERFORM pg_temp.set_hivemind(FALSE, FALSE, 'MASSIVE_WITH_INDEXES');
    __reason := hivesense_app.caught_up_index_build_wait_reason(__head);
    ASSERT __reason = 'hivemind is in stage MASSIVE_WITH_INDEXES, still in its massive sync',
        FORMAT('a build while hivemind is in MASSIVE_WITH_INDEXES: %s', COALESCE(__reason, 'no wait reason'));
    PERFORM pg_temp.set_hivemind(FALSE, FALSE, 'MASSIVE_WITHOUT_INDEXES');
    __reason := hivesense_app.caught_up_index_build_wait_reason(__head);
    ASSERT __reason = 'hivemind is in stage MASSIVE_WITHOUT_INDEXES, still in its massive sync',
        FORMAT('a build while hivemind is in MASSIVE_WITHOUT_INDEXES: %s', COALESCE(__reason, 'no wait reason'));
END
$$;
ROLLBACK;

-- HAF live
BEGIN;
DO $$
DECLARE
    __head INT;
    __reason TEXT;
BEGIN
    PERFORM pg_temp.set_hivemind(TRUE, TRUE);
    ASSERT hive.is_instance_ready(), 'the rollback did not restore the indexes';
    __head := hivesense_app.hivemind_committed_block();

    __reason := hivesense_app.caught_up_index_build_wait_reason(__head);
    ASSERT __reason IS NULL, FORMAT('caught up with a live hivemind: no build (%s)', __reason);

    __reason := hivesense_app.caught_up_index_build_wait_reason(__head - 1);
    ASSERT __reason LIKE 'hivesense is at block %',
        FORMAT('a build with hivesense behind a live hivemind: %s', COALESCE(__reason, 'no wait reason'));

    -- HAF live and hivemind catching up behind it: the build waits for hivemind
    PERFORM pg_temp.set_hivemind(TRUE, FALSE);
    __head := hivesense_app.hivemind_committed_block();
    __reason := hivesense_app.caught_up_index_build_wait_reason(__head);
    ASSERT __reason LIKE 'HAF is live and hivemind is not: hivemind is at block %',
        FORMAT('a build with HAF live and hivemind behind it: %s', COALESCE(__reason, 'no wait reason'));
    RAISE NOTICE 'test_caught_up_index_build: PASS';
END
$$;
ROLLBACK;
