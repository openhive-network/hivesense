#!/usr/bin/env bash
# The step functions are called indirectly, through `step`.
# shellcheck disable=SC2317,SC2329
# The checks AIDEV's verification slots run (.aidev/project.yaml), as one junit
# report per suite: each named step is a test case, its log the failure body.
#
#   .aidev/run-checks.sh <suite> <step>...
#
#   - shellcheck      ShellCheck at warning severity on every *.sh (the files CI's
#                     lint_bash_scripts checks), at default severity on .aidev/'s own
#   - sqlfluff        `sqlfluff lint` with the repository's .sqlfluff (CI's
#                     lint_sql_scripts, which fails on any violation .sqlfluff
#                     does not list under `warnings`)
#   - unit            tests/unit with python's unittest (no database, no network)
#   - sql-registered  every .sql file under db/ and endpoints/ is applied by
#                     scripts/install_app.sh (a file it misses never reaches a database)
#   - stack-pins      the four upstream images of .aidev/test-stack.compose.yml are
#                     pinned as repo:tag@sha256 for .gitlab-ci.yml's UPSTREAM_BRANCH,
#                     and the votes-mode hivemind as repo:tag@sha256
#   - install         scripts/install_app.sh into the stack's HAF database
#                     (HIVESENSE_TEST_DB_HOST, default `haf`), which already has
#                     hivemind installed, through install_with_app_lock.py (its log
#                     must not carry the wrapper-not-found WARNING); then the block
#                     processor's start-up identity (init_local_sync_identity),
#                     tests/test_sync_chains.sql, tests/test_early_block_processing.sql,
#                     tests/test_caught_up_index_build.sql, tests/test_index_build_gate.sql and
#                     tests/test_deleted_posts.sql; then
#                     tests/integration/grant_retry_test.sh (the install GRANTs on
#                     hivesense_app against a concurrent ACL rewrite); then
#                     .aidev/endpoint_volatility_check.sql (no VOLATILE function in
#                     hivesense_endpoints) and root() by hivesense_user, read only
#   - events-id       CI's events_id_test (#54): seed hafd.contexts.events_id = 0
#                     for hivesense_app, run scripts/sync_embeddings.py's
#                     ensure_context_detached, expect hive.unreachable_event_id()
#   - install-lock    CI's lock_skip_test: while another session holds the app's
#                     shared install lock, install_app.sh skips, exits 0 and leaves
#                     the installed schema as it was
#   - reinstall       scripts/uninstall_app.sh, then install again
#   - registry        hivesense's row in HAF's application registry: named
#                     `hivesense`, its hivemind dependency and health function
#                     (a missing core function refuses the block-processor lock;
#                     set through stubs of haf#474's setter and of the 5-argument
#                     hive.app_register, rolled back),
#                     the paused flag kept by a reinstall, and an install over a
#                     leftover `hivesense_app` row failing, naming it
#   - hivemind-reinstall  hivemind's role dropped and recreated (its uninstall and
#                     reinstall, its objects kept) under an installed hivesense; then
#                     install must restore both hivesense roles' hivemind membership.
#                     Also: with no hivemind role, builtin_roles.sql fails naming it
#   - sync-apply      tests/integration/sync_apply_test.py: the syncer's batched
#                     apply against the installed schema, identical to its
#                     row-by-row apply, also when batches die before their commit
#                     and resume (embed-pca runs it again in PCA mode)
#   - embed-search    reinstall configured as CI's sync job (all-minilm:l6-v2, 384
#                     dims, the stack's `ollama`; token threshold 200), seed
#                     .aidev/seed_posts.sql, embed the seeded posts with
#                     generate_embeddings_for_posts, check what posts_vectors
#                     holds, build the HNSW index, then rebuild it early (while
#                     hivemind's stage is MASSIVE_WITHOUT_INDEXES; an early build
#                     cancelled by stop_early_index_build() once it is not, then
#                     built once hivemind is live; one with capped workers),
#                     rebuild it through the end-of-sync CALL
#                     ensure_indexes_are_created(<block>) (waits for hivemind's
#                     finalization with the finalizing flag set, then builds
#                     not as an early build and clears it),
#                     check its host gate (waits while another session runs a
#                     CREATE INDEX or CREATE INDEX CONCURRENTLY, finalizing flag
#                     set; a cancelled build waits and rebuilds; a build short of
#                     parallel workers is cancelled), and
#                     check it exists and logged its
#                     memory estimate, index_build_maintenance_work_mem()'s
#                     choice for a small graph (rolled back), then the
#                     embedding-backed calls of
#                     .aidev/hivesense_smoke.py (one junit case per call), then
#                     (rolled back) a deletion of an embedded seeded post in block
#                     processing and its delete op in embedding_updates, and
#                     the full posts of posts_similar, posts_search and
#                     posts_by_ids(_query) with and without hivemind's
#                     _votes_mode (the vote-free call), and the anonymous calls
#                     of every endpoint that takes an observer with hivemind's
#                     "no account" id stubbed to -1 and to NULL; finally
#                     reinstall as `install` does, so the steps after it see that state
#   - votes-mode      on the stack's second HAF (HIVESENSE_TEST_VOTES_MODE_DB_HOST,
#                     default `haf-votes-mode`), whose hivemind has
#                     create_bridge_post_object's _votes_mode: install, seed and
#                     embed as embed-search, then the full posts of
#                     posts_similar, posts_search and posts_by_ids(_query) must
#                     carry no active_votes, the observer's vote as observer_vote,
#                     and otherwise equal hivemind's seven-argument output
#   - embed-slice     embed-search in CI's slice configuration
#                     (mxbai-embed-xsmall-v1, Matryoshka slice to 256 dims)
#   - embed-pca       embed-search's embedding in PCA mode, with a projection
#                     matrix generated by the step: reduced vectors and search
#   - api-smoke       PostgREST over the installed schema, the calls in
#                     .aidev/hivesense_smoke.py; one junit case per call
#
# The steps from install on need the HAF stack (.aidev/test-stack.compose.yml).
# Reports go to test-results/<suite>/: junit.xml (one case per step) plus one
# <check set>.xml per .aidev/hivesense_smoke.py run.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

suite="${1:?usage: $0 <suite> <step>...}"; shift
out="test-results/$suite"
rm -rf "$out"; mkdir -p "$out"
cases="$out/cases.tsv"; : > "$cases"

DB_HOST="${HIVESENSE_TEST_DB_HOST:-haf}"
ADMIN_URL="postgresql://haf_admin@$DB_HOST/haf_block_log"
export HIVESENSE_TEST_USER_URL="postgresql://hivesense_user@$DB_HOST/haf_block_log"

status=0
# record CASES_FILE NAME RC SECONDS LOG
record() {
    if [ "$3" -eq 0 ]; then
        printf 'case\t%s\tpass\t%s\t\n' "$2" "$4" >> "$1"
    else
        printf 'case\t%s\tfail\t%s\texit %s\t%s\n' "$2" "$4" "$3" "$5" >> "$1"
    fi
}

step() {
    local name="$1"; shift
    local log="$out/$name.log" t0=$SECONDS rc=0
    echo "== $name" >&2
    "$@" > "$log" 2>&1 < /dev/null || rc=$?
    [ "$rc" -eq 0 ] || { status=1; tail -40 "$log" >&2; }
    record "$cases" "$name" "$rc" "$((SECONDS - t0))" "$log"
}

