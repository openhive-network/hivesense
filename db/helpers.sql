-- Create a SECURITY DEFINER wrapper for reading /proc/meminfo
-- This must be created as superuser (haf_admin) before SET ROLE
CREATE OR REPLACE FUNCTION hivesense_app.read_proc_meminfo()
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN pg_read_file('/proc/meminfo', 0, 200);
EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
END;
$$;

-- Grant execute permission to hivesense_owner while still running as haf_admin
GRANT EXECUTE ON FUNCTION hivesense_app.read_proc_meminfo() TO hivesense_owner;

-- Create a SECURITY DEFINER wrapper for getting /dev/shm size
-- This must be created as superuser (haf_admin) before SET ROLE
CREATE OR REPLACE FUNCTION hivesense_app.get_shm_size_gb()
RETURNS NUMERIC
LANGUAGE plpython3u
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
import os
try:
    # Get the size of /dev/shm in bytes
    stat = os.statvfs('/dev/shm')
    total_bytes = stat.f_blocks * stat.f_frsize
    # Convert to GB
    total_gb = total_bytes / (1024 * 1024 * 1024)
    return round(total_gb, 2)
except Exception as e:
    plpy.notice(f"Could not determine /dev/shm size: {e}")
    return None
$$;

-- Grant execute permission to hivesense_owner while still running as haf_admin
GRANT EXECUTE ON FUNCTION hivesense_app.get_shm_size_gb() TO hivesense_owner;

-- The index builds the cluster's other sessions run: pg_stat_progress_create_index's
-- command and the relation (in another database, that database and the oid).
-- SECURITY DEFINER (created as haf_admin before SET ROLE) because hivesense_owner
-- sees neither for another role's session.
CREATE OR REPLACE FUNCTION hivesense_app.other_index_builds()
RETURNS TABLE (command TEXT, relation TEXT)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT p.command,
           CASE WHEN p.datname = current_database() THEN p.relid::REGCLASS::TEXT
                ELSE FORMAT('%s (database %s)', p.relid, p.datname) END
      FROM pg_stat_progress_create_index AS p
     WHERE p.pid <> pg_backend_pid()
$$;

GRANT EXECUTE ON FUNCTION hivesense_app.other_index_builds() TO hivesense_owner;

-- The parallel workers running on the cluster, of the leader _leader_pid or, when
-- NULL, of every session. SECURITY DEFINER for the same reason as
-- other_index_builds().
CREATE OR REPLACE FUNCTION hivesense_app.running_parallel_workers(_leader_pid INT DEFAULT NULL)
RETURNS INT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT COUNT(*)::INT
      FROM pg_stat_activity
     WHERE backend_type = 'parallel worker'
       AND (_leader_pid IS NULL OR leader_pid = _leader_pid)
$$;

GRANT EXECUTE ON FUNCTION hivesense_app.running_parallel_workers(INT) TO hivesense_owner;

SET ROLE hivesense_owner;

CREATE OR REPLACE FUNCTION CONTINUEPROCESSING()
RETURNS BOOLEAN
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  RETURN continue_processing FROM hivesense_app_status LIMIT 1;
END
$$;

CREATE OR REPLACE FUNCTION ALLOWPROCESSING()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  UPDATE hivesense_app_status SET continue_processing = True;
END
$$;

--- Helper function to be called from separate transaction 
--- (must be committed) to safely stop execution of the application.
CREATE OR REPLACE FUNCTION STOPPROCESSING()
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
BEGIN
  UPDATE hivesense_app_status SET continue_processing = False;
END
$$;


CREATE OR REPLACE FUNCTION GET_VERSION()
RETURNS TEXT
LANGUAGE plpgsql STABLE
AS
$$
BEGIN
  RETURN runtime_hash FROM version LIMIT 1;
END;
$$;

CREATE OR REPLACE FUNCTION SET_VERSION(_git_hash TEXT)
RETURNS VOID
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
  _schema_hash TEXT := (SELECT schema_hash FROM version LIMIT 1);
BEGIN
TRUNCATE TABLE version;

IF _schema_hash IS NULL THEN
  INSERT INTO version(schema_hash, runtime_hash) VALUES (_git_hash, _git_hash);
ELSE
  INSERT INTO version(schema_hash, runtime_hash) VALUES (_schema_hash, _git_hash);
END IF;

END
$$;

CREATE OR REPLACE FUNCTION hivesense_app.use_halfvec_index()
RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT use_halfvec_index FROM hivesense_app.hivesense_app_status LIMIT 1 $$;

CREATE OR REPLACE FUNCTION hivesense_app.store_halfvec_embeddings()
RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT store_halfvec_embeddings FROM hivesense_app.hivesense_app_status LIMIT 1 $$;

CREATE OR REPLACE FUNCTION hivesense_app.embedding_dims()
RETURNS int
LANGUAGE sql IMMUTABLE PARALLEL SAFE AS
$$ SELECT embedding_dimensionality FROM hivesense_app.hivesense_app_status LIMIT 1 $$;

CREATE OR REPLACE FUNCTION hivesense_app.distance_clause(param_pos int)
RETURNS text LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE AS
$$
DECLARE
    dim int := hivesense_app.embedding_dims();
BEGIN
    IF hivesense_app.store_halfvec_embeddings() THEN
        -- column already halfvec
        RETURN format('embedding <=> $%s::halfvec(%s)', param_pos, dim);
    ELSIF hivesense_app.use_halfvec_index() THEN
        RETURN format('embedding::halfvec(%1$s) <=> $%2$s::halfvec(%1$s)', dim, param_pos);
    ELSE
        RETURN format('embedding <=> $%s', param_pos);
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION hivesense_app.get_hnsw_index_name()
RETURNS text LANGUAGE plpgsql STABLE AS
$$
DECLARE
    use_reduced boolean := hivesense_app.use_reduced_embeddings();
    red_mode    text    := hivesense_app.reduction_mode();
    half        boolean := hivesense_app.use_halfvec_index();
    store       boolean := hivesense_app.store_halfvec_embeddings();
    tgt_table   text;
    tgt_col     text;
    idx_name    text;
BEGIN
    /* -----------------------------------------------------------
     * Decide which table/column we are indexing
     * ----------------------------------------------------------*/
    IF use_reduced AND red_mode = 'slice' THEN
        -- Matryoshka: expression index on main table
        tgt_table := 'hivesense_app.posts_vectors';
        tgt_col   := 'embedding';
    ELSIF use_reduced THEN
        -- PCA: index on reduced table
        tgt_table := 'hivesense_app.posts_vectors_reduced';
        tgt_col   := 'reduced_embedding';
    ELSE
        tgt_table := 'hivesense_app.posts_vectors';
        tgt_col   := 'embedding';
    END IF;

    /* -----------------------------------------------------------
     * Build index name and existence check
     * ----------------------------------------------------------*/
    RETURN format(
       '%s_%s_%s_hnsw',
       substring(tgt_table from '[^.]+$'),        -- strip schema
       tgt_col,
       CASE
         WHEN use_reduced AND red_mode = 'slice' THEN 'slice'
         WHEN store OR half THEN 'half'
         ELSE 'full'
       END
    );
END;
$$;

-- The CREATE INDEX statement for this configuration's HNSW index on
-- tgt_table(tgt_col), named idx_name. Shared by CREATE_HNSW_INDEX() and the
-- chain-rebase tooling (db/legacy_rebase.sql builds the same index on a
-- staging table before swapping it in).
CREATE OR REPLACE FUNCTION hivesense_app.hnsw_index_statement(idx_name text, tgt_table text, tgt_col text)
RETURNS text LANGUAGE plpgsql STABLE AS
$$
DECLARE
    use_reduced boolean := hivesense_app.use_reduced_embeddings();
    red_mode    text    := hivesense_app.reduction_mode();
    dim         int     := CASE WHEN use_reduced
                                THEN hivesense_app.reduced_dims()
                                ELSE hivesense_app.embedding_dims()
                           END;
    half        boolean := hivesense_app.use_halfvec_index();
    store       boolean := hivesense_app.store_halfvec_embeddings();
    m           int     := (SELECT hnsw_m              FROM hivesense_app.hivesense_app_status LIMIT 1);
    efc         int     := (SELECT hnsw_ef_construction FROM hivesense_app.hivesense_app_status LIMIT 1);
