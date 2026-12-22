-- A GRANT rewrites catalog ACL rows (pg_namespace.nspacl for ON SCHEMA,
-- pg_class.relacl for ON ALL TABLES IN SCHEMA). When another session (another
-- app's installer, all of them starting together with the stack) updates the
-- same rows at that moment, PostgreSQL fails the GRANT with XX000 'tuple
-- concurrently updated' / 'tuple concurrently deleted' / 'cache lookup failed',
-- or with 40P01 when the two sessions take the rows in the other order. Those
-- are retried with a bounded backoff, as haf_fyp's db/cross_schema_grants.sql
-- does; any other error, and the last attempt's, is raised.
SET ROLE hivesense_owner;

CREATE OR REPLACE FUNCTION hivesense_app.grant_with_retry(_grant TEXT)
RETURNS VOID
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    __attempts CONSTANT INT := 5;
    __delay DOUBLE PRECISION;
BEGIN
    FOR __attempt IN 1..__attempts LOOP
        BEGIN
            EXECUTE _grant;
            RETURN;
        EXCEPTION WHEN internal_error OR deadlock_detected THEN
            IF __attempt = __attempts
               OR (SQLSTATE = 'XX000'
                   AND SQLERRM NOT IN ('tuple concurrently updated', 'tuple concurrently deleted')
                   AND SQLERRM NOT LIKE 'cache lookup failed%') THEN
                RAISE;
            END IF;
            __delay := 0.5 * 2 ^ (__attempt - 1);
            RAISE NOTICE 'grant_with_retry: "%" collided with a concurrent catalog update (%: %), attempt %/% in % s',
                _grant, SQLSTATE, SQLERRM, __attempt + 1, __attempts, __delay;
            PERFORM pg_sleep(__delay);
        END;
    END LOOP;
END
$$;

RESET ROLE;