run_shellcheck() {
    shellcheck --version | head -2
    # The project's scripts carry notes (SC2015) today; warnings are the floor.
    find . -name .git -prune -o -name .aidev -prune -o -name test-results -prune -o -type f -name '*.sh' -print0 \
        | xargs -0 shellcheck -S warning -f gcc || return 1
    shellcheck -f gcc .aidev/*.sh .aidev/runtime/*.sh
}

run_sqlfluff() {
    sqlfluff --version
    sqlfluff lint --dialect postgres --nofail --format yaml --write-output "$out/sqlfluff.yaml" . || return 1
    if grep -q 'warning: false' "$out/sqlfluff.yaml"; then
        cat "$out/sqlfluff.yaml"
        return 1
    fi
    echo "no sqlfluff violations"
}

run_unit() {
    python3 -m unittest discover -v -s tests/unit -p 'test_*.py'
}

sql_registered() {
    local f missing=0
    while IFS= read -r f; do
        if ! grep -qF "\$SRCPATH/$f\"" scripts/install_app.sh; then
            echo "not applied by scripts/install_app.sh: $f"
            missing=1
        fi
    done < <(find db endpoints -name '*.sql' | sort)
    [ "$missing" -eq 0 ] && echo "every .sql file under db/ and endpoints/ is applied"
    return "$missing"
}

STACK_COMPOSE=.aidev/test-stack.compose.yml
STACK_IMAGES_BY_RELEASE="hafah reputation_tracker hivemind"

# The pins of one image repository in the stack, one per line, deduplicated; the
# votes-mode hivemind (x-hivemind-votes-mode-image) is not a release pin.
stack_pins_of() {
    grep -v '^x-hivemind-votes-mode-image:' "$STACK_COMPOSE" \
        | grep -oE "registry\.gitlab\.syncad\.com/hive/$1(:[^@\" ]*)?(@sha256:[0-9a-f]*)?" | sort -u
}

# Every upstream image must be pinned as repo:tag@sha256:<digest> (docker ignores the
# tag); the tag is what ties the digest to .gitlab-ci.yml's UPSTREAM_BRANCH, which
# CI resolves afresh on every run. HAF's tag is a commit, so its branch is recorded
# next to it (x-haf-upstream-branch). The other images are releases (x-apps-release):
# UPSTREAM_BRANCH's, or, while HAF follows develop, which has no app releases, the
# newest release. Reads only the tree: no registry access.
stack_pins() {
    local branch haf_branch release repo pins tag stale=0
    branch="$(sed -n 's/^ *UPSTREAM_BRANCH: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' .gitlab-ci.yml)"
    if [ -z "$branch" ] || [ "$(printf '%s\n' "$branch" | wc -l)" -ne 1 ]; then
        echo "expected one UPSTREAM_BRANCH in .gitlab-ci.yml, found '$branch'"
        return 1
    fi
    echo ".gitlab-ci.yml UPSTREAM_BRANCH: $branch"
    release="$(sed -n 's/^x-apps-release: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' "$STACK_COMPOSE")"
    if [ -z "$release" ] || { [ "$branch" != develop ] && [ "$release" != "$branch" ]; }; then
        echo "STALE: $STACK_COMPOSE x-apps-release is '${release}'; expected UPSTREAM_BRANCH $branch (or a release while it is develop)"
        stale=1
    fi
    for repo in haf/testnet $STACK_IMAGES_BY_RELEASE; do
        pins="$(stack_pins_of "$repo")"
        if [ "$(printf '%s\n' "$pins" | grep -c .)" -ne 1 ] \
            || ! grep -qE ":[^@/]+@sha256:[0-9a-f]{64}$" <<<"$pins"; then
            echo "STALE: $STACK_COMPOSE must pin registry.gitlab.syncad.com/hive/$repo once, as repo:tag@sha256:<digest>; found: ${pins:-nothing}"
            stale=1
            continue
        fi
        tag="${pins##*/"$repo":}"; tag="${tag%@*}"
        if [ "$repo" = haf/testnet ]; then
            haf_branch="$(sed -n 's/^x-haf-upstream-branch: *"\{0,1\}\([^"]*\)"\{0,1\} *$/\1/p' "$STACK_COMPOSE")"
            if [ "$haf_branch" != "$branch" ]; then
                echo "STALE: $pins was resolved for HAF branch '${haf_branch}' (x-haf-upstream-branch); expected UPSTREAM_BRANCH $branch: re-pin hive/haf/testnet to what find_haf_image resolves for $branch"
                stale=1
                continue
            fi
        elif [ "$tag" != "$release" ]; then
            echo "STALE: $pins is release $tag; expected x-apps-release $release: re-pin hive/$repo to its $release image"
            stale=1
            continue
        fi
        echo "ok: $pins"
    done
    pins="$(sed -n 's/^x-hivemind-votes-mode-image: *&[^ ]* *//p' "$STACK_COMPOSE")"
    if ! grep -qxE "registry\.gitlab\.syncad\.com/hive/hivemind:[^@/]+@sha256:[0-9a-f]{64}" <<<"$pins"; then
        echo "STALE: $STACK_COMPOSE x-hivemind-votes-mode-image must pin registry.gitlab.syncad.com/hive/hivemind as repo:tag@sha256:<digest>; found: ${pins:-nothing}"
        stale=1
    else
        echo "ok: $pins (votes-mode hivemind)"
    fi
    [ "$stale" -eq 0 ] || echo "re-pin the stack images together when UPSTREAM_BRANCH moves; see .aidev/README.md"
    return "$stale"
}

wait_for_db() {
    local i found
    for i in $(seq 60); do
        found="$(psql "$ADMIN_URL" -Atc "select 1 from pg_namespace where nspname = 'hivemind_endpoints'" 2>/dev/null)" || true
        [ "$found" = 1 ] && return 0
        echo "waiting for hivemind in $ADMIN_URL ($i)"
        sleep 5
    done
    echo "no hivemind_endpoints schema in $ADMIN_URL: is the stack up?"
    return 1
}

# install_app [INSTALL_APP_OPTION]...: scripts/install_app.sh, its output also in
# $out/install_app.log
install_app() {
    HIVESENSE_GIT_HASH="$(git rev-parse HEAD 2>/dev/null || echo aidev)" \
        bash scripts/install_app.sh --postgres-url="$ADMIN_URL" "$@" 2>&1 | tee "$out/install_app.log"
}

# install [INSTALL_APP_OPTION]...
install() {
    wait_for_db || return 1
    install_app "$@" || return 1
    # The runtime image carries the wrapper, as hivesense's install image does.
    if grep -q "WARNING: install_with_app_lock.py wrapper not found" "$out/install_app.log"; then
        echo "FAIL: install_app.sh ran without install_with_app_lock.py (wrapper not found): the runtime image lacks /usr/local/bin/install_with_app_lock.py or install_app.sh no longer finds it"
        return 1
    fi
    if ! grep -q "Acquired install lock for hivesense" "$out/install_app.log"; then
        echo "FAIL: install_app.sh did not install under the app's install lock (no 'Acquired install lock for hivesense' from install_with_app_lock.py)"
        return 1
    fi
    if [ "$#" = 0 ] && [ "$(psql "$ADMIN_URL" -Atc "select hnsw_early_build_blocks from hivesense_app.hivesense_app_status")" != 0 ]; then
        echo "FAIL: an install without --hnsw-early-build-blocks did not store its default 0"
        return 1
    fi
    # What the block processor does at start-up; tests/test_sync_chains.sql
    # expects the primary chain's sync_uuid it mints.
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -Atc "select hivesense_app.init_local_sync_identity()" || return 1
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -f tests/test_sync_chains.sql || return 1
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -f tests/test_early_block_processing.sql || return 1
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -f tests/test_caught_up_index_build.sql || return 1
    local gate_log
    gate_log="$(mktemp)"
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -f tests/test_index_build_gate.sql > "$gate_log" 2>&1 \
        || { cat "$gate_log"; rm -f "$gate_log"; return 1; }
    cat "$gate_log"
    if [ "$(grep -c "Gave up waiting for hivemind's hive_posts compaction" "$gate_log")" != 1 ]; then
        rm -f "$gate_log"
        echo "FAIL: hivemind_post_sync_wait_reason() past hnsw_compaction_wait_minutes did not log its give-up exactly once"
        return 1
    fi
    rm -f "$gate_log"
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -f tests/test_deleted_posts.sql || return 1
    bash tests/integration/grant_retry_test.sh "$ADMIN_URL" || return 1
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -f .aidev/endpoint_volatility_check.sql || return 1
    # As PostgREST runs a GET: the API role, in a read-only transaction.
    psql "$HIVESENSE_TEST_USER_URL" -v ON_ERROR_STOP=on -Atc "begin read only" \
        -c "select jsonb_typeof(hivesense_endpoints.root()::jsonb)" -c "rollback"
}

# query SQL: psql as haf_admin, unaligned tuples only
query() {
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -Atc "$1"
}

sync_apply() {
    wait_for_db || return 1
    python3 tests/integration/sync_apply_test.py "$ADMIN_URL"
}

# CI's events_id_test (.gitlab-ci.yml, #54), its messages kept: the syncer's real
# ensure_context_detached, imported from the tree, must lift a regressed
# hafd.contexts.events_id back to hive.unreachable_event_id().
events_id() {
    local unreachable before after
    wait_for_db || return 1
    unreachable="$(query "select hive.unreachable_event_id()")" || return 1
    if [ "$(query "select count(*) from hafd.contexts where name = 'hivesense_app'")" != 1 ]; then
        echo "FAIL: hivesense_app context row not found in hafd.contexts"
        return 1
    fi
    query "update hafd.contexts set events_id = 0 where name = 'hivesense_app'" > /dev/null || return 1
    before="$(query "select events_id from hafd.contexts where name = 'hivesense_app'")" || return 1
    echo "Seeded events_id=$before (expected 0); running real ensure_context_detached() from scripts/sync_embeddings.py ..."
    POSTGRES_URI="$ADMIN_URL" python3 -c "import os, sys; sys.path.insert(0, 'scripts'); import psycopg, sync_embeddings as s; c = psycopg.connect(os.environ['POSTGRES_URI']); s.ensure_context_detached(c); c.close(); print('ensure_context_detached ran')" \
        || return 1
    after="$(query "select events_id from hafd.contexts where name = 'hivesense_app'")" || return 1
    echo "events_id after: $after (unreachable_event_id=$unreachable)"
    if [ "$after" != "$unreachable" ]; then
        echo "FAIL: syncer did not park events_id (got $after, expected $unreachable)"
        echo "  Means ensure_context_detached() no longer issues the"
        echo "  'UPDATE hafd.contexts SET events_id = hive.unreachable_event_id()'."
        echo "  This is the issue #54 regression: events_queue would be pinned."
        return 1
    fi
    echo "PASS: syncer parks hivesense_app events_id at unreachable_event_id()"
}

LOCK_HOLDER=aidev-install-lock-holder

# The installed hivesense objects (by oid, so a drop and re-create shows) and its
# configuration row, as one hash.
installed_schema_state() {
    query "select md5(string_agg(x, ',' order by x)) from (
        select 'class ' || c.oid || ' ' || c.relname from pg_class c join pg_namespace n on n.oid = c.relnamespace
         where n.nspname in ('hivesense_app', 'hivesense_endpoints')
        union all
        select 'proc ' || p.oid || ' ' || p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname in ('hivesense_app', 'hivesense_endpoints')
        union all
        select 'status ' || s::text from hivesense_app.hivesense_app_status s
    ) objects(x)"
}

# Ends the lock holder's session in the database too: killing the client leaves
# the server side in pg_sleep, holding the lock.
release_install_lock() {
    if [ -n "${holder_pid:-}" ]; then
        kill "$holder_pid" 2>/dev/null
        wait "$holder_pid" 2>/dev/null
    fi
    query "select count(pg_terminate_backend(pid)) from pg_stat_activity where application_name = '$LOCK_HOLDER'" > /dev/null
    echo "released the shared install lock"
}

# CI's lock_skip_test (.gitlab-ci.yml): while another session (a block processor;
# here a background psql) holds the app's shared install lock, install_app.sh
# must skip through install_with_app_lock.py, exit 0 and leave the installed
# schema untouched. Runs after `install`. A subshell, so the EXIT trap releases
# the lock however the check ends.
install_lock() (
    local before after held="" rc=0 i
    holder_pid=""
    trap release_install_lock EXIT
    trap 'exit 143' TERM INT
    wait_for_db || exit 1
    before="$(installed_schema_state)"
    if [ -z "$before" ]; then
        echo "no installed hivesense schema to compare: run after install"
        exit 1
    fi
    psql "$ADMIN_URL?application_name=$LOCK_HOLDER" -v ON_ERROR_STOP=on \
        -c "select pg_advisory_lock_shared(hashtext('hive_fork_manager_app_lock'), hashtext('hivesense'))" \
        -c "select pg_sleep(300)" > "$out/install-lock-holder.log" 2>&1 &
    holder_pid=$!
    for i in $(seq 15); do
        held="$(query "select count(*) from pg_locks l join pg_stat_activity a on a.pid = l.pid
                        where l.locktype = 'advisory' and l.granted and a.application_name = '$LOCK_HOLDER'")"
        [ "$held" = 1 ] && break
        echo "waiting for the shared install lock ($i)"
        sleep 1
    done
    if [ "$held" != 1 ]; then
        echo "FAIL: failed to acquire the shared install lock on hivesense"
        cat "$out/install-lock-holder.log"
        exit 1
    fi
    echo "holding the shared install lock on hivesense; running install_app.sh"
    # Options an install that did run would leave in the configuration row.
    install_app --llm=aidev-lock-skip-check --vector_size=8 || rc=$?
    after="$(installed_schema_state)"
    if [ "$rc" -ne 0 ]; then
        echo "FAIL: install_app.sh exited $rc while the install lock was held (expected 0)"
        exit 1
    fi
    if ! grep -qE "Skipping hivesense install.*lock held by" "$out/install_app.log"; then
        echo "FAIL: expected the wrapper's 'Skipping hivesense install ... lock held by' line"
        echo "  Means: the runtime image lacks install_with_app_lock.py, install_app.sh's"
        echo "  re-exec is broken, or HAF lacks the install-lock helpers."
        exit 1
    fi
    if [ "$after" != "$before" ]; then
        echo "FAIL: the installed schema changed while install_app.sh should have skipped (state $before -> $after)"
        exit 1
    fi
    echo "PASS: install correctly hit the advisory-lock skip path; the installed schema is unchanged"
)

# reinstall [INSTALL_APP_OPTION]...
reinstall() {
    wait_for_db || return 1
    bash scripts/uninstall_app.sh --postgres-url="$ADMIN_URL" || return 1
    install "$@"
}

# The registrations holding hivesense's context, as name=contexts
registrations() {
    query "select coalesce(string_agg(name || '=' || array_to_string(contexts, ','), ' ' order by name), '')
             from hafd.applications where name in ('hivesense', 'hivesense_app') or 'hivesense_app' = any(contexts)"
}

# The registrations holding hivemind's context, comma separated
hivemind_registration() {
    query "select coalesce(string_agg(name, ',' order by name), '') from hafd.applications where contexts @> array['hivemind_app']"
}

# expect_hivemind_dependency NAME: hivesense's dependencies are exactly NAME
expect_hivemind_dependency() {
    local got
    got="$(query "select coalesce(string_agg(depends_on, ',' order by depends_on), '')
                    from hafd.application_dependencies where application = 'hivesense'")" || return 1
    if [ "$got" != "$1" ]; then
        echo "FAIL: hivemind is registered as '$1' but hivesense depends on '$got'"
        return 1
    fi
    echo "ok: hivesense depends on hivemind's registration $1"
}

# An install over a stub hivemind registration (context hivemind_app) named
# `hivemind` (hivemind's lock name) and named `hivemind_app` (before its
# rename): the dependency on that name. Over none (a hivemind that skipped
# registration) and over two (a leftover) the install fails, naming the problem. hivemind's own registration and the dependencies on it are put back as they were.
hivemind_dependency_stubs() (
    local saved_app saved_deps name rc=0
    saved_app="$(query "select a::text from hafd.applications a where contexts @> array['hivemind_app']")" || exit 1
    saved_deps="$(query "select coalesce(string_agg(quote_literal(d::text), ',' order by d::text), '')
                           from hafd.application_dependencies d join hafd.applications a on a.name in (d.application, d.depends_on)
                          where a.contexts @> array['hivemind_app'] and d.application <> 'hivesense'")" || exit 1
    restore_hivemind() {
        query "delete from hafd.applications where contexts @> array['hivemind_app']" > /dev/null || return 1
        query "insert into hafd.applications select (\$aidev\$$saved_app\$aidev\$::hafd.applications).*" > /dev/null || return 1
        if [ -n "$saved_deps" ]; then
            query "insert into hafd.application_dependencies
                   select (d::hafd.application_dependencies).* from unnest(array[$saved_deps]) d" > /dev/null || return 1
        fi
        echo "restored hivemind's registration"
    }
    trap 'restore_hivemind || exit 1' EXIT
    trap 'exit 143' TERM INT

    for name in hivemind hivemind_app; do
        query "delete from hafd.applications where contexts @> array['hivemind_app'];
               insert into hafd.applications(name, contexts, owner) values ('$name', array['hivemind_app'], 'hivemind')" > /dev/null || exit 1
        if ! install_app; then
            echo "FAIL: install_app.sh failed over a stub hivemind registration '$name'"
            rc=1
            continue
        fi
        expect_hivemind_dependency "$name" || rc=1
    done

    query "delete from hafd.applications where contexts @> array['hivemind_app']" > /dev/null || exit 1
    if install_app; then
        echo "FAIL: install_app.sh succeeded with no hivemind registered on a HAF with the application registry"
        rc=1
    elif ! grep -qF "hivemind is not registered in the HAF application registry" "$out/install_app.log" \
            || ! grep -qF "registry not available" "$out/install_app.log"; then
        echo "FAIL: install_app.sh failed with no hivemind registered without naming the missing registration"
        rc=1
    else
        echo "ok: with no hivemind registered, the install fails naming the missing registration"
    fi

    query "delete from hafd.applications where contexts @> array['hivemind_app'];
           insert into hafd.applications(name, contexts, owner)
           values ('hivemind', array['hivemind_app'], 'hivemind'), ('hivemind_app', array['hivemind_app'], 'hivemind')" > /dev/null || exit 1
    if install_app; then
        echo "FAIL: install_app.sh succeeded over two registrations holding context hivemind_app"
        rc=1
    elif ! grep -qF "its context hivemind_app is registered by applications {hivemind,hivemind_app}" "$out/install_app.log"; then
        echo "FAIL: install_app.sh failed over two hivemind registrations without naming them"
        rc=1
    else
        echo "ok: two registrations holding context hivemind_app fail the install, naming them"
    fi
    exit "$rc"
)

# health_function_stub LABEL STUB_SQL: runs the install's registry block (the tail
# of db/main_loop.sql) after STUB_SQL, in a rolled-back transaction with
# hafd.applications.health_function present and hivesense's cleared; expects
# hivesense_app.install_health recorded.
health_function_stub() {
    local got
    got="$(psql "$ADMIN_URL" -q -v ON_ERROR_STOP=on -At -c begin \
             -c "alter table hafd.applications add column if not exists health_function text;
                 update hafd.applications set health_function = null where name = 'hivesense'" \
             -c "$2" \
             -c "$(sed -n '/^-- HAF APPLICATION REGISTRY/,$p' db/main_loop.sql)" \
             -c "select coalesce(health_function, 'NULL') from hafd.applications where name = 'hivesense'" \
             -c rollback 2> "$out/health_function_stub.err")" \
        || { cat "$out/health_function_stub.err"; echo "FAIL: the registry block over $1 failed"; return 1; }
    if [ "$got" != hivesense_app.install_health ]; then
        echo "FAIL: over $1, hivesense's health function is '$got', expected hivesense_app.install_health"
        return 1
    fi
    echo "ok: over $1, the install records health function hivesense_app.install_health (rolled back)"
}

# Moves HAF's own hive.app_register and hive.app_set_health_function aside, so a
# stub stands in for them.
HAF_REGISTER_ASIDE="
DO \$\$
DECLARE f regprocedure;
BEGIN
  FOR f IN SELECT p.oid FROM pg_proc p
            WHERE p.pronamespace = 'hive'::regnamespace AND p.proname IN ('app_register', 'app_set_health_function')
  LOOP
    EXECUTE format('ALTER FUNCTION %s RENAME TO %I', f, (SELECT proname FROM pg_proc WHERE oid = f) || '_aside');
  END LOOP;
END
\$\$;"

HEALTH_SETTER_STUB="
CREATE OR REPLACE FUNCTION hive.app_set_health_function(_name TEXT, _health_function TEXT) RETURNS void LANGUAGE sql
AS \$\$ UPDATE hafd.applications SET health_function = _health_function WHERE name = _name \$\$;"

REGISTER_5_STUB="$HAF_REGISTER_ASIDE
CREATE FUNCTION hive.app_register(_name TEXT, _contexts hive.contexts_group, _process_procedure TEXT DEFAULT NULL,
                                  _completed_block_function TEXT DEFAULT NULL, _health_function TEXT DEFAULT NULL)
RETURNS void LANGUAGE plpgsql AS \$\$
BEGIN
  PERFORM hive.app_register_aside(_name, _contexts, _process_procedure);
  UPDATE hafd.applications SET health_function = _health_function WHERE name = _name;
END
\$\$;"

# hivesense's row in HAF's application registry, after install: registered as
# `hivesense` (its block-processor lock name) holding its context, depending on
# hivemind's registration (found by its context, under either name; with stub
# registrations under both; none or two fail the install), and with
# install_health() as its health function on a HAF that takes one, and over stubs
# of haf#474's setter and of the 5-argument hive.app_register; a missing core
# object then refuses the block-processor lock. A reinstall keeps the paused flag.
# A leftover `hivesense_app` row makes the install fail naming it, and leaves the
# row as it was. Ends with a default installation, pass or fail.
registry() (
    local got rc=0 before after setter
    trap 'exit 143' TERM INT
    wait_for_db || exit 1
    got="$(registrations)" || exit 1
    if [ "$got" != "hivesense=hivesense_app" ]; then
        echo "FAIL: expected one registration hivesense=hivesense_app holding the context; found '$got'"
        exit 1
    fi
    echo "ok: registered as hivesense, holding context hivesense_app"

    got="$(hivemind_registration)" || exit 1
    if [ -z "$got" ] || [[ "$got" == *,* ]]; then
        echo "FAIL: expected one hivemind registration holding context hivemind_app; found '$got'"
        exit 1
    fi
    expect_hivemind_dependency "$got" || exit 1
    hivemind_dependency_stubs || exit 1

    got="$(query "select coalesce(hivesense_app.install_health(), 'NULL')")" || exit 1
    if [ "$got" != NULL ]; then
        echo "FAIL: install_health() reports '$got' on a complete install"
        exit 1
    fi
    got="$(psql "$ADMIN_URL" -q -v ON_ERROR_STOP=on -At -c begin \
             -c "drop table hivesense_app.sync_chains cascade" \
             -c "select hivesense_app.install_health()" -c rollback 2>/dev/null)" || exit 1
    if [ "$got" != "table hivesense_app.sync_chains does not exist" ]; then
        echo "FAIL: with sync_chains dropped, install_health() reports '$got'"
        exit 1
    fi
    echo "ok: install_health() reports NULL on a complete install and names a missing table (rolled back)"

    health_function_stub "a hive.app_set_health_function(text, text) stub" "$HEALTH_SETTER_STUB" || exit 1
    health_function_stub "a 5-argument hive.app_register stub" "$REGISTER_5_STUB" || exit 1

    setter="$(query "select case when to_regprocedure('hive.app_set_health_function(text, text)') is not null
                                  then 'hive.app_set_health_function'
                                  when to_regprocedure('hive.app_register(text, hive.contexts_group, text, text, text)') is not null
                                  then 'the 5-argument hive.app_register' end")" || exit 1
    if [ -n "$setter" ]; then
        got="$(query "select health_function from hafd.applications where name = 'hivesense'")" || exit 1
        if [ "$got" != hivesense_app.install_health ]; then
            echo "FAIL: hivesense's health function is '$got' on a HAF with $setter, expected hivesense_app.install_health"
            exit 1
        fi
        echo "ok: registered with health function hivesense_app.install_health, set through HAF's $setter"
        got="$(psql "$ADMIN_URL" -1 -v ON_ERROR_STOP=on \
                 -c "drop function hivesense_app.publish_visible_sync_seq()" \
                 -c "select hive.acquire_app_block_processor_locks(array['hivesense'])" 2>&1)" && rc=1
        echo "$got"
        if [ "$rc" -ne 0 ] || ! grep -q 'reinstall the application' <<<"$got" \
           || ! grep -q 'function hivesense_app.publish_visible_sync_seq does not exist' <<<"$got"; then
            echo "FAIL: with publish_visible_sync_seq dropped, the block processor must be refused the hivesense lock naming it"
            exit 1
        fi
        echo "ok: a missing core function refuses the block-processor lock (rolled back)"
    else
        echo "ok: HAF without a health-function setter or 5-argument hive.app_register: registered without a health function"
    fi

    query "select hive.app_pause('hivesense')" > /dev/null || exit 1
    install_app || rc=$?
    got="$(query "select paused from hafd.applications where name = 'hivesense'")"
    query "select hive.app_resume('hivesense')" > /dev/null || exit 1
    if [ "$rc" -ne 0 ] || [ "$got" != t ]; then
        echo "FAIL: reinstalling over a paused registration exited $rc and left paused='$got', expected 0 and t"
        exit 1
    fi
    echo "ok: a reinstall keeps the paused flag"

    query "select hive.app_unregister('hivesense'); select hive.app_register('hivesense_app', array['hivesense_app']::hive.contexts_group, null)" > /dev/null || exit 1
    before="$(query "select a::text from hafd.applications a where name = 'hivesense_app'")"
    install_app && rc=1
    after="$(query "select a::text from hafd.applications a where name = 'hivesense_app'")"
    query "select hive.app_unregister('hivesense_app')" > /dev/null || exit 1
    if [ "$rc" -ne 0 ]; then
        echo "FAIL: install_app.sh succeeded over a leftover hivesense_app registration"
    elif ! grep -qF "registered as application hivesense_app by an older hivesense; replay from scratch, or run SELECT hive.app_unregister('hivesense_app'); and reinstall" "$out/install_app.log"; then
        echo "FAIL: install_app.sh failed over a leftover hivesense_app registration without naming it and the remedy"
        rc=1
    elif [ -z "$before" ] || [ "$after" != "$before" ]; then
        echo "FAIL: the leftover registration changed: '$before' -> '$after'"
        rc=1
    else
        echo "ok: a leftover hivesense_app registration fails the install, naming it, and is left as it was"
    fi

    echo "== restoring the default installation"
    install || exit 1
    got="$(registrations)" || exit 1
    if [ "$got" != "hivesense=hivesense_app" ]; then
        echo "FAIL: after unregistering the leftover row and reinstalling, found '$got'"
        exit 1
    fi
    [ "$rc" -eq 0 ] && echo "PASS: hivesense registers under its lock name"
    exit "$rc"
)

# What hivemind's uninstall (DROP OWNED BY hivemind, DROP ROLE hivemind) does to
# the roles' memberships, without losing hivemind's installed schema: its objects
# are parked on a holding role and the memberships of hivemind itself (but not
# hivesense's) are kept in temporary tables for HIVEMIND_ROLE_RECREATE.
HIVEMIND_ROLE_DROP="
CREATE TEMP TABLE hm_role AS SELECT * FROM pg_authid WHERE rolname = 'hivemind';
CREATE TEMP TABLE hm_in AS
    SELECT r.rolname AS granted, m.admin_option FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.roleid
     WHERE m.member = 'hivemind'::regrole;
CREATE TEMP TABLE hm_members AS
    SELECT u.rolname AS member, m.admin_option FROM pg_auth_members m JOIN pg_roles u ON u.oid = m.member
     WHERE m.roleid = 'hivemind'::regrole AND u.rolname NOT IN ('hivesense_owner', 'hivesense_user');
CREATE TEMP TABLE hm_settings AS
    SELECT setdatabase, unnest(setconfig) AS cfg FROM pg_db_role_setting WHERE setrole = 'hivemind'::regrole;
CREATE ROLE aidev_hivemind_holder;
REASSIGN OWNED BY hivemind TO aidev_hivemind_holder;
DROP OWNED BY hivemind;
DROP ROLE hivemind;"

# What hivemind's reinstall does: the role again, with its attributes and the
# memberships HIVEMIND_ROLE_DROP kept, owning what it owned.
HIVEMIND_ROLE_RECREATE="
DO \$\$
DECLARE r hm_role; g record;
BEGIN
  SELECT * INTO STRICT r FROM hm_role;
  EXECUTE format('CREATE ROLE hivemind WITH %s %s %s %s %s %s %s CONNECTION LIMIT %s',
      CASE WHEN r.rolsuper THEN 'SUPERUSER' ELSE 'NOSUPERUSER' END,
      CASE WHEN r.rolinherit THEN 'INHERIT' ELSE 'NOINHERIT' END,
      CASE WHEN r.rolcreaterole THEN 'CREATEROLE' ELSE 'NOCREATEROLE' END,
      CASE WHEN r.rolcreatedb THEN 'CREATEDB' ELSE 'NOCREATEDB' END,
      CASE WHEN r.rolcanlogin THEN 'LOGIN' ELSE 'NOLOGIN' END,
      CASE WHEN r.rolreplication THEN 'REPLICATION' ELSE 'NOREPLICATION' END,
      CASE WHEN r.rolbypassrls THEN 'BYPASSRLS' ELSE 'NOBYPASSRLS' END,
      r.rolconnlimit);
  IF r.rolpassword IS NOT NULL THEN
    EXECUTE format('ALTER ROLE hivemind PASSWORD %L', r.rolpassword);
  END IF;
  FOR g IN SELECT * FROM hm_in LOOP
    EXECUTE format('GRANT %I TO hivemind%s', g.granted, CASE WHEN g.admin_option THEN ' WITH ADMIN OPTION' ELSE '' END);
  END LOOP;
  FOR g IN SELECT * FROM hm_members LOOP
    EXECUTE format('GRANT hivemind TO %I%s', g.member, CASE WHEN g.admin_option THEN ' WITH ADMIN OPTION' ELSE '' END);
  END LOOP;
  FOR g IN SELECT * FROM hm_settings LOOP
    IF g.setdatabase = 0 THEN
      EXECUTE format('ALTER ROLE hivemind SET %s TO %L', split_part(g.cfg, '=', 1), substr(g.cfg, strpos(g.cfg, '=') + 1));
    ELSE
      EXECUTE format('ALTER ROLE hivemind IN DATABASE %I SET %s TO %L', (SELECT datname FROM pg_database WHERE oid = g.setdatabase),
          split_part(g.cfg, '=', 1), substr(g.cfg, strpos(g.cfg, '=') + 1));
    END IF;
  END LOOP;
END
\$\$;
REASSIGN OWNED BY aidev_hivemind_holder TO hivemind;
DROP ROLE aidev_hivemind_holder;"

# The hivesense roles' memberships in hivemind, one per line
hivemind_memberships() {
    query "select u.rolname from pg_auth_members m join pg_roles u on u.oid = m.member
            where m.roleid = 'hivemind'::regrole and u.rolname in ('hivesense_owner', 'hivesense_user')
            order by 1"
}

# Hivemind uninstalled and reinstalled under an installed hivesense: rerunning
# install_app.sh must give hivesense_owner and hivesense_user back their hivemind
# membership, and with it hivemind_app. Before that, with no hivemind role at all
# (in a rolled-back transaction), builtin_roles.sql must stop naming hivemind.
hivemind_role_reinstall() {
    local got role rc=0
    wait_for_db || return 1
    got="$(hivemind_memberships | paste -sd,)" || return 1
    if [ "$got" != "hivesense_owner,hivesense_user" ]; then
        echo "expected an installed hivesense with both hivemind memberships; found '$got': run after install"
        return 1
    fi

    got="$(psql "$ADMIN_URL" -1 -v ON_ERROR_STOP=on -c "$HIVEMIND_ROLE_DROP" -f db/builtin_roles.sql 2>&1)" && rc=1
    echo "$got"
    if [ "$rc" -ne 0 ] || ! grep -q 'role "hivemind" does not exist: install hivemind before hivesense' <<<"$got"; then
        echo "FAIL: without a hivemind role, builtin_roles.sql must fail naming the missing hivemind"
        return 1
    fi
    echo "ok: without a hivemind role builtin_roles.sql fails naming it"

    psql "$ADMIN_URL" -1 -v ON_ERROR_STOP=on -c "$HIVEMIND_ROLE_DROP" -c "$HIVEMIND_ROLE_RECREATE" || return 1
    got="$(hivemind_memberships | paste -sd,)" || return 1
    if [ -n "$got" ]; then
        echo "FAIL: dropping and recreating the hivemind role left memberships '$got'; the check reproduces nothing"
        return 1
    fi
    if [ "$(query "select nspowner::regrole from pg_namespace where nspname = 'hivemind_app'")" != hivemind ]; then
        echo "FAIL: hivemind_app is no longer owned by the recreated hivemind role"
        return 1
    fi
    echo "ok: hivemind role dropped and recreated; hivesense_owner and hivesense_user are no longer members"

    install || return 1
    got="$(hivemind_memberships | paste -sd,)" || return 1
    if [ "$got" != "hivesense_owner,hivesense_user" ]; then
        echo "FAIL: after reinstalling hivesense the hivemind memberships are '$got', expected hivesense_owner,hivesense_user"
        return 1
    fi
    for role in hivesense_owner hivesense_user; do
        query "set role $role; select count(*) from hivemind_app.hive_posts" > /dev/null || {
            echo "FAIL: $role cannot read hivemind_app.hive_posts after the reinstall"
            return 1
        }
    done
    echo "PASS: reinstalling hivesense restored both hivemind memberships and hivemind_app access"
}

# The seeded posts (.aidev/seed_posts.sql) in block order; the last one is below
# the token threshold.
SEEDED_POSTS="{900101,900102,900103,900104,900105}"
EMBEDDED_POSTS="900101,900102,900103,900105"
OLLAMA_URL="http://ollama:11434"
EMBEDDING_MODEL="all-minilm:l6-v2"
# CI's slice phase (.gitlab-ci.yml slice_phase, scripts/ci-helpers/reconfigure-hivesense.sh):
# a Matryoshka-trained MiniLM model, its query prefix, 256 of its 384 dims.
SLICE_MODEL="hf.co/mixedbread-ai/mxbai-embed-xsmall-v1:F16"
SLICE_QUERY_PREFIX="Represent this sentence for searching relevant passages: "
SLICE_DIM=256
PCA_DIM=32

# The runtime image has no curl. Without this, a dead server only shows as the
# sync path's unbounded retries in generate_embeddings_for_posts.
# probe_embedding_server MODEL
probe_embedding_server() {
    python3 - "$OLLAMA_URL" "$1" <<'PY'
import json, sys, urllib.error, urllib.request
url, model = sys.argv[1:]
try:
    with urllib.request.urlopen(url + "/api/tags", timeout=10) as resp:
        names = [m.get("name") for m in json.load(resp).get("models", [])]
except (urllib.error.URLError, OSError, ValueError) as e:
    sys.exit(f"embedding server {url} did not answer: {e}")
if model not in names:
    sys.exit(f"embedding server {url} did not answer with {model}: it serves {names}")
print(f"embedding server {url} serves {model}")
PY
}

# embed_seeded_posts MODEL [INSTALL_APP_OPTION]...: reinstall configured for MODEL
# (384 dims, the all-MiniLM-L6-v2 tokenizer), seed and embed the seeded posts,
# check posts_vectors, then build the HNSW index as the block processor does once
# it reaches HAF's head. Later options override the defaults.
embed_seeded_posts() {
    local model="$1" ids got
    shift
    probe_embedding_server "$model" || return 1
    # CI's embedding configuration (docker/ci/compose.yml hivesense-install-schema)
    # except the token threshold. all-MiniLM-L6-v2's tokenizer.json pads every
    # encode to 128 tokens and chunk_post counts per sentence, so no post counts
    # below CI's 75. 200 lies above a one-sentence post (128 padded, ~13 unpadded)
    # and below the long seeded posts (>= 2048 padded, >= 253 unpadded).
    reinstall --llm="$model" --vector_size=384 --tokenizer-model=all-MiniLM-L6-v2 \
        --ollama="$OLLAMA_URL" --document-prefix= --query-prefix= --min-token-threshold=200 "$@" || return 1
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -f .aidev/seed_posts.sql || return 1
    ids="$(query "select hivesense_app.posts_in_range(101, 105)")" || return 1
    if [ "$ids" != "$SEEDED_POSTS" ]; then
        echo "posts_in_range(101, 105) = $ids, expected the seeded posts $SEEDED_POSTS"
        return 1
    fi
    # The sync path retries forever (ollama_embed with max_retries => NULL),
    # doubling the request timeout after each timed-out attempt (30s, 60s, 120s
    # ...), so a CPU-starved server gets a few grown attempts before this gives
    # up; a dead server already failed probe_embedding_server above. PL/Python
    # only sees the cancel at its next retry notice, so the step can end up to
    # one retry cycle after the timeout.
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on \
        -c "set statement_timeout = '600s'" \
        -c "select * from hivesense_app.generate_embeddings_for_posts('$ids'::int[], false, 0)" \
        -c "select hivesense_app.publish_visible_sync_seq()" || {
        echo "embedding the seeded posts failed or hit the 600s statement_timeout: is the embedding server $OLLAMA_URL answering?"
        return 1
    }
    # Posts with a non-zero 384-dim embedding: every long seeded post, not the short one.
    got="$(query "
        select string_agg(post_id::text, ',' order by post_id) from (
            select post_id from hivesense_app.posts_vectors
             where post_id = any('$ids'::int[])
             group by post_id
            having bool_and(vector_dims(embedding) = 384 and vector_norm(embedding) > 0)
        ) embedded")" || return 1
    if [ "$got" != "$EMBEDDED_POSTS" ]; then
        echo "posts with non-zero 384-dim embeddings: '$got', expected $EMBEDDED_POSTS"
        psql "$ADMIN_URL" -c "select post_id, chunk_number, vector_dims(embedding), vector_norm(embedding)
                                from hivesense_app.posts_vectors order by post_id, chunk_number"
        return 1
    fi
    echo "embedded the seeded posts with $model: $got"
    build_index_once_hivemind_finalized
}

# The stack's hivemind is set up but never synced. ensure_indexes_are_created()
# with hivemind's context at HAF's head but its finalization marker
# (hive_state.last_completed_block_num) at its seed 1: it must say it waits,
# commit between its polls (its xact_start stays younger than its 10 s poll) and
# build nothing; once the marker moves past 1 it builds. hivemind's marker and
# context block are put back afterwards, pass or fail.
build_index_once_hivemind_finalized() (
    local saved head log="$out/index_build_wait.log" pid name built young rc=0
    saved="$(query "select (select last_completed_block_num from hivemind_app.hive_state) || ',' || current_block_num
                      from hafd.contexts where name = 'hivemind_app'")" || exit 1
    if [ "$(query "select count(*) from hivemind_app.hive_state")" != 1 ] || [ -z "$saved" ]; then
        echo "FAIL: expected one hivemind_app.hive_state row and a hivemind_app context"
        exit 1
    fi
    head="$(query "select coalesce(consistent_block, 0) from hafd.hive_state")" || exit 1
    restore_hivemind_state() {
        query "update hivemind_app.hive_state set last_completed_block_num = ${saved%,*};
               update hafd.contexts set current_block_num = ${saved#*,} where name = 'hivemind_app'" > /dev/null
    }
    trap 'restore_hivemind_state || exit 1' EXIT
    query "update hivemind_app.hive_state set last_completed_block_num = 1;
           update hafd.contexts set current_block_num = $head where name = 'hivemind_app'" > /dev/null || exit 1

    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "call hivesense_app.ensure_indexes_are_created()" > "$log" 2>&1 &
    pid=$!
    sleep 20
    name="$(query "select hivesense_app.get_hnsw_index_name()")" || exit 1
    built="$(query "select to_regclass('hivesense_app.$name') is not null")" || exit 1
    young="$(query "select bool_and(xact_start > now() - interval '12 seconds') from pg_stat_activity
                     where query ilike 'call hivesense_app.ensure_indexes_are_created()%'")" || exit 1
    if ! grep -qF "Waiting to build the HNSW index" "$log" || ! grep -qF "hivemind has not completed its first massive-sync finalization" "$log"; then
        echo "FAIL: with hivemind's finalization marker at 1, ensure_indexes_are_created() did not log that it waits"
        rc=1
    elif [ "$built" != f ]; then
        echo "FAIL: ensure_indexes_are_created() built the HNSW index before hivemind's first finalization"
        rc=1
    elif [ "$young" != t ]; then
        echo "FAIL: waiting ensure_indexes_are_created() holds a transaction older than its poll (xact_start not reset: '$young')"
        rc=1
    else
        echo "ok: ensure_indexes_are_created() waits for hivemind's first finalization, committing between polls"
    fi

    query "update hivemind_app.hive_state set last_completed_block_num = greatest($head, 2)" > /dev/null || exit 1
    wait "$pid" || { cat "$log"; echo "FAIL: ensure_indexes_are_created() failed"; exit 1; }
    cat "$log"
    if ! grep -qF "hivemind is live: building the HNSW index after waiting" "$log"; then
        echo "FAIL: ensure_indexes_are_created() did not report building once hivemind was live"
        rc=1
    fi
    if ! grep -qF "HNSW graph of " "$log"; then
        echo "FAIL: ensure_indexes_are_created() did not log the graph's memory estimate and limits"
        rc=1
    fi
    exit "$rc"
)

# The early HNSW build, with hivemind's finalization marker at its seed 1 so that
# only the early window lets a build start. hivemind's stage is set where
# hive.app_next_iteration records it (hafd.contexts.loop). HAF's consistent block
# is a block added one past HAF's last (on the empty test stack, within the
# window of hivesense), whose created_at sets hive.get_estimated_hive_head_block()
# (one block per 3 s since); both are put back afterwards.
# With the index dropped: no early build is due in MASSIVE_WITH_INDEXES, nor with
# hnsw_early_build_blocks 0, nor while HAF replays (the estimate 3,001,000 blocks
# ahead of hivesense, though its consistent block is within the window), and its
# wait reason names that estimate; one is in MASSIVE_WITHOUT_INDEXES with the
# estimate 2,999,000 blocks ahead. ensure_indexes_are_created() then builds
# early, held at its CREATE INDEX by a session locking posts_vectors, under
# early_index_build_application_name(); stop_early_index_build() leaves it alone
# while the stage holds and cancels it once hivemind is in MASSIVE_WITH_INDEXES,
# and the procedure logs the cancel and waits for hivemind to be live, building
# nothing; with the lock gone and the marker moved it builds. With the index
# dropped again: without client_connection_check_interval set before its CALL
# it waits for hivemind instead of building early; with it at 2s, an early
# build held at its lock whose psql is killed ends within 5 s while hivemind is
# still in MASSIVE_WITHOUT_INDEXES; then it builds early at once with
# hnsw_early_build_workers = 1 parallel worker. hivemind's state and the early settings are put back
# afterwards, pass or fail; the index is left built.
early_index_build_checks() (
    local head name log="$out/index_build_early.log" pid got i killed_at elapsed block rc=0
    local client_check="set client_connection_check_interval = '10s'"
    query "drop table if exists public.hivesense_test_saved_state;
           create table public.hivesense_test_saved_state as
           select c.loop, c.current_block_num, h.last_completed_block_num,
                  s.hnsw_early_build_blocks, s.hnsw_early_build_workers,
                  hs.consistent_block, coalesce((select max(num) from hafd.blocks), 0) + 1 as test_block
             from hafd.contexts c, hivemind_app.hive_state h, hivesense_app.hivesense_app_status s, hafd.hive_state hs
            where c.name = 'hivemind_app'" > /dev/null || exit 1
    restore_state() {
        query "select pg_terminate_backend(pid) from pg_stat_activity where application_name = 'hivesense_test_lock'" > /dev/null
        query "set session_replication_role = replica;
               update hafd.hive_state h set consistent_block = t.consistent_block
                 from public.hivesense_test_saved_state t;
               delete from hafd.blocks b using public.hivesense_test_saved_state t where b.num = t.test_block;
               update hafd.contexts c set loop = t.loop, current_block_num = t.current_block_num
                 from public.hivesense_test_saved_state t where c.name = 'hivemind_app';
               update hivemind_app.hive_state h set last_completed_block_num = t.last_completed_block_num
                 from public.hivesense_test_saved_state t;
               update hivesense_app.hivesense_app_status s set hnsw_early_build_blocks = t.hnsw_early_build_blocks,
                                                              hnsw_early_build_workers = t.hnsw_early_build_workers
                 from public.hivesense_test_saved_state t;
               drop table public.hivesense_test_saved_state" > /dev/null
    }
    trap 'restore_state || exit 1' EXIT
    set_stage() {
        query "update hafd.contexts set loop.current_stage.name = '$1' where name = 'hivemind_app'" > /dev/null
    }
    due() {
        query "select hivesense_app.early_index_build_due()"
    }
    # created_at of HAF's consistent block such that the estimated head block is
    # $1 blocks ahead of hivesense
    set_estimate_ahead() {
        query "update hafd.blocks set created_at = now()::timestamp - make_interval(secs => 3 * ($1 + $block - num))
                where num = (select consistent_block from hafd.hive_state)" > /dev/null
    }
    block="$(query "select hive.app_get_current_block_num('hivesense_app')")" || exit 1
    query "set session_replication_role = replica;
           insert into hafd.blocks(num, hash, prev, created_at, producer_account_id, transaction_merkle_root,
                                   witness_signature, signing_key, hbd_interest_rate, total_vesting_fund_hive,
                                   total_vesting_shares, total_reward_fund_hive, virtual_supply, current_supply,
                                   current_hbd_supply, dhf_interval_ledger)
           select test_block, '\\x00', '\\x00', now()::timestamp, 0, '\\x00', '\\x00', '', 0, 0, 0, 0, 0, 0, 0, 0
             from public.hivesense_test_saved_state;
           update hafd.hive_state set consistent_block = (select test_block from public.hivesense_test_saved_state)" \
        > /dev/null || exit 1
    head="$(query "select coalesce(consistent_block, 0) from hafd.hive_state")" || exit 1
    name="$(query "select hivesense_app.get_hnsw_index_name()")" || exit 1
    query "drop index if exists hivesense_app.$name;
           update hivemind_app.hive_state set last_completed_block_num = 1;
           update hivesense_app.hivesense_app_status set hnsw_early_build_blocks = 3000000, hnsw_early_build_workers = 1" > /dev/null || exit 1

    set_estimate_ahead 2999000 || exit 1
    set_stage MASSIVE_WITH_INDEXES || exit 1
    got="$(due)" || exit 1
    query "update hivesense_app.hivesense_app_status set hnsw_early_build_blocks = 0" > /dev/null || exit 1
    set_stage MASSIVE_WITHOUT_INDEXES || exit 1
    got="$got,$(due)" || exit 1
    query "update hivesense_app.hivesense_app_status set hnsw_early_build_blocks = 3000000" > /dev/null || exit 1
    set_estimate_ahead 3001000 || exit 1
    got="$got,$(due)" || exit 1
    set_estimate_ahead 2999000 || exit 1
    got="$got,$(due)" || exit 1
    if [ "$got" != "f,f,f,t" ]; then
        echo "FAIL: early_index_build_due() in MASSIVE_WITH_INDEXES, with hnsw_early_build_blocks 0, in MASSIVE_WITHOUT_INDEXES 3,001,000 then 2,999,000 blocks behind the estimated head: '$got', expected 'f,f,f,t'"
        exit 1
    fi
    set_estimate_ahead 3001000 || exit 1
    got="$(query "select hivesense_app.early_index_build_wait_reason()")" || exit 1
    set_estimate_ahead 2999000 || exit 1
    if ! [[ "$got" =~ ^hivesense\ is\ at\ block\ $block,\ 30010[0-9][0-9]\ blocks\ behind\ the\ estimated\ head\ block\ [0-9]+\ \(hnsw_early_build_blocks\ =\ 3000000\)$ ]]; then
        echo "FAIL: early_index_build_wait_reason() while HAF replays (consistent block $head, hivesense at $block): '$got', expected it to measure against the estimated head block"
        exit 1
    fi
    echo "ok: an early build is due only in MASSIVE_WITHOUT_INDEXES with hnsw_early_build_blocks above 0, within it of the estimated head block, not of HAF's consistent block"

    PGAPPNAME=hivesense_test_lock psql "$ADMIN_URL" -v ON_ERROR_STOP=on -q -c "begin" \
        -c "lock table hivesense_app.posts_vectors in row exclusive mode" -c "select pg_sleep(300)" > /dev/null 2>&1 &
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "$client_check" -c "call hivesense_app.ensure_indexes_are_created()" > "$log" 2>&1 &
    pid=$!
    for i in $(seq 60); do
        got="$(query "select wait_event_type from pg_stat_activity
                       where application_name = hivesense_app.early_index_build_application_name()")" || exit 1
        [ "$got" = Lock ] && break
        sleep 0.5
    done
    if [ "$got" != Lock ]; then
        cat "$log"
        echo "FAIL: no session waited at its early CREATE INDEX under early_index_build_application_name() (wait_event_type '$got')"
        exit 1
    fi
    got="$(query "select hivesense_app.stop_early_index_build()")" || exit 1
    set_stage MASSIVE_WITH_INDEXES || exit 1
    got="$got|$(query "select hivesense_app.stop_early_index_build()")" || exit 1
    if ! [[ "$got" =~ ^\|cancelled\ the\ early\ HNSW\ build\ \(pid\ [0-9]+\):\ hivemind\ is\ in\ stage\ MASSIVE_WITH_INDEXES ]]; then
        echo "FAIL: stop_early_index_build() in MASSIVE_WITHOUT_INDEXES, then in MASSIVE_WITH_INDEXES: '$got', expected nothing, then the cancel"
        rc=1
    fi
    for i in $(seq 40); do
        grep -qF "The early HNSW build was cancelled" "$log" && grep -qF "hivemind has not completed its first massive-sync finalization" "$log" && break
        sleep 0.5
    done
    if ! grep -qF "The early HNSW build was cancelled" "$log"; then
        echo "FAIL: ensure_indexes_are_created() did not log the cancel of its early build"
        rc=1
    elif [ "$(sed -n '/The early HNSW build was cancelled/,$p' "$log" | grep -cF 'Waiting to build the HNSW index')" = 0 ]; then
        echo "FAIL: ensure_indexes_are_created() did not wait for hivemind after its early build was cancelled"
        rc=1
    elif [ "$(query "select to_regclass('hivesense_app.$name') is not null")" != f ]; then
        echo "FAIL: the HNSW index exists after its early build was cancelled"
        rc=1
    else
        echo "ok: stop_early_index_build() cancels an early build once hivemind leaves MASSIVE_WITHOUT_INDEXES, which then waits for hivemind"
    fi
    query "select pg_terminate_backend(pid) from pg_stat_activity where application_name = 'hivesense_test_lock';
           update hivemind_app.hive_state set last_completed_block_num = greatest($head, 2);
           update hafd.contexts set current_block_num = $head where name = 'hivemind_app'" > /dev/null || exit 1
    wait "$pid" || { cat "$log"; echo "FAIL: ensure_indexes_are_created() failed after its early build was cancelled"; exit 1; }
    cat "$log"
    if ! grep -qF "hivemind is live: building the HNSW index after waiting" "$log" \
       || [ "$(query "select to_regclass('hivesense_app.$name') is not null")" != t ]; then
        echo "FAIL: ensure_indexes_are_created() did not build once hivemind was live after its early build was cancelled"
        rc=1
    else
        echo "ok: after a cancelled early build, ensure_indexes_are_created() builds once hivemind is live"
    fi

    set_stage MASSIVE_WITHOUT_INDEXES || exit 1
    query "drop index hivesense_app.$name;
           update hivemind_app.hive_state set last_completed_block_num = 1" > /dev/null || exit 1
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "call hivesense_app.ensure_indexes_are_created()" > "$log" 2>&1 &
    pid=$!
    for i in $(seq 40); do
        grep -qF "no early build: client_connection_check_interval was 0" "$log" && break
        sleep 0.5
    done
    got="$(query "select count(*) from pg_stat_activity
                   where application_name = hivesense_app.early_index_build_application_name()")" || exit 1
    query "select pg_terminate_backend(pid) from pg_stat_activity
            where query ilike 'call hivesense_app.ensure_indexes_are_created()%'" > /dev/null || exit 1
    wait "$pid"
    if ! grep -qF "no early build: client_connection_check_interval was 0" "$log" || [ "$got" != 0 ] \
       || [ "$(query "select to_regclass('hivesense_app.$name') is not null")" != f ]; then
        cat "$log"
        echo "FAIL: ensure_indexes_are_created() without client_connection_check_interval did not wait for hivemind instead of building early"
        rc=1
    else
        echo "ok: ensure_indexes_are_created() builds early only with client_connection_check_interval set, else waits for hivemind"
    fi

    PGAPPNAME=hivesense_test_lock psql "$ADMIN_URL" -v ON_ERROR_STOP=on -q -c "begin" \
        -c "lock table hivesense_app.posts_vectors in row exclusive mode" -c "select pg_sleep(300)" > /dev/null 2>&1 &
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "set client_connection_check_interval = '2s'" \
        -c "call hivesense_app.ensure_indexes_are_created()" > "$log" 2>&1 &
    pid=$!
    for i in $(seq 60); do
        got="$(query "select wait_event_type from pg_stat_activity
                       where application_name = hivesense_app.early_index_build_application_name()")" || exit 1
        [ "$got" = Lock ] && break
        sleep 0.5
    done
    if [ "$got" != Lock ]; then
        cat "$log"
        echo "FAIL: no session waited at its early CREATE INDEX before its client was killed (wait_event_type '$got')"
        exit 1
    fi
    kill -KILL "$pid"
    wait "$pid"
    killed_at="$(date +%s)"
    for i in $(seq 40); do
        got="$(query "select count(*) from pg_stat_activity
                       where application_name = hivesense_app.early_index_build_application_name()")" || exit 1
        [ "$got" = 0 ] && break
        sleep 0.25
    done
    elapsed=$(( $(date +%s) - killed_at ))
    if [ "$got" != 0 ] || [ "$elapsed" -gt 5 ]; then
        echo "FAIL: the early build's backend ran on ${elapsed}s after its client was killed (client_connection_check_interval 2s; backends left: $got)"
        rc=1
    elif [ "$(query "select hive.get_current_stage_name('hivemind_app')")" != MASSIVE_WITHOUT_INDEXES ]; then
        echo "FAIL: hivemind's stage left MASSIVE_WITHOUT_INDEXES during the killed-client check"
        rc=1
    elif [ "$(query "select to_regclass('hivesense_app.$name') is not null")" != f ]; then
        echo "FAIL: the HNSW index exists after its early build lost its client"
        rc=1
    else
        echo "ok: an early build whose client is killed ends ${elapsed}s later (client_connection_check_interval 2s), hivemind still in MASSIVE_WITHOUT_INDEXES"
    fi
    query "select pg_terminate_backend(pid) from pg_stat_activity where application_name = 'hivesense_test_lock'" > /dev/null || exit 1

    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "$client_check" -c "call hivesense_app.ensure_indexes_are_created()" > "$log" 2>&1 \
        || { cat "$log"; echo "FAIL: the early ensure_indexes_are_created() failed"; exit 1; }
    cat "$log"
    if ! grep -qF "building the HNSW index early" "$log" || grep -qF "Waiting to build the HNSW index" "$log"; then
        echo "FAIL: ensure_indexes_are_created() in MASSIVE_WITHOUT_INDEXES did not build early without waiting"
        rc=1
    elif ! grep -qE "hivesense, at block $block, is within hnsw_early_build_blocks of the estimated head block [0-9]+ \(HAF's block $head\)" "$log"; then
        echo "FAIL: the early build's notice does not name the estimated head block it measured against"
        rc=1
    elif ! grep -qF "Setting max_parallel_maintenance_workers to 1 " "$log"; then
        echo "FAIL: the early build did not cap its parallel workers at hnsw_early_build_workers = 1"
        rc=1
    elif [ "$(query "select to_regclass('hivesense_app.$name') is not null")" != t ]; then
        echo "FAIL: the HNSW index does not exist after the early build"
        rc=1
    else
        echo "ok: ensure_indexes_are_created() builds early in MASSIVE_WITHOUT_INDEXES, with at most hnsw_early_build_workers workers"
    fi
    exit "$rc"
)

# The end-of-sync HNSW build's CALL, ensure_indexes_are_created(<block>), with
# the index dropped, client_connection_check_interval set, hivesense at
# hivemind's committed head and hivemind's context at HAF's head, but its
# finalization marker at its seed 1: it must wait, naming why no end-of-sync
# build may start, with hivesense's finalizing flag set (on a HAF that has it),
# and build nothing; once the marker moves past 1 (the stack's HAF is live, so
# hivemind is then live) it builds, not as an early build, and clears the flag.
# hivemind's marker and context block are put back afterwards, pass or fail; the
# index is left built.
caught_up_index_build_check() (
    local saved head block name log="$out/index_build_caught_up.log" pid built flag=false got rc=0
    saved="$(query "select (select last_completed_block_num from hivemind_app.hive_state) || ',' || current_block_num
                      from hafd.contexts where name = 'hivemind_app'")" || exit 1
    head="$(query "select coalesce(consistent_block, 0) from hafd.hive_state")" || exit 1
    restore_hivemind_state() {
        query "update hivemind_app.hive_state set last_completed_block_num = ${saved%,*};
               update hafd.contexts set current_block_num = ${saved#*,} where name = 'hivemind_app'" > /dev/null
    }
    trap 'restore_hivemind_state || exit 1' EXIT
    [ "$(query "select exists (select 1 from information_schema.columns
                                where table_schema = 'hafd' and table_name = 'contexts' and column_name = 'is_finalizing')")" = t ] \
        && flag=true
    finalizing() {
        if $flag; then
            query "select is_finalizing from hafd.contexts where name = 'hivesense_app'"
        else
            echo "$1"
        fi
    }
    name="$(query "select hivesense_app.get_hnsw_index_name()")" || exit 1
    query "drop index if exists hivesense_app.$name;
           update hivemind_app.hive_state set last_completed_block_num = 1;
           update hafd.contexts set current_block_num = $head where name = 'hivemind_app'" > /dev/null || exit 1
    block="$(query "select hivesense_app.hivemind_committed_block()")" || exit 1

    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "set client_connection_check_interval = '10s'" \
        -c "call hivesense_app.ensure_indexes_are_created($block)" > "$log" 2>&1 &
    pid=$!
    sleep 15
    built="$(query "select to_regclass('hivesense_app.$name') is not null")" || exit 1
    got="$(finalizing t)" || exit 1
    if ! grep -qF "no end-of-sync build: HAF is live and hivemind is not: hivemind has not completed its first massive-sync finalization" "$log"; then
        cat "$log"
        echo "FAIL: with hivemind's finalization marker at 1, ensure_indexes_are_created($block) did not log why no end-of-sync build may start"
        rc=1
    elif [ "$built" != f ]; then
        echo "FAIL: ensure_indexes_are_created($block) built the HNSW index before hivemind's first finalization"
        rc=1
    elif [ "$got" != t ]; then
        echo "FAIL: ensure_indexes_are_created($block) waits for hivemind's first finalization without hivesense's finalizing flag set (is_finalizing = '$got')"
        rc=1
    else
        echo "ok: ensure_indexes_are_created(<block>) waits for hivemind's first finalization, finalizing flag set ($flag: the HAF has it)"
    fi

    query "update hivemind_app.hive_state set last_completed_block_num = greatest($head, 2)" > /dev/null || exit 1
    wait "$pid" || { cat "$log"; echo "FAIL: ensure_indexes_are_created($block) failed"; exit 1; }
    cat "$log"
    if [ "$(query "select to_regclass('hivesense_app.$name') is not null")" != t ]; then
        echo "FAIL: the HNSW index does not exist after ensure_indexes_are_created($block)"
        rc=1
    elif grep -qF "early" "$log"; then
        echo "FAIL: ensure_indexes_are_created($block) built as an early build"
        rc=1
    elif [ "$(finalizing f)" != f ]; then
        echo "FAIL: ensure_indexes_are_created($block) left hivesense's finalizing flag set after its build"
        rc=1
    else
        echo "ok: ensure_indexes_are_created(<block>) builds once hivemind has finalized, not as an early build, finalizing flag cleared"
    fi
    exit "$rc"
)

# The HNSW build's host gate, with hivemind live and the index dropped. While
# another session runs a plain CREATE INDEX, then a CREATE INDEX CONCURRENTLY
# (each held in its build by an index expression that sleeps, on a scratch
# table), the end-of-sync CALL ensure_indexes_are_created(<block>) waits naming
# it, with hivesense's finalizing flag set (on a HAF that has it), and builds
# once that build is cancelled, the flag cleared. A cancel of the build itself
# (held at its lock on posts_vectors) is a logged wait, not an error, and the
# build follows. verify_index_build_workers() cancels a session running a build
# under index_build_application_name() with no parallel workers, once
# min_parallel_table_scan_size 0 makes the stack's small table need them.
# hivemind's state is put back and the scratch objects dropped afterwards, pass
# or fail; the index is left built.
index_build_gate_check() (
    local saved head block name log="$out/index_build_gate.log" pid got i flag=false rc=0 command want
    saved="$(query "select (select last_completed_block_num from hivemind_app.hive_state) || ',' || current_block_num
                      from hafd.contexts where name = 'hivemind_app'")" || exit 1
    head="$(query "select coalesce(consistent_block, 0) from hafd.hive_state")" || exit 1
    restore_state() {
        query "select pg_terminate_backend(pid) from pg_stat_activity
                where application_name in ('hivesense_test_build', 'hivesense_test_lock', 'hivesense_app HNSW build')
                  and pid <> pg_backend_pid()" > /dev/null
        query "drop table if exists public.hivesense_test_build;
               drop function if exists public.hivesense_test_slow(int);
               update hivemind_app.hive_state set last_completed_block_num = ${saved%,*};
               update hafd.contexts set current_block_num = ${saved#*,} where name = 'hivemind_app'" > /dev/null
    }
    trap 'restore_state || exit 1' EXIT
    [ "$(query "select exists (select 1 from information_schema.columns
                                where table_schema = 'hafd' and table_name = 'contexts' and column_name = 'is_finalizing')")" = t ] \
        && flag=true
    finalizing() {
        if $flag; then
            query "select is_finalizing from hafd.contexts where name = 'hivesense_app'"
        else
            echo "$1"
        fi
    }
    built() {
        query "select to_regclass('hivesense_app.' || quote_ident(hivesense_app.get_hnsw_index_name())) is not null"
    }
    name="$(query "select hivesense_app.get_hnsw_index_name()")" || exit 1
    query "update hivemind_app.hive_state set last_completed_block_num = greatest($head, 2);
           update hafd.contexts set current_block_num = $head where name = 'hivemind_app';
           create function public.hivesense_test_slow(int) returns int immutable language plpgsql
               as \$\$ begin perform pg_sleep(600); return \$1; end \$\$;" > /dev/null || exit 1
    block="$(query "select hivesense_app.hivemind_committed_block()")" || exit 1

    for command in "create index" "create index concurrently"; do
        query "drop index if exists hivesense_app.$name;
               drop table if exists public.hivesense_test_build;
               create table public.hivesense_test_build(x int);
               insert into public.hivesense_test_build values (1)" > /dev/null || exit 1
        PGAPPNAME=hivesense_test_build psql "$ADMIN_URL" -q \
            -c "$command hivesense_test_build_slow on public.hivesense_test_build ((public.hivesense_test_slow(x)))" > /dev/null 2>&1 &
        for i in $(seq 40); do
            got="$(query "select count(*) from pg_stat_progress_create_index
                           where relid = 'public.hivesense_test_build'::regclass")" || exit 1
            [ "$got" = 1 ] && break
            sleep 0.5
        done
        if [ "$got" != 1 ]; then
            echo "FAIL: no $command on public.hivesense_test_build showed in pg_stat_progress_create_index"
            exit 1
        fi
        if [ "$command" = "create index" ]; then
            want="1 other index builds running (public.hivesense_test_build)"
        else
            want="1 CREATE INDEX CONCURRENTLY running (public.hivesense_test_build)"
        fi
        psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "set client_connection_check_interval = '10s'" \
            -c "call hivesense_app.ensure_indexes_are_created($block)" > "$log" 2>&1 &
        pid=$!
        for i in $(seq 40); do
            grep -qF "$want" "$log" && break
            sleep 0.5
        done
        got="$(built),$(finalizing t)" || exit 1
        if ! grep -qF "Waiting to build the HNSW index" "$log" || ! grep -qF "$want" "$log" || [ "$got" != f,t ]; then
            cat "$log"
            echo "FAIL: while another session runs $command, ensure_indexes_are_created($block) did not wait naming it ('$want') with the finalizing flag set (built,flag = $got)"
            rc=1
        else
            echo "ok: ensure_indexes_are_created(<block>) waits while another session runs $command, finalizing flag set ($flag: the HAF has it)"
        fi
        query "select pg_cancel_backend(pid) from pg_stat_activity where application_name = 'hivesense_test_build'" > /dev/null || exit 1
        wait "$pid" || { cat "$log"; echo "FAIL: ensure_indexes_are_created($block) failed after the other $command ended"; exit 1; }
        got="$(built),$(finalizing f)" || exit 1
        if [ "$got" != t,f ]; then
            cat "$log"
            echo "FAIL: once the other $command ended, ensure_indexes_are_created($block) did not build and clear the finalizing flag (built,flag = $got)"
            rc=1
        else
            echo "ok: ensure_indexes_are_created(<block>) builds once the other $command ends, finalizing flag cleared"
        fi
    done

    query "drop index hivesense_app.$name" > /dev/null || exit 1
    PGAPPNAME=hivesense_test_lock psql "$ADMIN_URL" -v ON_ERROR_STOP=on -q -c "begin" \
        -c "lock table hivesense_app.posts_vectors in row exclusive mode" -c "select pg_sleep(300)" > /dev/null 2>&1 &
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "set client_connection_check_interval = '10s'" \
        -c "call hivesense_app.ensure_indexes_are_created($block)" > "$log" 2>&1 &
    pid=$!
    for i in $(seq 60); do
        got="$(query "select wait_event_type from pg_stat_activity
                       where application_name = hivesense_app.index_build_application_name()")" || exit 1
        [ "$got" = Lock ] && break
        sleep 0.5
    done
    if [ "$got" != Lock ]; then
        cat "$log"
        echo "FAIL: no session waited at its CREATE INDEX under index_build_application_name() (wait_event_type '$got')"
        exit 1
    fi
    query "select pg_cancel_backend(pid) from pg_stat_activity
            where application_name = hivesense_app.index_build_application_name()" > /dev/null || exit 1
    for i in $(seq 40); do
        grep -qF "The HNSW build was cancelled after" "$log" && break
        sleep 0.25
    done
    query "select pg_terminate_backend(pid) from pg_stat_activity where application_name = 'hivesense_test_lock'" > /dev/null || exit 1
    wait "$pid" || { cat "$log"; echo "FAIL: ensure_indexes_are_created($block) failed after its build was cancelled"; exit 1; }
    if ! grep -qF "The HNSW build was cancelled after" "$log" || grep -qF "ERROR" "$log" || [ "$(built)" != t ]; then
        cat "$log"
        echo "FAIL: a cancel of the end-of-sync build was not a logged wait followed by the build"
        rc=1
    else
        echo "ok: a cancelled end-of-sync build logs the cancel, waits and builds, without an error"
    fi

    query "drop table if exists public.hivesense_test_build;
           create table public.hivesense_test_build(x int);
           insert into public.hivesense_test_build values (1)" > /dev/null || exit 1
    PGAPPNAME="hivesense_app HNSW build" psql "$ADMIN_URL" -q -c "set max_parallel_maintenance_workers = 0" \
        -c "create index hivesense_test_build_slow on public.hivesense_test_build ((public.hivesense_test_slow(x)))" \
        > "$log" 2>&1 &
    pid=$!
    for i in $(seq 40); do
        got="$(query "select pid from hivesense_app.building_index_build()")" || exit 1
        [ -n "$got" ] && break
        sleep 0.5
    done
    if [ -z "$got" ]; then
        echo "FAIL: building_index_build() did not find the session building under index_build_application_name()"
        exit 1
    fi
    want="$(psql "$ADMIN_URL" -v ON_ERROR_STOP=on -Atq -c "set min_parallel_table_scan_size = 0" \
        -c "select hivesense_app.index_build_min_workers(false)")" || exit 1
    got="$(psql "$ADMIN_URL" -v ON_ERROR_STOP=on -Atq -c "set min_parallel_table_scan_size = 0" \
        -c "select cancelled || '|' || message from hivesense_app.verify_index_build_workers($got)")" || exit 1
    wait "$pid"
    if [ "$want" = 0 ]; then
        echo "ok: SKIP verify_index_build_workers()'s cancel: the stack's max_parallel_workers is 0 ('$got')"
    elif ! [[ "$got" =~ ^true\|Cancelled\ the\ HNSW\ build\ \(pid\ [0-9]+\):\ it\ launched\ 0\ parallel\ workers,\ fewer\ than\ the\ $want\ it\ needs ]] \
         || ! grep -qF "canceling statement due to user request" "$log"; then
        cat "$log"
        echo "FAIL: verify_index_build_workers() of a build with no parallel workers (needing $want): '$got', expected its cancel"
        rc=1
    else
        echo "ok: verify_index_build_workers() cancels a build that launched fewer parallel workers than it needs"
    fi
    exit "$rc"
)

check_hnsw_index() {
    local name exists
    name="$(query "select hivesense_app.get_hnsw_index_name()")" || return 1
    exists="$(query "select exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                                     where c.relkind = 'i' and n.nspname = 'hivesense_app' and c.relname = '$name')")" || return 1
    if [ "$exists" != t ]; then
        echo "FAIL: HNSW index hivesense_app.$name (get_hnsw_index_name()) does not exist after ensure_indexes_are_created()"
        return 1
    fi
    echo "ok: HNSW index hivesense_app.$name exists"
}

# index_build_maintenance_work_mem() under a 1MB maintenance_work_mem (rolled
# back): the graph of 1000 vectors gets its estimate plus 10 % in MB, an empty
# graph fits 1MB, and a desired_maintenance_work_mem_gb of 0 keeps 1MB.
check_index_build_memory() {
    local got want
    got="$(psql "$ADMIN_URL" -v ON_ERROR_STOP=on -Atq \
        -c "begin" -c "set local maintenance_work_mem = '1MB'" -c "set local client_min_messages = warning" \
        -c "select hivesense_app.index_build_maintenance_work_mem(1000)
                   = ceil(hivesense_app.hnsw_graph_bytes(1000) * 1.1 / 1048576) || 'MB'" \
        -c "select hivesense_app.index_build_maintenance_work_mem(0)" \
        -c "update hivesense_app.hivesense_app_status set desired_maintenance_work_mem_gb = 0" \
        -c "select hivesense_app.index_build_maintenance_work_mem(1000)" \
        -c "rollback" | tr '\n' ' ')" || return 1
    want="t 1MB 1MB "
    if [ "$got" != "$want" ]; then
        echo "FAIL: index_build_maintenance_work_mem() under 1MB for 1000 vectors, 0 vectors, a 0 GB cap: '$got', expected '$want'"
        return 1
    fi
    echo "ok: index_build_maintenance_work_mem() sets the graph's estimate when it fits, keeps the setting otherwise"
}

# search_checks CHECK_SET: the index check, then CHECK_SET of
# .aidev/hivesense_smoke.py; each runs whichever fails.
search_checks() {
    local rc=0
    check_hnsw_index || rc=1
    check_index_build_memory || rc=1
    python3 .aidev/hivesense_smoke.py "$out" "$1" || rc=1
    return "$rc"
}

# config_is EXPECTED: the installed reduction_mode,use_reduced_embeddings,reduced_dims
config_is() {
    local got
    got="$(query "select hivesense_app.reduction_mode() || ',' || hivesense_app.use_reduced_embeddings() || ',' || hivesense_app.reduced_dims()")" || return 1
    if [ "$got" != "$1" ]; then
        echo "FAIL: installed reduction_mode,use_reduced_embeddings,reduced_dims is '$got', expected '$1'"
        return 1
    fi
    echo "ok: reduction_mode,use_reduced_embeddings,reduced_dims = $got"
}

# In a rolled-back transaction: hivemind deletes the embedded pasta post
# (900103) and the other pasta post (900105) is edited in the same block; one
# generate_embeddings_for_posts pass over that block must drop 900103's vectors
# with a tombstone that embedding_updates serves as a delete op, and re-embed
# only 900105 (900103's chunks never reach the embedding server).
deleted_post_checks() {
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "set statement_timeout = '600s'" -c "
begin;
set local session_replication_role = replica;
do \$\$
declare
    __seq_before int := (select max(sync_seq) from hivesense_app.posts_vectors);
    __uuid       text := (select sync_uuid::text from hivesense_app.hivesense_app_status where id = 1);
    __stats      record;
    __ops        text;
begin
    update hivemind_app.hive_posts set counter_deleted = 1, block_num = 106 where id = 900103;
    update hivemind_app.hive_posts set block_num = 106 where id = 900105;
    set local session_replication_role = origin;
    select * into __stats
      from hivesense_app.generate_embeddings_for_posts(hivesense_app.posts_in_range(106, 106), false, 0);
    assert __stats.processed_posts = 1 and __stats.discarded_posts = 1, format('stats of the pass: %s', __stats);
    assert not exists (select 1 from hivesense_app.posts_vectors where post_id = 900103),
        'vectors of the deleted post 900103 survived';
    assert (select bool_and(sync_seq > __seq_before) from hivesense_app.posts_vectors where post_id = 900105),
        'the edited post 900105 was not re-embedded';
    perform hivesense_app.publish_visible_sync_seq();
    select string_agg(format('%s:%s', u.op, u.permlink), ',' order by u.sync_seq) into __ops
      from hivesense_endpoints.embedding_updates(__seq_before, 100, __uuid) u;
    assert __ops = 'delete:slow-simmered-tomato-sauce-for-pasta,update:fresh-egg-pasta-with-tomato-basil-sauce',
        format('embedding_updates after the deletion: %s', __ops);
    raise notice 'deleted post checks: PASS (%)', __ops;
end
\$\$;
rollback;"
}

# In a rolled-back transaction: the sauce post's best match, the pasta post
# (900105), is deleted; posts_similar probes liveness after the re-rank and
# must drop it and refill from the remaining candidates, still returning
# result_limit posts in the order they had behind it.
similar_refill_checks() {
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "
begin;
do \$\$
declare
    __live    int[] := array(select post_id from hivesense_app.find_nearest_posts_to_post(
                         'aidev-chef', 'slow-simmered-tomato-sauce-for-pasta', 3) order by similarity_order);
    __deleted int[];
begin
    assert __live[1] = 900105 and cardinality(__live) = 3, format('similar posts while all are live: %s', __live);
    update hivemind_app.hive_posts set counter_deleted = 1 where id = 900105;
    __deleted := array(select post_id from hivesense_app.find_nearest_posts_to_post(
                     'aidev-chef', 'slow-simmered-tomato-sauce-for-pasta', 2) order by similarity_order);
    assert __deleted = __live[2:3], format('similar posts with 900105 deleted: %s, expected %s', __deleted, __live[2:3]);
    raise notice 'similar refill checks: PASS (% -> %)', __live, __deleted;
end
\$\$;
rollback;"
}

# A temp view of the full posts, for the observer aidev-witness, of every
# endpoint that returns them: posts_similar for the sauce post, posts_search for
# pasta (the sauce and pasta posts, in either order) and posts_by_ids(_query)
# for the pasta and sauce posts. Each select from it calls the endpoints anew.
FULL_POSTS_VIEW="
create temp view full_posts as
select * from (values
    ('posts_similar', 3,
     hivesense_endpoints.posts_similar('aidev-chef', 'slow-simmered-tomato-sauce-for-pasta', 0, 3, 3, 'aidev-witness')::jsonb),
    ('posts_search', 2,
     hivesense_endpoints.posts_search('a recipe for cooking pasta with homemade tomato sauce', 0, 2, 2, 'aidev-witness')::jsonb),
    ('posts_by_ids', 2,
     hivesense_endpoints.posts_by_ids('[{\"author\": \"aidev-cook\", \"permlink\": \"fresh-egg-pasta-with-tomato-basil-sauce\"},
                                        {\"author\": \"aidev-chef\", \"permlink\": \"slow-simmered-tomato-sauce-for-pasta\"}]', 0, 'aidev-witness')::jsonb),
    ('posts_by_ids_query', 2,
     hivesense_endpoints.posts_by_ids_query('[{\"author\": \"aidev-cook\", \"permlink\": \"fresh-egg-pasta-with-tomato-basil-sauce\"},
                                              {\"author\": \"aidev-chef\", \"permlink\": \"slow-simmered-tomato-sauce-for-pasta\"}]', 0, 'aidev-witness')::jsonb)
) v(endpoint, full_count, posts);"

# In a rolled-back transaction: the full posts of FULL_POSTS_VIEW on the stack's
# hivemind (no _votes_mode yet) embed active_votes; then hivemind's
# create_bridge_post_object is swapped for a stub of the nine-argument one,
# which records the mode it is called with, and the same calls must ask for
# vote-free posts (_votes_mode 1, _top_votes 0) for the observer and return the
# same posts, in the same order, with nothing else changed (posts_search's two
# equally relevant posts are compared in either order).
similar_votes_mode_checks() {
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "
begin;
$FULL_POSTS_VIEW
create temp table embedded_votes on commit drop as select * from full_posts;
do \$\$
declare
    __row record;
begin
    for __row in select * from embedded_votes loop
        assert jsonb_array_length(__row.posts) = __row.full_count, format('full %s posts: %s', __row.endpoint, __row.posts);
        assert (select bool_and(p ? 'active_votes' and not p ? 'observer_vote') from jsonb_array_elements(__row.posts) p),
            format('full %s posts without _votes_mode lack active_votes: %s', __row.endpoint, __row.posts);
    end loop;
end
\$\$;
alter function hivemind_postgrest_utilities.create_bridge_post_object(integer, record, integer, text[], boolean, boolean, jsonb)
    rename to create_bridge_post_object_embedded_votes;
create function hivemind_postgrest_utilities.create_bridge_post_object(
    _observer_id integer, _row record, _truncate_body_len integer, _reblogged_by text[], _set_is_pinned_field boolean,
    _update_reblogs_field boolean, _replies jsonb default null, _votes_mode smallint default 0, _top_votes integer default 0)
returns jsonb language plpgsql stable as \$f\$
begin
    return hivemind_postgrest_utilities.create_bridge_post_object_embedded_votes(
               _observer_id, _row, _truncate_body_len, _reblogged_by, _set_is_pinned_field, _update_reblogs_field, _replies)
           - 'active_votes'
           || jsonb_build_object('votes_mode', _votes_mode, 'top_votes', _top_votes, 'observer_id', _observer_id);
end
\$f\$;
do \$\$
declare
    __observer int := (select id from hivemind_app.hive_accounts where name = 'aidev-witness');
    __row      record;
    __before   jsonb;
    __checked  int := 0;
begin
    for __row in select * from full_posts loop
        __before := (select jsonb_agg(p - 'active_votes'
                                      order by case when ev.endpoint = 'posts_search' then p->>'permlink' end, o)
                       from embedded_votes ev, jsonb_array_elements(ev.posts) with ordinality e(p, o)
                      where ev.endpoint = __row.endpoint);
        assert (select bool_and(not p ? 'active_votes' and p->>'votes_mode' = '1' and p->>'top_votes' = '0'
                                and (p->>'observer_id')::int = __observer)
                  from jsonb_array_elements(__row.posts) p),
            format('full %s posts with _votes_mode are not vote-free for observer %s: %s', __row.endpoint, __observer, __row.posts);
        assert (select jsonb_agg(p - 'votes_mode' - 'top_votes' - 'observer_id'
                                 order by case when __row.endpoint = 'posts_search' then p->>'permlink' end, o)
                  from jsonb_array_elements(__row.posts) with ordinality e(p, o)) = __before,
            format('vote-free %s posts %s differ from %s beyond active_votes', __row.endpoint, __row.posts, __before);
        __checked := __checked + 1;
    end loop;
    assert __checked = 4, format('checked the full posts of %s endpoints, expected 4', __checked);
    raise notice 'similar votes mode checks: PASS';
end
\$\$;
rollback;"
}

# In a rolled-back transaction: the anonymous calls of every endpoint that takes
# an observer, on the stack's hivemind; then hivemind's "no account" id becomes
# -1 and then NULL (find_account_id('', false) swapped for a stub, hivemind#490)
# while account 0 becomes a real account that mutes aidev-cook, the author of the
# sauce post's best match. The anonymous calls must pass that sentinel, not 0, to
# create_bridge_post_object (stubbed to record its observer) and return what
# they returned before: account 0's mute must not reach anonymous readers,
# although it does apply to observer 0.
anonymous_observer_checks() {
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "
begin;
create temp view anonymous_calls as
select * from (values
    ('posts_similar',
     hivesense_endpoints.posts_similar('aidev-chef', 'slow-simmered-tomato-sauce-for-pasta', 0, 3, 3)::jsonb),
    ('posts_search',
     hivesense_endpoints.posts_search('a recipe for cooking pasta with homemade tomato sauce', 0, 2, 2)::jsonb),
    ('posts_by_ids',
     hivesense_endpoints.posts_by_ids('[{\"author\": \"aidev-cook\", \"permlink\": \"fresh-egg-pasta-with-tomato-basil-sauce\"},
                                        {\"author\": \"aidev-chef\", \"permlink\": \"slow-simmered-tomato-sauce-for-pasta\"}]', 0)::jsonb),
    ('posts_by_ids_query',
     hivesense_endpoints.posts_by_ids_query('[{\"author\": \"aidev-cook\", \"permlink\": \"fresh-egg-pasta-with-tomato-basil-sauce\"},
                                              {\"author\": \"aidev-chef\", \"permlink\": \"slow-simmered-tomato-sauce-for-pasta\"}]', 0)::jsonb),
    ('authors_search',
     hivesense_endpoints.authors_search('a recipe for cooking pasta with homemade tomato sauce', 3)::jsonb)
) v(endpoint, response);
create temp table anonymous_before on commit drop as select * from anonymous_calls;
do \$\$
begin
    assert (select bool_and(jsonb_path_exists(response, '\$[*] ? (@.author == \"aidev-cook\" || @ == \"aidev-cook\")'))
              from anonymous_before),
        format('anonymous calls without aidev-cook: %s', (select jsonb_object_agg(endpoint, response) from anonymous_before));
end
\$\$;
alter function hivemind_postgrest_utilities.create_bridge_post_object(integer, record, integer, text[], boolean, boolean, jsonb)
    rename to create_bridge_post_object_keyspace;
create function hivemind_postgrest_utilities.create_bridge_post_object(
    _observer_id integer, _row record, _truncate_body_len integer, _reblogged_by text[], _set_is_pinned_field boolean,
    _update_reblogs_field boolean, _replies jsonb default null)
returns jsonb language plpgsql stable as \$f\$
begin
    return hivemind_postgrest_utilities.create_bridge_post_object_keyspace(
               _observer_id, _row, _truncate_body_len, _reblogged_by, _set_is_pinned_field, _update_reblogs_field, _replies)
           || jsonb_build_object('observer_id', _observer_id);
end
\$f\$;
do \$d\$
declare
    __proc      regprocedure;
    __arguments text;
    __result    text;
begin
    select p.oid, pg_get_function_identity_arguments(p.oid), pg_get_function_result(p.oid)
      into strict __proc, __arguments, __result
      from pg_proc p
     where p.pronamespace = 'hivemind_postgrest_utilities'::regnamespace and p.proname = 'find_account_id';
    execute format('alter function %s rename to find_account_id_keyspace', __proc);
    execute format(\$s\$
        create function hivemind_postgrest_utilities.find_account_id(%s)
        returns %s language plpgsql stable as \$f\$
        begin
            if \$1 = '' then
                return nullif(current_setting('aidev.no_account'), 'null')::integer;
            end if;
            return hivemind_postgrest_utilities.find_account_id_keyspace(\$1, \$2);
        end
        \$f\$\$s\$, __arguments, __result);
end
\$d\$;
do \$\$
declare
    __columns text;
begin
    alter table hivemind_app.muted_accounts_by_id_view rename to muted_accounts_by_id_view_keyspace;
    select string_agg(case a.attname when 'observer_id' then '0' when 'muted_id' then '9105' else 'null' end
                      || '::' || format_type(a.atttypid, a.atttypmod), ', ' order by a.attnum)
      into __columns
      from pg_attribute a
     where a.attrelid = 'hivemind_app.muted_accounts_by_id_view_keyspace'::regclass and a.attnum > 0 and not a.attisdropped;
    execute format('create view hivemind_app.muted_accounts_by_id_view as'
                   ' select * from hivemind_app.muted_accounts_by_id_view_keyspace union all select %s', __columns);
end
\$\$;
do \$\$
declare
    __no_account text;
    __sentinel   int;
    __row        record;
    __before     jsonb;
    __checked    int := 0;
begin
    foreach __no_account in array array['-1', 'null'] loop
        perform set_config('aidev.no_account', __no_account, true);
        __sentinel := nullif(__no_account, 'null')::int;
        assert hivesense_app.is_anonymous_observer(__sentinel) and not hivesense_app.is_anonymous_observer(0),
            format('anonymous observer for no-account id %s: %s', __no_account, hivesense_app.anonymous_observer_id());
        assert not exists (select 1 from hivesense_app.find_nearest_posts_to_post(
                               'aidev-chef', 'slow-simmered-tomato-sauce-for-pasta', 3, 0) where post_id = 900105),
            'observer 0 sees the post of aidev-cook, which it mutes';
        for __row in select * from anonymous_calls loop
            __before := (select response from anonymous_before where endpoint = __row.endpoint);
            if __row.endpoint = 'authors_search' then
                assert __row.response = __before,
                    format('no-account id %s: anonymous authors %s, expected %s', __no_account, __row.response, __before);
            else
                assert (select bool_and(p ? 'observer_id' and (p->>'observer_id')::int is not distinct from __sentinel)
                          from jsonb_array_elements(__row.response) p),
                    format('no-account id %s: anonymous full %s posts asked hivemind for another observer: %s',
                           __no_account, __row.endpoint, __row.response);
                assert (select jsonb_agg(p - 'observer_id'
                                         order by case when __row.endpoint = 'posts_search' then p->>'permlink' end, o)
                          from jsonb_array_elements(__row.response) with ordinality e(p, o))
                       = (select jsonb_agg(p order by case when __row.endpoint = 'posts_search' then p->>'permlink' end, o)
                            from jsonb_array_elements(__before) with ordinality e(p, o)),
                    format('no-account id %s: anonymous %s posts %s differ from %s', __no_account, __row.endpoint,
                           __row.response, __before);
            end if;
            __checked := __checked + 1;
        end loop;
    end loop;
    assert __checked = 10, format('checked %s anonymous calls, expected 10', __checked);
    raise notice 'anonymous observer checks: PASS';
end
\$\$;
rollback;"
}

embed_search() {
    embed_seeded_posts "$EMBEDDING_MODEL" && early_index_build_checks && caught_up_index_build_check && index_build_gate_check && search_checks embed-search && deleted_post_checks && similar_refill_checks \
        && similar_votes_mode_checks && anonymous_observer_checks
}

VOTES_MODE_DB_HOST="${HIVESENSE_TEST_VOTES_MODE_DB_HOST:-haf-votes-mode}"

# In a rolled-back transaction on the HAF whose hivemind is real, not a stub:
# the observer (aidev-witness) has voted on the pasta post (900105), the sauce
# post's best match. The full posts of every endpoint in FULL_POSTS_VIEW must
# carry no active_votes, observer_vote with that vote's rshares and percent on
# the pasta post (null on the posts the observer did not vote on), and be
# otherwise equal, in the same order, to what hivemind's seven-argument
# create_bridge_post_object (its default votes mode) builds for the same posts,
# whose active_votes hold the observer's vote.
similar_vote_free_checks() {
    psql "$ADMIN_URL" -v ON_ERROR_STOP=on -c "
begin;
set local session_replication_role = replica;
insert into hivemind_app.hive_votes
    (post_id, voter_id, author_id, permlink_id, weight, rshares, vote_percent, last_update, block_num, is_effective)
values (900105, 9101, 9105, 900105, 1000, 123456789, 7500, '2026-01-01 00:06:00', 106, true);
set local session_replication_role = origin;
$FULL_POSTS_VIEW
do \$\$
declare
    __observer   int := (select id from hivemind_app.hive_accounts where name = 'aidev-witness');
    __voted      text := 'fresh-egg-pasta-with-tomato-basil-sauce';
    __row        record;
    __posts      jsonb;
    __seven_args jsonb;
    __checked    int := 0;
begin
    for __row in select * from full_posts loop
        __posts := __row.posts;
        select jsonb_agg(hivemind_postgrest_utilities.create_bridge_post_object(__observer, fpv, 0, null, fpv.is_pinned, true)
                         order by e.o)
          into __seven_args
          from jsonb_array_elements(__posts) with ordinality e(p, o)
          join hivemind_app.hive_accounts ha on ha.name = e.p->>'author'
          join hivemind_app.hive_permlink_data hpd on hpd.permlink = e.p->>'permlink'
          join hivemind_app.hive_posts hp on hp.author_id = ha.id and hp.permlink_id = hpd.id
         cross join lateral (select fv.*, fv.source as blacklists
                               from hivemind_app.get_full_post_view_by_id(hp.id, __observer) fv) fpv;
        assert jsonb_array_length(__posts) = __row.full_count and jsonb_array_length(__seven_args) = __row.full_count
               and jsonb_path_exists(__posts, '\$[*] ? (@.permlink == \$voted)', jsonb_build_object('voted', __voted))
               and (__row.endpoint <> 'posts_similar' or __posts->0->>'permlink' = __voted),
            format('full %s posts: %s', __row.endpoint, __posts);
        assert (select bool_and(not p ? 'active_votes' and p ? 'observer_vote') from jsonb_array_elements(__posts) p),
            format('full %s posts are not vote-free: %s', __row.endpoint, __posts);
        assert (select bool_and(case when p->>'permlink' = __voted
                                     then p->'observer_vote' = '{\"rshares\": 123456789, \"percent\": 7500}'::jsonb
                                     else p->'observer_vote' = 'null'::jsonb end)
                  from jsonb_array_elements(__posts) p),
            format('observer_vote of the full %s posts (only %s voted on): %s', __row.endpoint, __voted, __posts);
        assert (select bool_and(p ? 'active_votes' and not p ? 'observer_vote'
                                and (p->>'permlink' <> __voted
                                     or jsonb_path_exists(p->'active_votes', '\$[*] ? (@.voter == \"aidev-witness\")')))
                  from jsonb_array_elements(__seven_args) p),
            format('the seven-argument %s posts do not embed the observer''s vote in active_votes: %s', __row.endpoint, __seven_args);
        assert (select jsonb_agg(p - 'observer_vote' order by o) from jsonb_array_elements(__posts) with ordinality e(p, o))
               = (select jsonb_agg(p - 'active_votes' order by o) from jsonb_array_elements(__seven_args) with ordinality e(p, o)),
            format('vote-free %s posts %s differ from the seven-argument posts %s beyond the votes', __row.endpoint, __posts, __seven_args);
        __checked := __checked + 1;
    end loop;
    assert __checked = 4, format('checked the full posts of %s endpoints, expected 4', __checked);
    raise notice 'similar vote-free checks: PASS';
end
\$\$;
rollback;"
}

# The full-post endpoints against a hivemind that has _votes_mode: the stack's second HAF
# (haf-votes-mode), installed and embedded as embed-search does it on `haf`. It
# installs first: uninstall_app.sh fails on a database hivesense never had.
votes_mode() (
    ADMIN_URL="postgresql://haf_admin@$VOTES_MODE_DB_HOST/haf_block_log"
    HIVESENSE_TEST_USER_URL="postgresql://hivesense_user@$VOTES_MODE_DB_HOST/haf_block_log"
    trap 'exit 143' TERM INT
    wait_for_db || exit 1
    if [ "$(query "select to_regprocedure('hivemind_postgrest_utilities.create_bridge_post_object(integer, record, integer, text[], boolean, boolean, jsonb, smallint, integer)') is not null")" != t ]; then
        echo "FAIL: the hivemind on $VOTES_MODE_DB_HOST has no create_bridge_post_object with _votes_mode"
        exit 1
    fi
    echo "hivemind on $VOTES_MODE_DB_HOST: $(query "select patched_to_revision from hivemind_app.hive_db_patch_level order by level desc limit 1")"
    install && embed_seeded_posts "$EMBEDDING_MODEL" && similar_vote_free_checks
)

# Slice mode keeps no separate reduced vectors: its index and ANN search use the
# first reduced_dims() dims of posts_vectors.embedding.
embed_slice() {
    local got rc=0
    embed_seeded_posts "$SLICE_MODEL" --use-reduced-embeddings=true --reduction-mode=slice \
        --reduced-dim="$SLICE_DIM" --query-prefix="$SLICE_QUERY_PREFIX" || return 1
    config_is "slice,true,$SLICE_DIM" || return 1
    got="$(query "
        select string_agg(post_id::text, ',' order by post_id) from (
            select post_id from hivesense_app.posts_vectors
             where post_id = any('$SEEDED_POSTS'::int[])
             group by post_id
            having bool_and(vector_dims(public.subvector(embedding, 1, hivesense_app.reduced_dims())) = $SLICE_DIM
                            and vector_norm(public.subvector(embedding, 1, hivesense_app.reduced_dims())) > 0)
        ) sliced")" || return 1
    if [ "$got" != "$EMBEDDED_POSTS" ]; then
        echo "FAIL: posts with non-zero $SLICE_DIM-dim slices: '$got', expected $EMBEDDED_POSTS"
        rc=1
    else
        echo "ok: posts with non-zero $SLICE_DIM-dim slices: $got"
    fi
    search_checks embed-slice || rc=1
    return "$rc"
}

# write_pca_matrix FILE: a deterministic orthonormal 384 -> PCA_DIM projection
# (Gram-Schmidt over seeded gaussian vectors) in the JSON shape
# load_reducing_matrix reads. run_pca.py needs numpy and a real corpus: four posts
# would give a degenerate fit.
write_pca_matrix() {
    python3 - "$1" 384 "$PCA_DIM" <<'PY'
import json, math, random, sys
path, dims, rows = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
rng = random.Random(63)
basis = []
while len(basis) < rows:
    v = [rng.gauss(0, 1) for _ in range(dims)]
    for b in basis:
        dot = sum(x * y for x, y in zip(v, b))
        v = [x - dot * y for x, y in zip(v, b)]
    norm = math.sqrt(sum(x * x for x in v))
    basis.append([x / norm for x in v])
with open(path, "w") as f:
    json.dump(basis, f)
print(f"wrote a {rows}x{dims} orthonormal projection to {path}")
PY
}

embed_pca() {
    local matrix="$PWD/$out/pca-matrix.json" got rc=0
    write_pca_matrix "$matrix" || return 1
    embed_seeded_posts "$EMBEDDING_MODEL" --use-reduced-embeddings=true --reduction-mode=pca \
        --reduced-dim="$PCA_DIM" --reduced-matrix-source="$matrix" || return 1
    config_is "pca,true,$PCA_DIM" || return 1
    got="$(query "select count(*) from hivesense_app.reducing_matrix")" || return 1
    if [ "$got" != "$PCA_DIM" ]; then
        echo "FAIL: reducing_matrix has $got rows, expected $PCA_DIM"
        rc=1
    fi
    # Every chunk of a seeded post has a non-zero reduced vector of PCA_DIM dims.
    got="$(query "
        select string_agg(post_id::text, ',' order by post_id) from (
            select pv.post_id from hivesense_app.posts_vectors pv
              left join hivesense_app.posts_vectors_reduced pr using (post_id, chunk_number)
             where pv.post_id = any('$SEEDED_POSTS'::int[])
             group by pv.post_id
            having bool_and(pr.reduced_embedding is not null
                            and vector_dims(pr.reduced_embedding) = $PCA_DIM
                            and vector_norm(pr.reduced_embedding) > 0)
        ) reduced")" || return 1
    if [ "$got" != "$EMBEDDED_POSTS" ]; then
        echo "FAIL: posts with non-zero $PCA_DIM-dim reduced vectors in posts_vectors_reduced: '$got', expected $EMBEDDED_POSTS"
        rc=1
    else
        echo "ok: posts with non-zero $PCA_DIM-dim reduced vectors: $got"
    fi
    search_checks embed-pca || rc=1
    echo "== sync-apply in PCA mode"
    sync_apply || rc=1
    return "$rc"
}

# with_default_restored CMD...: CMD, then, pass or fail, reinstall as `install`
# does, so the steps after it see a fresh default installation
with_default_restored() {
    local rc=0
    "$@" || rc=$?
    echo "== restoring the default installation"
    reinstall || return 1
    return "$rc"
}

for s in "$@"; do
    case "$s" in
        shellcheck) step shellcheck run_shellcheck ;;
        sqlfluff) step sqlfluff run_sqlfluff ;;
        unit) step unit run_unit ;;
        sql-registered) step sql-registered sql_registered ;;
        stack-pins) step stack-pins stack_pins ;;
        install) step install install ;;
        events-id) step events-id events_id ;;
        install-lock) step install-lock install_lock ;;
        reinstall) step reinstall reinstall ;;
        registry) step registry registry ;;
        hivemind-reinstall) step hivemind-reinstall hivemind_role_reinstall ;;
        sync-apply) step sync-apply sync_apply ;;
        embed-search) step embed-search with_default_restored embed_search ;;
        votes-mode) step votes-mode votes_mode ;;
        embed-slice) step embed-slice with_default_restored embed_slice ;;
        embed-pca) step embed-pca with_default_restored embed_pca ;;
        api-smoke) step api-smoke python3 .aidev/hivesense_smoke.py "$out" api-smoke ;;
        *) echo "unknown step: $s" >&2; exit 2 ;;
    esac
done
python3 .aidev/junit_cases.py "$out/junit.xml" "$suite" "$cases"
exit "$status"