BEGIN
    IF use_reduced AND red_mode = 'slice' AND store THEN
        -- Matryoshka on halfvec column: subvector returns halfvec
        RETURN format(
          'CREATE INDEX %I ON %s USING hnsw ((public.subvector(%I, 1, %s)::public.halfvec(%s)) public.halfvec_cosine_ops) WITH (m=%s, ef_construction=%s)',
          idx_name, tgt_table, tgt_col, dim, dim, m, efc
        );
    ELSIF use_reduced AND red_mode = 'slice' THEN
        -- Matryoshka on vector column: subvector returns vector
        RETURN format(
          'CREATE INDEX %I ON %s USING hnsw ((public.subvector(%I, 1, %s)::public.vector(%s)) public.vector_cosine_ops) WITH (m=%s, ef_construction=%s)',
          idx_name, tgt_table, tgt_col, dim, dim, m, efc
        );
    ELSIF store THEN
        RETURN format(
          'CREATE INDEX %I ON %s USING hnsw (%I public.halfvec_cosine_ops) WITH (m=%s, ef_construction=%s)',
          idx_name, tgt_table, tgt_col, m, efc
        );
    ELSIF half THEN
        RETURN format(
          'CREATE INDEX %I ON %s USING hnsw ((%I::public.halfvec(%s)) public.halfvec_cosine_ops) WITH (m=%s, ef_construction=%s)',
          idx_name, tgt_table, tgt_col, dim, m, efc
        );
    ELSE
        RETURN format(
          'CREATE INDEX %I ON %s USING hnsw (%I public.vector_cosine_ops) WITH (m=%s, ef_construction=%s)',
          idx_name, tgt_table, tgt_col, m, efc
        );
    END IF;
END;
$$;

-- The memory pgvector's HNSW build needs to keep the graph of _rows vectors of
-- this configuration's index (hnsw_index_statement()) in maintenance_work_mem,
-- per element as pgvector (0.8) counts it: the element (128 bytes), its
-- neighbour-list pointers, a 2*m-entry layer-0 list (16 bytes per entry), on
-- average 1/(m-1) upper m-entry lists, and the indexed value (8-byte header).
CREATE OR REPLACE FUNCTION hivesense_app.hnsw_graph_bytes(_rows BIGINT)
RETURNS BIGINT LANGUAGE plpgsql STABLE AS
$$
DECLARE
    use_reduced boolean := hivesense_app.use_reduced_embeddings();
    red_mode    text    := hivesense_app.reduction_mode();
    dim         int     := CASE WHEN use_reduced
                                THEN hivesense_app.reduced_dims()
                                ELSE hivesense_app.embedding_dims()
                           END;
    half        boolean := hivesense_app.use_halfvec_index();
    store       boolean := hivesense_app.store_halfvec_embeddings();
    m           int     := (SELECT hnsw_m FROM hivesense_app.hivesense_app_status LIMIT 1);
    value_bytes int     := 8 + dim * CASE WHEN store OR (half AND NOT (use_reduced AND red_mode = 'slice'))
                                          THEN 2 ELSE 4 END;
    element_bytes numeric;
BEGIN
    element_bytes := 128
                   + 8 + 8.0 / (m - 1)
                   + 8 + 16 * 2 * m
                   + (8 + 16 * m)::numeric / (m - 1)
                   + (value_bytes + 7) / 8 * 8;
    RETURN CEIL(_rows * element_bytes)::BIGINT;
END;
$$;

CREATE OR REPLACE PROCEDURE CREATE_HNSW_INDEX()
LANGUAGE plpgsql
AS $$
DECLARE
    use_reduced boolean := hivesense_app.use_reduced_embeddings();
    red_mode    text    := hivesense_app.reduction_mode();
    idx_exists  boolean;
    tgt_table   text;
    tgt_col     text;
    idx_name    text;
BEGIN
    /* -----------------------------------------------------------
     * Decide which table/column we are indexing
     * ----------------------------------------------------------*/
    IF use_reduced AND red_mode = 'slice' THEN
        tgt_table := 'hivesense_app.posts_vectors';
        tgt_col   := 'embedding';
    ELSIF use_reduced THEN
        tgt_table := 'hivesense_app.posts_vectors_reduced';
        tgt_col   := 'reduced_embedding';
    ELSE
        tgt_table := 'hivesense_app.posts_vectors';
        tgt_col   := 'embedding';
    END IF;

    /* -----------------------------------------------------------
     * Get index name from shared function
     * ----------------------------------------------------------*/
    idx_name := hivesense_app.get_hnsw_index_name();

    SELECT EXISTS(
       SELECT 1
         FROM pg_class c
         JOIN pg_namespace n ON n.oid = c.relnamespace
        WHERE n.nspname = 'hivesense_app'
          AND c.relname  = idx_name
    ) INTO idx_exists;

    IF idx_exists THEN
        RETURN;
    END IF;

    EXECUTE hivesense_app.hnsw_index_statement(idx_name, tgt_table, tgt_col);
END;
$$;

-- The maintenance_work_mem an HNSW build over _rows vectors should SET: the
-- graph's estimate (hnsw_graph_bytes()) plus 10 %, when that is above the
-- current setting and within every limit: desired_maintenance_work_mem_gb, a
-- quarter of system memory and, with posix dynamic shared memory (where a
-- parallel build keeps its graph), 90 % of /dev/shm. Otherwise the current
-- setting. NOTICEs give the estimate, the limits and the choice.
DROP FUNCTION IF EXISTS hivesense_app.index_build_maintenance_work_mem();
CREATE OR REPLACE FUNCTION hivesense_app.index_build_maintenance_work_mem(_rows BIGINT)
RETURNS TEXT
LANGUAGE plpgsql VOLATILE
AS
$$
DECLARE
    __cap_bytes BIGINT := (SELECT desired_maintenance_work_mem_gb
                           FROM   hivesense_app.hivesense_app_status
                           LIMIT  1)::BIGINT * 1024 * 1024 * 1024;
    __current_maintenance_work_mem TEXT := CURRENT_SETTING('maintenance_work_mem');
    __current_bytes BIGINT := PG_SIZE_BYTES(__current_maintenance_work_mem);
    __graph_bytes BIGINT := hivesense_app.hnsw_graph_bytes(_rows);
    __wanted_bytes BIGINT;
    __memory_check_result TEXT;
    __system_memory_bytes BIGINT := 0;
    __shm_size_gb NUMERIC;
    __ram_limit_bytes BIGINT;
    __shm_limit_bytes BIGINT;
    __shm_limit TEXT;
