#!/usr/bin/env bash
# hivesense's install GRANTs on hivesense_app against another installer rewriting
# the same catalog ACL rows (pg_namespace.nspacl, pg_class.relacl):
# a second session grants on the same rows in an open transaction, the install
# GRANT blocks on it, and the second session commits. The bare GRANT then fails
# with 'tuple concurrently updated' (the negative control); through
# hivesense_app.grant_with_retry() it retries and succeeds, keeping both grants.
# A non-transient error still fails at once.
#
#   bash tests/integration/grant_retry_test.sh <postgres url of haf_admin>
#
# Needs an installed hivesense. Creates the role hivesense_grant_race and drops it.
set -euo pipefail

URL="${1:?usage: $0 <postgres url>}"
RACE_ROLE=hivesense_grant_race
HOLDER_APP=hivesense-grant-race-holder
INSTALLER_APP=hivesense-grant-race-installer
OUT="$(mktemp -d)"

query() {
    psql "$URL" -v ON_ERROR_STOP=on -Atc "$1"
}

cleanup() {
    psql "$URL" -q -c "REVOKE ALL ON SCHEMA hivesense_app FROM $RACE_ROLE" \
        -c "REVOKE ALL ON ALL TABLES IN SCHEMA hivesense_app FROM $RACE_ROLE" \
        -c "DROP ROLE IF EXISTS $RACE_ROLE" > /dev/null 2>&1 || true
    rm -rf "$OUT"
}
trap cleanup EXIT

# wait_for APPLICATION_NAME CONDITION: until that session's pg_stat_activity row matches
wait_for() {
    local _
    for _ in $(seq 100); do
        [ "$(query "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$1' AND $2")" = 1 ] && return 0
        sleep 0.05
    done
    echo "FAIL: session $1 never reached: $2"
    return 1
}

# race HOLDER_SQL INSTALLER_SQL: INSTALLER_SQL (as hivesense_owner) blocked on
# HOLDER_SQL's uncommitted rewrite of the same rows, which then commits; leaves
# the installer's output in $OUT/installer.log and returns its exit code
race() {
    local holder installer rc=0
    PGAPPNAME="$HOLDER_APP" psql "$URL" -v ON_ERROR_STOP=on -q \
        -c "BEGIN" -c "$1" -c "SELECT pg_sleep(3)" -c "COMMIT" > "$OUT/holder.log" 2>&1 &
    holder=$!
    wait_for "$HOLDER_APP" "wait_event = 'PgSleep'" || { wait "$holder" || true; return 2; }
    PGAPPNAME="$INSTALLER_APP" psql "$URL" -v ON_ERROR_STOP=on \
        -c "SET ROLE hivesense_owner" -c "$2" > "$OUT/installer.log" 2>&1 &
    installer=$!
    if ! wait_for "$INSTALLER_APP" "wait_event_type = 'Lock'"; then
        wait "$holder" "$installer" || true
        cat "$OUT/installer.log"
        return 2
    fi
    wait "$installer" || rc=$?
    if ! wait "$holder"; then
        echo "FAIL: the concurrent session's grant failed:"
        cat "$OUT/holder.log"
        return 2
    fi
    return "$rc"
}

# check_race HOLDER_SQL GRANT ACL_QUERY EXPECTED_ACL...
check_race() {
    local holder="$1" grant="$2" acl_query="$3" rc=0 acl expected
    shift 3
    echo "--- $grant"
    race "$holder" "$grant" || rc=$?
    if [ "$rc" = 0 ] || [ "$rc" = 2 ] || ! grep -q "ERROR:  tuple concurrently updated" "$OUT/installer.log"; then
        echo "FAIL: the bare GRANT under a concurrent ACL rewrite did not fail with 'tuple concurrently updated' (exit $rc):"
        cat "$OUT/installer.log"
        return 1
    fi
    echo "ok: the bare GRANT fails with 'tuple concurrently updated'"
    query "REVOKE ALL ON SCHEMA hivesense_app FROM $RACE_ROLE; REVOKE ALL ON ALL TABLES IN SCHEMA hivesense_app FROM $RACE_ROLE" > /dev/null

    rc=0
    race "$holder" "SELECT hivesense_app.grant_with_retry('${grant//\'/\'\'}')" || rc=$?
    if [ "$rc" != 0 ] || ! grep -q "NOTICE:  grant_with_retry: .* (XX000: tuple concurrently updated), attempt 2/5" "$OUT/installer.log"; then
        echo "FAIL: grant_with_retry() did not retry the collision and succeed (exit $rc):"
        cat "$OUT/installer.log"
        return 1
    fi
    acl="$(query "$acl_query")"
    for expected in "$RACE_ROLE=" "$@"; do
        if [[ "$acl" != *"$expected"* ]]; then
            echo "FAIL: after the retried GRANT the ACL lacks '$expected': $acl"
            return 1
        fi
    done
    echo "ok: grant_with_retry() retried and both grants hold: $acl"
    query "REVOKE ALL ON SCHEMA hivesense_app FROM $RACE_ROLE; REVOKE ALL ON ALL TABLES IN SCHEMA hivesense_app FROM $RACE_ROLE" > /dev/null
}

query "DROP ROLE IF EXISTS $RACE_ROLE; CREATE ROLE $RACE_ROLE" > /dev/null

SCHEMA_ACL="SELECT nspacl FROM pg_namespace WHERE nspname = 'hivesense_app'"
TABLE_ACL="SELECT relacl FROM pg_class WHERE oid = 'hivesense_app.hivesense_app_status'::regclass"
SCHEMA_HOLDER="GRANT USAGE ON SCHEMA hivesense_app TO $RACE_ROLE"
TABLES_HOLDER="GRANT SELECT ON ALL TABLES IN SCHEMA hivesense_app TO $RACE_ROLE"

# db/database_schema.sql's and scripts/install_app.sh's GRANTs on hivesense_app
check_race "$TABLES_HOLDER" "GRANT MAINTAIN ON ALL TABLES IN SCHEMA hivesense_app TO hived_group" "$TABLE_ACL" "hived_group=m"
check_race "$SCHEMA_HOLDER" "GRANT ALL ON SCHEMA hivesense_app TO hived_group" "$SCHEMA_ACL" "hived_group=UC"
check_race "$SCHEMA_HOLDER" "GRANT USAGE ON SCHEMA hivesense_app TO hivesense_user" "$SCHEMA_ACL" "hivesense_user=U"
check_race "$TABLES_HOLDER" "GRANT SELECT ON ALL TABLES IN SCHEMA hivesense_app TO hivesense_user" "$TABLE_ACL" "hivesense_user=r"

echo "--- a non-transient error"
if psql "$URL" -v ON_ERROR_STOP=on -c "SET ROLE hivesense_owner" \
    -c "SELECT hivesense_app.grant_with_retry('GRANT USAGE ON SCHEMA hivesense_app TO hivesense_no_such_role')" > "$OUT/installer.log" 2>&1 \
    || ! grep -q 'role "hivesense_no_such_role" does not exist' "$OUT/installer.log" \
    || grep -q "NOTICE:  grant_with_retry" "$OUT/installer.log"; then
    echo "FAIL: grant_with_retry() did not fail a non-transient error at once:"
    cat "$OUT/installer.log"
    exit 1
fi
echo "ok: a non-transient error fails without a retry"
echo "PASS: hivesense's install GRANTs survive a concurrent ACL rewrite"