BEGIN
    -- rounded up to whole MB, the unit it is set in
    __wanted_bytes := CEIL(__graph_bytes * 1.1 / (1024 * 1024))::BIGINT * 1024 * 1024;

    BEGIN
        -- Read /proc/meminfo to get total memory using SECURITY DEFINER wrapper
        SELECT SPLIT_PART(hivesense_app.read_proc_meminfo(), ' kB', 1) INTO __memory_check_result;
        SELECT SPLIT_PART(__memory_check_result, 'MemTotal:', 2) INTO __memory_check_result;
        __system_memory_bytes := TRIM(__memory_check_result)::BIGINT * 1024;
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'Could not determine system memory: %. Using conservative settings.', SQLERRM;
    END;
    __ram_limit_bytes := __system_memory_bytes / 4;

    IF CURRENT_SETTING('dynamic_shared_memory_type') = 'posix' THEN
        BEGIN
            __shm_size_gb := hivesense_app.get_shm_size_gb();
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'Error checking shared memory: %. Using conservative settings.', SQLERRM;
        END;
        __shm_limit_bytes := COALESCE(__shm_size_gb * 1024 * 1024 * 1024 * 0.9, 0)::BIGINT;
        __shm_limit := FORMAT('%s (90%% of /dev/shm, %s)', PG_SIZE_PRETTY(__shm_limit_bytes),
                              COALESCE(__shm_size_gb || ' GB', 'unknown'));
    ELSE
        __shm_limit := FORMAT('none (dynamic_shared_memory_type = %s)', CURRENT_SETTING('dynamic_shared_memory_type'));
    END IF;

    RAISE NOTICE 'HNSW graph of % vectors: estimated %, % with a 10%% margin. Limits: % (desired_maintenance_work_mem_gb), % (25%% of system memory, %), %',
                 _rows, PG_SIZE_PRETTY(__graph_bytes), PG_SIZE_PRETTY(__wanted_bytes),
                 PG_SIZE_PRETTY(__cap_bytes), PG_SIZE_PRETTY(__ram_limit_bytes),
                 PG_SIZE_PRETTY(__system_memory_bytes), __shm_limit;

    IF __wanted_bytes <= __current_bytes THEN
        RAISE NOTICE 'The graph fits the current maintenance_work_mem (%): keeping it', __current_maintenance_work_mem;
        RETURN __current_maintenance_work_mem;
    END IF;

    IF __wanted_bytes > __cap_bytes THEN
        RAISE NOTICE 'The graph needs more than desired_maintenance_work_mem_gb (%): keeping maintenance_work_mem %, the build will spill to disk',
                     PG_SIZE_PRETTY(__cap_bytes), __current_maintenance_work_mem;
    ELSIF __wanted_bytes > __ram_limit_bytes THEN
        RAISE NOTICE 'The graph needs more than 25%% of system memory (%): keeping maintenance_work_mem %, the build will spill to disk',
                     PG_SIZE_PRETTY(__ram_limit_bytes), __current_maintenance_work_mem;
    ELSIF __wanted_bytes > __shm_limit_bytes THEN
        RAISE NOTICE 'The graph needs more than 90%% of /dev/shm (%): keeping maintenance_work_mem %, the build will spill to disk; raise the HAF container''s shm_size to at least % for an in-memory build',
                     PG_SIZE_PRETTY(__shm_limit_bytes), __current_maintenance_work_mem,
                     PG_SIZE_PRETTY(CEIL(__wanted_bytes / 0.9)::BIGINT);
    ELSE
        RAISE NOTICE 'Setting maintenance_work_mem for the HNSW build to % (the graph''s estimate plus 10%%)',
                     __wanted_bytes / (1024 * 1024) || 'MB';
        RETURN __wanted_bytes / (1024 * 1024) || 'MB';
    END IF;
    RETURN __current_maintenance_work_mem;
END;
$$;

-- Why the build must not start yet on the way that waits for hivemind to be
-- live, or NULL once it may. The HNSW build is one statement that holds an xid
-- and its snapshot, and so the database's xmin horizon, for up to hours; run while
-- hivemind restores its indexes, finalizes its massive sync or catches up after
-- downtime, it keeps hivemind's vacuums from removing dead rows and stalls its
-- CREATE INDEX CONCURRENTLY steps. hivemind has finished its first finalization
-- once hive_state.last_completed_block_num leaves its seed value 1
-- (SEED_LAST_COMPLETED_BLOCK, hivemind's hive/db/schema.py), and is live once its
-- context is within 100 blocks of HAF's head.
CREATE OR REPLACE FUNCTION hivesense_app.hivemind_live_wait_reason()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS
$$
DECLARE
    __last_completed_block INT := (SELECT last_completed_block_num FROM hivemind_app.hive_state LIMIT 1);
    __hivemind_block INT := hive.app_get_current_block_num('hivemind_app');
    __head_block INT := (SELECT consistent_block FROM hafd.hive_state);
BEGIN
    IF COALESCE(__last_completed_block, 1) <= 1 THEN
        RETURN FORMAT('hivemind has not completed its first massive-sync finalization (hive_state.last_completed_block_num = %s)',
                      COALESCE(__last_completed_block::TEXT, 'no row'));
    END IF;
    IF __hivemind_block < __head_block - 100 THEN
        RETURN FORMAT('hivemind is at block %s, %s blocks behind HAF''s head block %s',
                      __hivemind_block, __head_block - __hivemind_block, __head_block);
    END IF;
    RETURN NULL;
END;
$$;

-- Why an early build (one that does not wait for hivemind to be live) must not
-- run now, or NULL while it may: only while hivemind is in its stage
-- MASSIVE_WITHOUT_INDEXES (hivemind's hive/indexer/hive_db/haf_functions.py).
-- There its indexes are dropped and it runs no CREATE INDEX, no finalization and
-- no vacuum but a rare boundary vacuum of hive_post_data; its index restore
-- starts in the next stage, MASSIVE_WITH_INDEXES. stop_early_index_build()
-- cancels an early build once this stops being NULL.
CREATE OR REPLACE FUNCTION hivesense_app.early_index_build_conflict()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS
$$
DECLARE
    __stage TEXT := hive.get_current_stage_name('hivemind_app');
BEGIN
    IF __stage IS DISTINCT FROM 'MASSIVE_WITHOUT_INDEXES' THEN
        RETURN FORMAT('hivemind is in stage %s, not MASSIVE_WITHOUT_INDEXES', COALESCE(__stage, 'unknown'));
    END IF;
    RETURN NULL;
END;
$$;

-- Why an early build must not start now, or NULL once it may: outside
-- early_index_build_conflict()'s window, or while hivesense is more than
-- hnsw_early_build_blocks (0 = never build early) behind the chain's estimated
-- head block, hive.get_estimated_hive_head_block(), or while HAF has no
-- consistent block to estimate it from. Every vector stored after the build goes
-- into the built index one row at a time, several times slower per vector than
-- the build (README.md, Index), so the build should wait until most of the
-- vectors are in. The distance is measured to where the massive sync ends, not
-- to HAF's consistent_block: during a replay that trails just ahead of the apps,
-- so every block would be within the window. hivemind's own stage choice
-- (hive.analyze_stages) measures against the same estimate. Replaying an old
-- block log makes the estimate overshoot the replay's end, so the early build
-- then never fires and the index is built once hivemind is live, as without it.
CREATE OR REPLACE FUNCTION hivesense_app.early_index_build_wait_reason()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS
$$
DECLARE
    __max_distance INT := (SELECT hnsw_early_build_blocks FROM hivesense_app.hivesense_app_status LIMIT 1);
    __block INT := hive.app_get_current_block_num('hivesense_app');
    __target_block INT := hive.get_estimated_hive_head_block();
    __conflict TEXT;
BEGIN
    IF COALESCE(__max_distance, 0) <= 0 THEN
        RETURN 'early builds are off (hnsw_early_build_blocks = 0)';
    END IF;
    __conflict := hivesense_app.early_index_build_conflict();
    IF __conflict IS NOT NULL THEN
        RETURN __conflict;
    END IF;
    IF __target_block IS NULL THEN
        RETURN 'HAF has no consistent block to estimate the head block from';
    END IF;
    IF __block < __target_block - __max_distance THEN
        RETURN FORMAT('hivesense is at block %s, %s blocks behind the estimated head block %s (hnsw_early_build_blocks = %s)',
                      __block, __target_block - __block, __target_block, __max_distance);
    END IF;
    RETURN NULL;
END;
$$;

-- Whether the HNSW index is missing and an early build may start now, which a
-- client checks cheaply before calling ENSURE_INDEXES_ARE_CREATED() early.
CREATE OR REPLACE FUNCTION hivesense_app.early_index_build_due()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS
$$
    SELECT TO_REGCLASS(FORMAT('hivesense_app.%I', hivesense_app.get_hnsw_index_name())) IS NULL
       AND hivesense_app.early_index_build_wait_reason() IS NULL
$$;

-- Why an index build must not start yet, or NULL once it may: once hivemind is
-- live (hivemind_live_wait_reason()), or earlier inside the early window
-- (early_index_build_wait_reason()).
CREATE OR REPLACE FUNCTION hivesense_app.index_build_wait_reason()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS
$$
DECLARE
    __live_reason TEXT := hivesense_app.hivemind_live_wait_reason();
    __early_reason TEXT;
BEGIN
    IF __live_reason IS NULL THEN
        RETURN NULL;
    END IF;
    __early_reason := hivesense_app.early_index_build_wait_reason();
    IF __early_reason IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN FORMAT('%s; no early build: %s', __live_reason, __early_reason);
END;
$$;

-- application_name of the session while it runs an early build, which is how
-- stop_early_index_build() finds it. A build retrying with its fallback
-- settings (ENSURE_INDEXES_ARE_CREATED()) runs under it with a suffix.
CREATE OR REPLACE FUNCTION hivesense_app.early_index_build_application_name()
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS
$$
    SELECT 'hivesense_app early HNSW build'
$$;

-- application_name of the session while it runs a build that is not early.
CREATE OR REPLACE FUNCTION hivesense_app.index_build_application_name()
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
AS
$$
    SELECT 'hivesense_app HNSW build'
$$;

-- Cancels a running early build once early_index_build_conflict() reports a
-- reason (hivemind has left MASSIVE_WITHOUT_INDEXES) and returns what it did, or
-- NULL when there was nothing to cancel. A client polls it on a connection of its
-- own while ENSURE_INDEXES_ARE_CREATED() runs, since the build's own session is
-- busy in its single CREATE INDEX. The cancelled procedure then waits for
-- hivemind to be live and builds there.
CREATE OR REPLACE FUNCTION hivesense_app.stop_early_index_build()
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
AS
$$
DECLARE
    __conflict TEXT;
    __pid INT;
BEGIN
    SELECT pid INTO __pid
      FROM pg_stat_activity
     WHERE datname = current_database()
       AND backend_type = 'client backend'
       AND STARTS_WITH(application_name, hivesense_app.early_index_build_application_name())
     LIMIT 1;
    IF __pid IS NULL THEN
        RETURN NULL;
    END IF;
    __conflict := hivesense_app.early_index_build_conflict();
    IF __conflict IS NULL THEN
        RETURN NULL;
    END IF;
    IF NOT pg_cancel_backend(__pid) THEN
        RETURN NULL;
    END IF;
    RETURN FORMAT('cancelled the early HNSW build (pid %s): %s', __pid, __conflict);
END;
$$;

-- The block up to which hivemind's data is committed: during its massive sync
-- hivemind's context position runs ahead of the flushed data by one batch, which
-- hivemind_app.completed_block_num() (hivemind, haf#341) accounts for where it exists.
CREATE OR REPLACE FUNCTION hivesense_app.hivemind_committed_block()
RETURNS INT
LANGUAGE plpgsql
STABLE
AS
$$
BEGIN
    IF TO_REGPROCEDURE('hivemind_app.completed_block_num()') IS NOT NULL THEN
        RETURN hivemind_app.completed_block_num();
    END IF;
    RETURN hive.app_get_current_block_num('hivemind_app');
END;
$$;

-- Whether hivemind has not yet committed its first massive-sync finalization:
-- hive_state.last_completed_block_num still holds its seed value 1
-- (SEED_LAST_COMPLETED_BLOCK, hivemind's hive/db/schema.py).
CREATE OR REPLACE FUNCTION hivesense_app.hivemind_finalization_pending()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS
$$
    SELECT COALESCE((SELECT last_completed_block_num FROM hivemind_app.hive_state LIMIT 1), 1) <= 1
$$;

-- HAF's sync state (hive.get_sync_state(): REINDEX while hived replays, LIVE
-- once the replay has reached its head), or NULL on a HAF without it.
CREATE OR REPLACE FUNCTION hivesense_app.haf_sync_state()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS
$$
BEGIN
    IF TO_REGPROCEDURE('hive.get_sync_state()') IS NULL THEN
        RETURN NULL;
    END IF;
    RETURN hive.get_sync_state()::TEXT;
END;
$$;

-- Why the end-of-sync HNSW build must not start for a hivesense that has
-- processed every block up to _block, or NULL once it may: hivesense must have
-- caught up with hivemind's committed head (hivemind_committed_block()), and
-- then either hivemind is live (hivemind_live_wait_reason()), or HAF is in its
-- index phase and hivemind has every block HAF has. HAF's index phase is its
-- sync state LIVE (the replay has reached its head) while the instance is not
-- ready (hive.is_instance_ready(): HAF restores the indexes it dropped for the
-- replay); no new block reaches any app until it ends. Not ready alone also
-- holds for the whole replay, during which hivemind still syncs and often
-- catches up with the replaying hived: the build's CREATE INDEX would then block
-- the syncer's inserts for its whole run, and every later insert would update
-- the index. hivemind's committed block equal to HAF's last block
-- (hive.app_get_irreversible_block()) means it has consumed every block HAF
-- has, so the vectors are complete up to the block hivemind goes live from,
-- whether its finalization is pending or done: hivesense embeds hive_posts.id,
-- root_id, block_num_created, block_num and counter_deleted and
-- hive_post_data.title and body (posts_in_range(), prepare_post_chunks()), and
-- the finalization (votes, children, muted flags, notifications, indexes) writes
-- none of them. hivemind's context stage cannot tell this window: HAF computes
-- it against an estimated head that keeps advancing with the wall clock while
-- no block arrives, so it stays MASSIVE_WITHOUT_INDEXES until HAF is live. Not
-- with HAF live and hivemind behind it: hivemind then catches up, which the
-- build's snapshot would slow. This build is not an early one:
-- stop_early_index_build() leaves it alone, and ENSURE_INDEXES_ARE_CREATED()
-- holds it back while hivemind finalizes or owes its hive_posts compaction
-- (hivemind_post_sync_wait_reason()).
CREATE OR REPLACE FUNCTION hivesense_app.caught_up_index_build_wait_reason(_block INT)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS
$$
DECLARE
    __hivemind_head INT := hivesense_app.hivemind_committed_block();
    __haf_last_block INT;
    __sync_state TEXT;
BEGIN
    IF _block < __hivemind_head THEN
        RETURN FORMAT('hivesense is at block %s, %s blocks behind hivemind''s committed head %s',
                      _block, __hivemind_head - _block, __hivemind_head);
    END IF;
    IF hivesense_app.hivemind_live_wait_reason() IS NULL THEN
        RETURN NULL;
    END IF;
    IF hive.is_instance_ready() THEN
        RETURN FORMAT('HAF is live and hivemind is not: %s', hivesense_app.hivemind_live_wait_reason());
    END IF;
    __sync_state := hivesense_app.haf_sync_state();
    IF __sync_state IS DISTINCT FROM 'LIVE' THEN
        RETURN FORMAT('HAF is not in its index phase: its sync state is %s, hived still replays',
                      COALESCE(__sync_state, 'unknown'));
    END IF;
    __haf_last_block := hive.app_get_irreversible_block();
    IF __hivemind_head IS DISTINCT FROM __haf_last_block THEN
        RETURN FORMAT('hivemind''s committed block %s is not HAF''s last block %s, hivemind still syncs',
                      __hivemind_head, COALESCE(__haf_last_block::TEXT, 'unknown'));
    END IF;
    RETURN NULL;
END;
$$;

-- Which of caught_up_index_build_wait_reason()'s conditions holds and the
-- values it reads, for the log of a client that starts the build.
CREATE OR REPLACE FUNCTION hivesense_app.caught_up_index_build_condition()
RETURNS TEXT
LANGUAGE sql
STABLE
AS
$$
    SELECT FORMAT('%s (hivemind''s committed block %s, HAF''s last block %s, HAF ready %s, HAF sync state %s)',
                  CASE WHEN hivesense_app.hivemind_live_wait_reason() IS NULL THEN 'hivemind is live'
                       WHEN hivesense_app.hivemind_finalization_pending()
                            THEN 'HAF restores its indexes and hivemind, at HAF''s last block, finalizes its massive sync'
                       ELSE 'HAF restores its indexes and hivemind, at HAF''s last block, has finalized its massive sync' END,
                  hivesense_app.hivemind_committed_block(), hive.app_get_irreversible_block(),
                  hive.is_instance_ready()::TEXT, COALESCE(hivesense_app.haf_sync_state(), 'unknown'))
$$;

-- Whether the HNSW index is missing and the end-of-sync build may start for a
-- hivesense that has processed every block up to _block, which a client checks
-- cheaply before calling ENSURE_INDEXES_ARE_CREATED(_block).
CREATE OR REPLACE FUNCTION hivesense_app.caught_up_index_build_due(_block INT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS
$$
    SELECT TO_REGCLASS(FORMAT('hivesense_app.%I', hivesense_app.get_hnsw_index_name())) IS NULL
       AND hivesense_app.caught_up_index_build_wait_reason(_block) IS NULL
$$;

-- hivesense_app's finalizing flag in HAF (hive.app_set_finalizing()): while it
-- is set, hived starts no CREATE INDEX CONCURRENTLY of an index registered with
-- hive.register_index_dependency (for up to its psql-index-build-max-deferral),
-- so none starts under the HNSW build. hivesense's context has no loop stage, so
-- hive.finalizing_contexts() lists it only through this flag. Writes only a
-- change; does nothing on a HAF without the flag, nor without a hivesense_app
-- context (hive.app_set_finalizing() raises for a missing one).
CREATE OR REPLACE FUNCTION hivesense_app.set_index_build_finalizing(_finalizing BOOLEAN)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
AS
$$
DECLARE
    __finalizing BOOLEAN;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc AS p JOIN pg_namespace AS n ON n.oid = p.pronamespace
         WHERE n.nspname = 'hive' AND p.proname = 'app_set_finalizing'
    ) THEN
        RETURN;
    END IF;
    SELECT is_finalizing INTO __finalizing FROM hafd.contexts WHERE name = 'hivesense_app';
    IF NOT FOUND THEN
        RETURN;
    END IF;
    IF __finalizing IS DISTINCT FROM _finalizing THEN
        PERFORM hive.app_set_finalizing('{hivesense_app}', _finalizing);
    END IF;
END;
$$;

-- The table the HNSW index is built on (CREATE_HNSW_INDEX()).
CREATE OR REPLACE FUNCTION hivesense_app.hnsw_index_table()
RETURNS REGCLASS
LANGUAGE plpgsql
STABLE
AS
$$
BEGIN
    IF hivesense_app.use_reduced_embeddings() AND hivesense_app.reduction_mode() <> 'slice' THEN
        RETURN 'hivesense_app.posts_vectors_reduced'::REGCLASS;
    END IF;
    RETURN 'hivesense_app.posts_vectors'::REGCLASS;
END;
$$;

-- The parallel workers an HNSW build requests (the max_parallel_maintenance_workers
-- ENSURE_INDEXES_ARE_CREATED() sets): max_parallel_workers up to 32, and at most
-- hnsw_early_build_workers when _capped.
CREATE OR REPLACE FUNCTION hivesense_app.index_build_workers(_capped BOOLEAN)
RETURNS INT
LANGUAGE sql
STABLE
AS
$$
    SELECT LEAST(32, CURRENT_SETTING('max_parallel_workers')::INT,
                 CASE WHEN _capped THEN s.hnsw_early_build_workers END)
      FROM hivesense_app.hivesense_app_status AS s
     LIMIT 1
$$;

-- The fewest parallel workers an HNSW build must find free before it starts and
-- must launch once it runs: hnsw_min_build_workers, capped at what the build
-- requests (index_build_workers()), so that a smaller pool or a lower
-- hnsw_early_build_workers does not hold it back for good; 0 for a table below
-- min_parallel_table_scan_size, which pgvector builds without workers
-- (PostgreSQL's plan_create_index_workers() plans none for it).
CREATE OR REPLACE FUNCTION hivesense_app.index_build_min_workers(_capped BOOLEAN)
RETURNS INT
LANGUAGE sql
STABLE
AS
$$
    SELECT CASE WHEN PG_RELATION_SIZE(hivesense_app.hnsw_index_table())
                     < PG_SIZE_BYTES(CURRENT_SETTING('min_parallel_table_scan_size')) THEN 0
                ELSE GREATEST(LEAST(s.hnsw_min_build_workers, hivesense_app.index_build_workers(_capped)), 0) END
      FROM hivesense_app.hivesense_app_status AS s
     LIMIT 1
$$;

-- Why the HNSW build must not start on this host yet, or NULL once it may: not
-- while another session runs a plain CREATE INDEX or REINDEX (HAF restoring its
-- indexes, an application's finalization: together they take the parallel
-- workers and the memory the graph needs), nor while one runs a CREATE INDEX
-- CONCURRENTLY (the build's snapshot would hold it at its wait phases for the
-- whole build; while hivesense is finalizing, set_index_build_finalizing(),
-- hived starts no new one of a registered index, so this waits for at most the
-- ones already running), nor while fewer than _min_workers parallel workers
-- are free (max_parallel_workers less those running): PostgreSQL allots a
-- build its workers only at its launch.
CREATE OR REPLACE FUNCTION hivesense_app.index_build_contention(_min_workers INT)
RETURNS TEXT
LANGUAGE plpgsql
STABLE
AS
$$
DECLARE
    __reasons TEXT[] := '{}';
    __builds RECORD;
    __max_workers INT := CURRENT_SETTING('max_parallel_workers')::INT;
    __free_workers INT := __max_workers - hivesense_app.running_parallel_workers();
BEGIN
    FOR __builds IN
        SELECT COALESCE(b.command LIKE '%CONCURRENTLY', FALSE) AS concurrent, COUNT(*) AS builds,
               STRING_AGG(DISTINCT b.relation, ', ') AS relations
          FROM hivesense_app.other_index_builds() AS b
         GROUP BY 1
         ORDER BY 1
    LOOP
        __reasons := __reasons || FORMAT(CASE WHEN __builds.concurrent THEN '%s CREATE INDEX CONCURRENTLY running (%s)'
                                              ELSE '%s other index builds running (%s)' END,
                                         __builds.builds, __builds.relations);
    END LOOP;
    IF __free_workers < _min_workers THEN
        __reasons := __reasons || FORMAT('%s of %s parallel workers free (need %s)',
                                         GREATEST(__free_workers, 0), __max_workers, _min_workers);
    END IF;
    RETURN NULLIF(ARRAY_TO_STRING(__reasons, '; '), '');
END;
$$;

-- Whether hivemind owes its hive_posts compaction: hivemind sets
-- hive_state.hive_posts_compaction_owed with its first finalization marker and
-- clears it once the VACUUM (FULL) of hive_posts after it went live ran, which
-- waits for every older snapshot first (up to its --compaction-horizon-wait)
-- and, given up, leaves the flag set until hivemind starts again. FALSE on a
-- hivemind without the column.
CREATE OR REPLACE FUNCTION hivesense_app.hivemind_compaction_owed()
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
AS
$$
DECLARE
    __owed BOOLEAN;
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
         WHERE table_schema = 'hivemind_app' AND table_name = 'hive_state'
           AND column_name = 'hive_posts_compaction_owed'
    ) THEN
        RETURN FALSE;
    END IF;
    EXECUTE 'SELECT hive_posts_compaction_owed FROM hivemind_app.hive_state LIMIT 1' INTO __owed;
    RETURN COALESCE(__owed, FALSE);
END;
$$;

-- Why a build that is not early must not start yet for hivemind's own work
-- after its massive sync, or NULL once it may: not while hivemind's
-- finalization is pending with hivemind not live (its CREATE INDEX steps, with
-- other work between them, need the workers and memory the graph would take),
-- nor while hivemind owes its hive_posts compaction
-- (hivemind_compaction_owed()): the build's snapshot would hold the compaction
-- for the whole build or make hivemind give it up. With hivemind live the
-- compaction wait lasts at most hnsw_compaction_wait_minutes from when this
-- first saw hivemind live (hivesense_app_status.hivemind_live_since, cleared
-- whenever hivemind is seen not live), since a compaction hivemind gave up
-- stays owed until hivemind starts again; past it, it logs once that it gave up
-- (hivemind_compaction_wait_given_up) and returns NULL. An early build runs
-- during hivemind's massive sync, with its finalization pending by definition,
-- and is cancelled when hivemind leaves it (stop_early_index_build()), so it
-- does not wait for this.
CREATE OR REPLACE FUNCTION hivesense_app.hivemind_post_sync_wait_reason()
RETURNS TEXT
LANGUAGE plpgsql
VOLATILE
AS
$$
DECLARE
    __live BOOLEAN := hivesense_app.hivemind_live_wait_reason() IS NULL;
    __status RECORD;
BEGIN
    IF __live THEN
        UPDATE hivesense_app.hivesense_app_status
           SET hivemind_live_since = CLOCK_TIMESTAMP()
         WHERE hivemind_live_since IS NULL;
    ELSE
        UPDATE hivesense_app.hivesense_app_status
           SET hivemind_live_since = NULL, hivemind_compaction_wait_given_up = FALSE
         WHERE hivemind_live_since IS NOT NULL OR hivemind_compaction_wait_given_up;
        IF hivesense_app.hivemind_finalization_pending() THEN
            RETURN 'hivemind finalizes its massive sync (hive_state.last_completed_block_num = 1): '
                   || 'its index builds need the parallel workers and memory the graph would take';
        END IF;
    END IF;
    IF NOT hivesense_app.hivemind_compaction_owed() THEN
        RETURN NULL;
    END IF;
    IF NOT __live THEN
        RETURN 'hivemind owes its hive_posts compaction (hive_state.hive_posts_compaction_owed), '
               || 'which it runs once live and only with no older snapshot open';
    END IF;
    SELECT s.hivemind_live_since, s.hnsw_compaction_wait_minutes, s.hivemind_compaction_wait_given_up
      INTO __status
      FROM hivesense_app.hivesense_app_status AS s
     LIMIT 1;
    IF __status.hivemind_compaction_wait_given_up THEN
        RETURN NULL;
    END IF;
    IF CLOCK_TIMESTAMP() < __status.hivemind_live_since + MAKE_INTERVAL(mins => __status.hnsw_compaction_wait_minutes) THEN
        RETURN FORMAT('hivemind, live since %s, has not compacted hive_posts yet (hive_state.hive_posts_compaction_owed); '
                      'waiting for it until %s minutes after it went live (hnsw_compaction_wait_minutes)',
                      DATE_TRUNC('second', __status.hivemind_live_since), __status.hnsw_compaction_wait_minutes);
    END IF;
    UPDATE hivesense_app.hivesense_app_status SET hivemind_compaction_wait_given_up = TRUE;
    RAISE NOTICE 'Gave up waiting for hivemind''s hive_posts compaction: still owed % after hivemind went live at % '
                 '(hnsw_compaction_wait_minutes = %), so hivemind gave it up or does not run it until its next start; '
                 'building the HNSW index anyway',
                 DATE_TRUNC('second', CLOCK_TIMESTAMP() - __status.hivemind_live_since),
                 DATE_TRUNC('second', __status.hivemind_live_since), __status.hnsw_compaction_wait_minutes;
    RETURN NULL;
END;
$$;

-- hivesense's running HNSW build once its CREATE INDEX builds (past its lock
-- wait): its pid, and when its transaction started, which tells a rebuild by the
-- same session apart. No row otherwise, nor for a build retrying with its
-- fallback settings, which run with fewer workers on purpose.
CREATE OR REPLACE FUNCTION hivesense_app.building_index_build()
RETURNS TABLE (pid INT, started TIMESTAMPTZ)
LANGUAGE sql
STABLE
AS
$$
    SELECT a.pid, a.xact_start
      FROM pg_stat_activity AS a
      JOIN pg_stat_progress_create_index AS p ON p.pid = a.pid
     WHERE a.datname = current_database()
       AND a.backend_type = 'client backend'
       AND a.application_name IN (hivesense_app.early_index_build_application_name(),
                                  hivesense_app.index_build_application_name())
       AND p.phase LIKE 'building index%'
     LIMIT 1
$$;

-- Counts the parallel workers the HNSW build of session _pid
-- (building_index_build()) launched and cancels the build when that is fewer
-- than index_build_min_workers(): PostgreSQL allots workers only at launch, so
-- a build short of them stays so for its whole run. ENSURE_INDEXES_ARE_CREATED()
-- then waits until enough are free and builds again. Returns whether it
-- cancelled and what it found, or no message once the build is over.
CREATE OR REPLACE FUNCTION hivesense_app.verify_index_build_workers(_pid INT, OUT cancelled BOOLEAN, OUT message TEXT)
LANGUAGE plpgsql
VOLATILE
AS
$$
DECLARE
    __launched INT := hivesense_app.running_parallel_workers(_pid);
    __early BOOLEAN := (SELECT a.application_name = hivesense_app.early_index_build_application_name()
                          FROM pg_stat_activity AS a WHERE a.pid = _pid);
    __needed INT;
BEGIN
    cancelled := FALSE;
    IF NOT EXISTS (SELECT 1 FROM hivesense_app.building_index_build() AS b WHERE b.pid = _pid) THEN
        RETURN;
    END IF;
    __needed := hivesense_app.index_build_min_workers(COALESCE(__early, FALSE));
    IF __launched >= __needed THEN
        message := FORMAT('The HNSW build (pid %s) launched %s parallel workers (at least %s needed)',
                          _pid, __launched, __needed);
        RETURN;
    END IF;
    cancelled := pg_cancel_backend(_pid);
    message := FORMAT('%s the HNSW build (pid %s): it launched %s parallel workers, fewer than the %s it needs '
                      '(hnsw_min_build_workers); it builds again once enough are free',
                      CASE WHEN cancelled THEN 'Cancelled' ELSE 'Could not cancel' END, _pid, __launched, __needed);
END;
$$;

-- Builds the HNSW index unless it exists, once index_build_wait_reason() lets
-- it. An early build (before hivemind is live) shares the host with hivemind's
-- massive sync and hived's replay, so it uses at most hnsw_early_build_workers
-- parallel workers, and it runs under early_index_build_application_name() for
-- stop_early_index_build() to cancel once hivemind leaves the early window; a
-- cancelled early build waits for hivemind to be live and builds again. An
-- early build also needs the session's client_connection_check_interval above
-- 0 when the CALL starts (PostgreSQL arms that check per top-level statement, so
-- setting it in here would not cover this CALL): it then ends within that
-- interval of its client going away, rather than running on, horizon pinned,
-- into hivemind's index restore. Without it the procedure waits for hivemind to
-- be live, as after a cancel. Commits between its steps, so it must be called outside an explicit transaction block
-- (autocommit, or from a procedure itself called that way): the build then runs
-- in a transaction of its own.
-- Given _caught_up_block, the block hivesense has processed every block up to,
-- it builds no early index but the end-of-sync one, as soon as
-- caught_up_index_build_wait_reason(_caught_up_block) or hivemind's being live
-- lets it, with every parallel worker; that too only with the client check
-- armed.
-- Once a build that is not early may start so, it waits on as long as
-- hivemind_post_sync_wait_reason() names hivemind's finalization or its owed
-- hive_posts compaction. Once a build may start so, it sets hivesense's finalizing flag
-- (set_index_build_finalizing()) and waits on as long as
-- index_build_contention() names other index builds or too few free parallel
-- workers (index_build_min_workers()). Given _caught_up_block, it sets the flag
-- as soon as it starts waiting and holds it through every wait reason. It
-- clears the flag once the build ends, however it ends, and, without
-- _caught_up_block, while it waits for another reason. A cancelled build
-- (by stop_early_index_build(), verify_index_build_workers() or an operator)
-- is not an error: it waits again and rebuilds, after an early build cancelled
-- for leaving the early window only once hivemind is live.
DROP PROCEDURE IF EXISTS ENSURE_INDEXES_ARE_CREATED();
CREATE OR REPLACE PROCEDURE ENSURE_INDEXES_ARE_CREATED(_caught_up_block INT DEFAULT NULL)
LANGUAGE plpgsql
AS
$$
DECLARE
    __wait_reason TEXT;
    __wait_started TIMESTAMPTZ;
    __last_wait_notice TIMESTAMPTZ;
    __before_live BOOLEAN;
    __early BOOLEAN;
    __early_cancelled BOOLEAN := FALSE;
    __caught_up_reason TEXT;
    __min_workers INT;
    __error_state TEXT;
    __error_message TEXT;
    __error_detail TEXT;
    __client_check_armed BOOLEAN := COALESCE(
        (SELECT setting::INT > 0 FROM pg_settings WHERE name = 'client_connection_check_interval'), FALSE);
    __built BOOLEAN := FALSE;
    __application_name TEXT := CURRENT_SETTING('application_name');
    __max_parallel_workers INT;
    __max_parallel_maintenance_workers INT;
    __original_maintenance_workers INT;
    __new_maintenance_work_mem TEXT;
    __current_maintenance_work_mem TEXT;
    __original_maintenance_work_mem TEXT;
    __start_time TIMESTAMPTZ;
    __end_time TIMESTAMPTZ;
    __duration INTERVAL;
    __index_name TEXT;
    __index_exists BOOLEAN;
    __table_size BIGINT;
    __row_count BIGINT;
    __index_size BIGINT;
    __creation_rate NUMERIC;
    __creation_time_info TEXT;
    __vector_dimensions INT := CASE
          WHEN hivesense_app.use_reduced_embeddings()
               THEN hivesense_app.reduced_dims()
          ELSE hivesense_app.embedding_dims()
         END;  -- for slice mode, reduced_dims is the index dimension
BEGIN
    -- Check if index already exists
    SELECT hivesense_app.get_hnsw_index_name() INTO __index_name;
    SELECT EXISTS (
        SELECT 1 FROM pg_indexes 
        WHERE indexname = __index_name
    ) INTO __index_exists;
    
    IF __index_exists THEN
        -- this function is called by the sync script on every block during livesync.  We don't want to 
        -- spam the logs with this message, so it's commented out for now
        -- -- If index exists, get its size and report
        -- SELECT PG_SIZE_PRETTY(PG_RELATION_SIZE(oid)) 
        -- FROM pg_class 
        -- WHERE relname = __index_name
        -- INTO __creation_time_info;
        -- 
        -- RAISE NOTICE 'HNSW index already exists (size: %). Skipping creation.', __creation_time_info;
        RETURN;
    END IF;

    LOOP
        -- Each wait step commits, so no transaction (or snapshot) outlives one poll.
        __wait_started := NULL;
        __last_wait_notice := NULL;
        LOOP
            IF _caught_up_block IS NOT NULL THEN
                __wait_reason := hivesense_app.hivemind_live_wait_reason();
                IF __wait_reason IS NOT NULL THEN
                    __caught_up_reason := hivesense_app.caught_up_index_build_wait_reason(_caught_up_block);
                    IF __caught_up_reason IS NOT NULL THEN
                        __wait_reason := FORMAT('%s; no end-of-sync build: %s', __wait_reason, __caught_up_reason);
                    ELSIF __client_check_armed THEN
                        __wait_reason := NULL;
                    ELSE
                        __wait_reason := __wait_reason || '; no end-of-sync build: client_connection_check_interval was 0 when this CALL started,'
                                         || ' so the build would outlive a lost client';
                    END IF;
                END IF;
            ELSIF __early_cancelled THEN
                __wait_reason := hivesense_app.hivemind_live_wait_reason();
            ELSIF NOT __client_check_armed THEN
                __wait_reason := hivesense_app.hivemind_live_wait_reason();
                IF __wait_reason IS NOT NULL AND hivesense_app.early_index_build_wait_reason() IS NULL THEN
                    __wait_reason := __wait_reason || '; no early build: client_connection_check_interval was 0 when this CALL started,'
                                     || ' so the build would outlive a lost client';
                END IF;
            ELSE
                __wait_reason := hivesense_app.index_build_wait_reason();
            END IF;
            IF __wait_reason IS NULL THEN
                __before_live := hivesense_app.hivemind_live_wait_reason() IS NOT NULL;
                __early := __before_live AND _caught_up_block IS NULL;
                IF NOT __early THEN
                    __wait_reason := hivesense_app.hivemind_post_sync_wait_reason();
                END IF;
            END IF;
            IF __wait_reason IS NULL OR _caught_up_block IS NOT NULL THEN
                -- committed before looking for running builds: hived starts no
                -- registered CREATE INDEX CONCURRENTLY after the look. An
                -- end-of-sync build holds it through every wait, so that none
                -- starts beside hivemind's compaction or ahead of the build.
                PERFORM hivesense_app.set_index_build_finalizing(TRUE);
                COMMIT;
            ELSE
                PERFORM hivesense_app.set_index_build_finalizing(FALSE);
            END IF;
            IF __wait_reason IS NULL THEN
                __min_workers := hivesense_app.index_build_min_workers(__early);
                __wait_reason := hivesense_app.index_build_contention(__min_workers);
            END IF;
            EXIT WHEN __wait_reason IS NULL;
            IF __wait_started IS NULL THEN
                __wait_started := CLOCK_TIMESTAMP();
            END IF;
            IF __last_wait_notice IS NULL OR CLOCK_TIMESTAMP() - __last_wait_notice >= INTERVAL '5 minutes' THEN
                RAISE NOTICE 'Waiting to build the HNSW index (for %): %',
                             DATE_TRUNC('second', CLOCK_TIMESTAMP() - __wait_started), __wait_reason;
                __last_wait_notice := CLOCK_TIMESTAMP();
            END IF;
            COMMIT;
            PERFORM PG_SLEEP(10);
        END LOOP;
        IF __before_live AND NOT __early THEN
            RAISE NOTICE 'hivesense (its sync at block %) has caught up with hivemind''s committed head, and %: building the HNSW index before hivemind is live, with every parallel worker, after waiting %',
                         _caught_up_block, hivesense_app.caught_up_index_build_condition(),
                         COALESCE(DATE_TRUNC('second', CLOCK_TIMESTAMP() - __wait_started), INTERVAL '0');
        ELSIF __early THEN
            RAISE NOTICE 'hivemind syncs without indexes and hivesense, at block %, is within hnsw_early_build_blocks of the estimated head block % (HAF''s block %): building the HNSW index early, after waiting %',
                         hive.app_get_current_block_num('hivesense_app'), hive.get_estimated_hive_head_block(),
                         (SELECT consistent_block FROM hafd.hive_state),
                         COALESCE(DATE_TRUNC('second', CLOCK_TIMESTAMP() - __wait_started), INTERVAL '0');
        ELSIF __wait_started IS NOT NULL THEN
            RAISE NOTICE 'hivemind is live: building the HNSW index after waiting %',
                         DATE_TRUNC('second', CLOCK_TIMESTAMP() - __wait_started);
        END IF;

        -- Get table size and row count before index creation (use correct table based on configuration)
        IF hivesense_app.use_reduced_embeddings()
           AND hivesense_app.reduction_mode() <> 'slice' THEN
            SELECT
                PG_RELATION_SIZE('hivesense_app.posts_vectors_reduced') AS table_size,
                COUNT(*) AS row_count
            FROM hivesense_app.posts_vectors_reduced
            INTO __table_size, __row_count;
        ELSE
            SELECT
                PG_RELATION_SIZE('hivesense_app.posts_vectors') AS table_size,
                COUNT(*) AS row_count
            FROM hivesense_app.posts_vectors
            INTO __table_size, __row_count;
        END IF;

        -- Get current parallel workers and maintenance work mem settings
        BEGIN
            -- Get available worker settings
            SELECT CURRENT_SETTING('max_parallel_workers')::INT INTO __max_parallel_workers;
            SELECT CURRENT_SETTING('maintenance_work_mem') INTO __current_maintenance_work_mem;

            -- Get current maintenance workers setting (this is what actually controls index creation)
            SELECT COALESCE(CURRENT_SETTING('max_parallel_maintenance_workers', true)::INT, 2) INTO __original_maintenance_workers;

            -- Store the original maintenance_work_mem value to restore later (the
            -- first pass's: a pass after a cancelled early build sees ours)
            __original_maintenance_work_mem := COALESCE(__original_maintenance_work_mem, __current_maintenance_work_mem);

            __max_parallel_maintenance_workers := hivesense_app.index_build_workers(__early);

            __new_maintenance_work_mem := hivesense_app.index_build_maintenance_work_mem(__row_count);

            -- Set maintenance_work_mem based on memory check
            EXECUTE FORMAT('SET maintenance_work_mem TO %L', __new_maintenance_work_mem);

            -- Set the appropriate parameter for controlling parallelism in index creation
            EXECUTE format('SET max_parallel_maintenance_workers TO %s', __max_parallel_maintenance_workers);

            -- Log the settings being used
            RAISE NOTICE 'Setting maintenance_work_mem to % (was: %)', __new_maintenance_work_mem, __original_maintenance_work_mem;
            RAISE NOTICE 'Setting max_parallel_maintenance_workers to % (was: %)%',
                        __max_parallel_maintenance_workers, __original_maintenance_workers,
                        CASE WHEN __early THEN ', at most hnsw_early_build_workers for an early build' ELSE '' END;
        EXCEPTION WHEN OTHERS THEN
            -- In case of any error, continue with default settings
            RAISE NOTICE 'Could not set parallel workers settings: %', SQLERRM;
        END;

        -- Set work_mem higher for index creation operations
        EXECUTE 'SET work_mem TO ''512MB''';

        -- Check actual workers that will be used
        DECLARE
            __actual_workers INT;
        BEGIN
            SELECT current_setting('max_parallel_maintenance_workers')::INT INTO __actual_workers;
            RAISE NOTICE 'Creating HNSW index for searching embeddings, requesting % parallel workers (at least % must launch; the client logs how many did)',
                         __actual_workers, __min_workers;
        EXCEPTION WHEN OTHERS THEN
            RAISE NOTICE 'Creating HNSW index (could not determine worker count)';
        END;

        -- The build gets a transaction of its own (the settings above are session-level
        -- and survive the COMMIT)
        COMMIT;

        PERFORM SET_CONFIG('application_name',
                           CASE WHEN __early THEN hivesense_app.early_index_build_application_name()
                                ELSE hivesense_app.index_build_application_name() END, FALSE);

        -- Record start time
        __start_time := CLOCK_TIMESTAMP();
        RAISE NOTICE 'Starting HNSW index creation at %', __start_time;

        BEGIN
            -- Try to create index with current settings, with fallback on failure
            BEGIN
                CALL hivesense_app.CREATE_HNSW_INDEX();
            EXCEPTION
                WHEN SQLSTATE '53100' THEN  -- disk_full (includes shared memory exhaustion)
                    RAISE NOTICE 'Index creation failed with error: %', SQLERRM;
                    RAISE NOTICE 'This is likely due to insufficient shared memory. Retrying with original settings...';
                    RAISE NOTICE 'Resetting maintenance_work_mem to % (was: %)',
                                __original_maintenance_work_mem, __new_maintenance_work_mem;
                    RAISE NOTICE 'Resetting max_parallel_maintenance_workers to % (was: %)',
                                LEAST(__original_maintenance_workers, __max_parallel_maintenance_workers),
                                __max_parallel_maintenance_workers;

                    -- Reset to original settings
                    EXECUTE FORMAT('SET maintenance_work_mem TO %L', __original_maintenance_work_mem);
                    BEGIN
                        EXECUTE FORMAT('SET max_parallel_maintenance_workers TO %s',
                                       LEAST(__original_maintenance_workers, __max_parallel_maintenance_workers));
                    EXCEPTION WHEN OTHERS THEN
                        NULL; -- Ignore errors resetting workers
                    END;

                    -- Retry with original settings, under a name verify_index_build_workers()
                    -- leaves alone (fewer workers here are deliberate)
                    PERFORM SET_CONFIG('application_name',
                                       CURRENT_SETTING('application_name') || ' with fallback settings', FALSE);
                    CALL hivesense_app.CREATE_HNSW_INDEX();

                    RAISE NOTICE 'Index creation succeeded with fallback settings';
            END;
            -- Inside the block: a cancel landing here rolls the build back, as a
            -- cancel of the build itself does
            PERFORM SET_CONFIG('application_name', __application_name, FALSE);
            __end_time := CLOCK_TIMESTAMP();
            __duration := __end_time - __start_time;
            __built := TRUE;
        EXCEPTION
            WHEN query_canceled THEN
                PERFORM SET_CONFIG('application_name', __application_name, FALSE);
                IF __early AND hivesense_app.early_index_build_conflict() IS NOT NULL THEN
                    RAISE NOTICE 'The early HNSW build was cancelled after %: building it once hivemind is live instead',
                                 DATE_TRUNC('second', CLOCK_TIMESTAMP() - __start_time);
                    __early_cancelled := TRUE;
                ELSE
                    RAISE NOTICE 'The HNSW build was cancelled after %: building it again once nothing holds it back',
                                 DATE_TRUNC('second', CLOCK_TIMESTAMP() - __start_time);
                END IF;
            WHEN OTHERS THEN
                PERFORM SET_CONFIG('application_name', __application_name, FALSE);
                GET STACKED DIAGNOSTICS __error_state = RETURNED_SQLSTATE,
                                        __error_message = MESSAGE_TEXT,
                                        __error_detail = PG_EXCEPTION_DETAIL;
        END;
        -- the build's transaction ends first: an update of hafd.contexts in it
        -- could wait on the block processor's range, which waits on the build
        COMMIT;
        PERFORM hivesense_app.set_index_build_finalizing(FALSE);
        COMMIT;
        IF __error_state IS NOT NULL THEN
            IF NULLIF(__error_detail, '') IS NULL THEN
                RAISE EXCEPTION USING ERRCODE = __error_state, MESSAGE = __error_message;
            END IF;
            RAISE EXCEPTION USING ERRCODE = __error_state, MESSAGE = __error_message, DETAIL = __error_detail;
        END IF;
        EXIT WHEN __built;
    END LOOP;
    
    -- Get the index size
    SELECT PG_RELATION_SIZE(oid) 
    FROM pg_class 
    WHERE relname = __index_name
    INTO __index_size;
    
    -- Calculate index creation rate (vectors/second)
    __creation_rate := CASE WHEN EXTRACT(EPOCH FROM __duration) > 0 
                           THEN __row_count / EXTRACT(EPOCH FROM __duration)
                           ELSE 0 END;
    
    -- Format creation time details
    __creation_time_info := FORMAT(
        E'=== HNSW Index Creation Results ===\n' 
        'Index creation completed at: %s\n' 
        'Total creation time: %s (%s seconds)\n' 
        'Index size: %s\n' 
        'Average creation rate: %s vectors/second\n' 
        'Size ratio (index/table): %s\n' 
        '==================================',
        __end_time,
        __duration,
        ROUND(EXTRACT(EPOCH FROM __duration)::numeric, 2),
        PG_SIZE_PRETTY(__index_size),
        ROUND(__creation_rate::numeric, 2),
        ROUND((CASE WHEN __table_size > 0 THEN __index_size::numeric / __table_size ELSE 0 END), 2)
    );

    RAISE NOTICE '%', __creation_time_info;
    
    -- Reset all the settings we changed
    EXECUTE 'RESET work_mem';
    
    -- Try to reset maintenance workers setting
    BEGIN
        EXECUTE 'RESET max_parallel_maintenance_workers';
    EXCEPTION WHEN OTHERS THEN
        NULL; -- Ignore errors
    END;
        
    -- Restore the original maintenance_work_mem value
    EXECUTE FORMAT('SET maintenance_work_mem TO %L', __original_maintenance_work_mem);
    RAISE NOTICE 'Restored maintenance_work_mem to original value: %', __original_maintenance_work_mem;
END;
$$;

/* ---------- explode a JSON matrix [[…],[…],…] into reducing_matrix ---------- */
CREATE OR REPLACE FUNCTION hivesense_app.load_reducing_matrix(_json jsonb)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    i  INT := 0;
    v  jsonb;
BEGIN
    TRUNCATE hivesense_app.reducing_matrix;
    FOR v IN SELECT * FROM jsonb_array_elements(_json)
    LOOP
        INSERT INTO hivesense_app.reducing_matrix(row_idx, row_vec)
        VALUES (i, (v::text)::public.vector);
        i := i + 1;
    END LOOP;
END;
$$;

/* ---------- compute reduced vector (always returns FP32) ---------- */
CREATE OR REPLACE FUNCTION hivesense_app.reduce_embedding(_emb public.vector)
RETURNS public.vector
LANGUAGE plpgsql
IMMUTABLE PARALLEL SAFE
AS $$
DECLARE
    proj  float4[];
BEGIN
    SELECT array_agg((row_vec::public.vector) <#> (_emb::public.vector) ORDER BY row_idx)
      INTO proj
      FROM hivesense_app.reducing_matrix;
    RETURN proj::public.vector;
END;
$$;

CREATE OR REPLACE FUNCTION hivesense_app.use_reduced_embeddings()
RETURNS boolean
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$ SELECT use_reduced_embeddings FROM hivesense_app.hivesense_app_status LIMIT 1 $$;

CREATE OR REPLACE FUNCTION hivesense_app.reduced_dims()
RETURNS int
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$ SELECT reduced_dim FROM hivesense_app.hivesense_app_status LIMIT 1 $$;

CREATE OR REPLACE FUNCTION hivesense_app.reduction_mode()
RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
AS $$ SELECT reduction_mode FROM hivesense_app.hivesense_app_status LIMIT 1 $$;

CREATE OR REPLACE FUNCTION hivesense_app.allow_debugging()
RETURNS boolean IMMUTABLE PARALLEL SAFE LANGUAGE sql AS
$$ SELECT allow_debugging FROM hivesense_app.hivesense_app_status LIMIT 1 $$;


RESET ROLE;
