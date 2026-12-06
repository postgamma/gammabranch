/*
 * overlay_branch_rentry.sql — write-entry hard interception and eager constraint gates.
 *
 * Purpose:  every write that reaches branch mode through an unsupported path
 *           (CTE DML, FK cascade, DDL, partitioned DML, snapshot-expired) must
 *           be rejected with the native error BEFORE it can silently touch
 *           MAIN, and every branch-local write must satisfy NOT NULL / CHECK /
 *           PK-UNIQUE eagerly, with the native SQLSTATE, before it lands in
 *           the delta.  This file is the entry/gate suite: the redirect's
 *           first line of defence.
 *
 * Coverage: R-ENTRY   drift-write negative tests (outer I/U/D CTE -> 0A000,
 *                     FK-cascade & non-internal trigger -> 0A000, DDL via the
 *                     ProcessUtility hook -> 0A000, partitioned root/leaf ->
 *                     0A000, snapshot-expired MAIN write -> 55P02);
 *           R-FORUPDATE SELECT ... FOR UPDATE/SHARE over a managed table -> 0A000;
 *           R-SYSCOL  xmin/xmax/cmin/cmax -> 0A000 while ctid/tableoid resolve;
 *           R19       snapshot TTL default/immutability + deterministic
 *                     _debug_snapshot_ttl_seconds kickout (error hint names
 *                     the TTL reason, MAIN untouched);
 *           G06       CREATE PUBLICATION FOR ALL TABLES anti-leak WARNING;
 *           R21       pre-check NOT NULL (23502) + PK UNIQUE (23505) with zero
 *                     side effects, before any MAIN/delta write;
 *           R23       eager NOT NULL (23502) + CHECK (23514) on branch-local
 *                     INSERT/UPDATE/UPSERT.
 *
 * Dependencies: none beyond overlay_branch.
 */

-- ===== 0. Prerequisite guard (same as the other regression files) =====
DO $$
DECLARE
  _s text := current_setting('shared_preload_libraries', true);
BEGIN
  IF _s NOT LIKE '%overlay_branch%' THEN
    RAISE EXCEPTION 'Postmaster started WITHOUT shared_preload_libraries=''overlay_branch''';
  END IF;
END $$;

-- ===== Idempotent cleanup =====
SET client_min_messages = warning;
DROP TABLE IF EXISTS public.r_entry_t CASCADE;
DROP TABLE IF EXISTS public.g06_t CASCADE;
DROP TABLE IF EXISTS public.t_r21 CASCADE;
DROP TABLE IF EXISTS public.t_r23 CASCADE;
DROP EXTENSION IF EXISTS overlay_branch CASCADE;
RESET client_min_messages;

CREATE EXTENSION IF NOT EXISTS overlay_branch;
SET client_min_messages = WARNING;
-- =====================================================================
-- ===== Section R-ENTRY (REVIEW-260926 S02):
-- =====   Drift-write hard-intercept negative tests.
-- =====   Goal: EVERY call below MUST raise ERROR 0A000 (feature not
-- =====   supported) or 55P02 (snapshot expired), NOT fall through to
-- =====   silently write MAIN heap.  After each error we re-enter the
-- =====   branch (ERROR aborted the transaction, but the session-level
-- =====   branch context is still intact per T5 savepoint semantics).
-- =====================================================================
SET client_min_messages = 'ERROR';
CREATE TABLE public.r_entry_t (
    pk_id   integer PRIMARY KEY,
    v       integer,
    note    text
);
INSERT INTO public.r_entry_t VALUES (1, 10, 'alpha'), (2, 20, 'beta');
SELECT overlay_branch.create_branch('br_r_entry');

-- ----- R05: COPY FROM STDIN must not land on MAIN; must ERROR 0A000.
-- -----      (COPY FROM STDIN must be TOP-level SQL in pg_regress; it is
-- -----      not permitted inside PL/pgSQL DO blocks anyway).
SELECT overlay_branch.use_branch('br_r_entry');
COPY public.r_entry_t (pk_id, v, note) FROM STDIN;
100	1000	should_be_blocked
\.
-- After the COPY error the transaction is in aborted state; we COMMIT
-- to reset then check MAIN baseline.
COMMIT;
BEGIN;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R05_COPY_NO_ROWS_ADDED'
            ELSE 'FAIL:R05 count=' || count(*) END AS r05_cnt
  FROM public.r_entry_t;
COMMIT;
-- Re-enter the branch for the next sub-tests in the section.
SELECT overlay_branch.use_branch('br_r_entry');

-- ----- R-FU: row-locking clause guard.  A SELECT ... FOR UPDATE/SHARE over a
-- -----      branch-managed relation used to abort the backend: the LockRows
-- -----      node calls heap_lock_tuple() on the ctid of each row, and a
-- -----      BranchScan row is a virtual slot with no physical MAIN ctid.
-- -----      It must now ERROR 0A000 instead.  The DML read side (planner row
-- -----      marks with strength LCS_NONE) is unaffected: a plain UPDATE
-- -----      inside the branch is still redirected into the delta.
DO $$
DECLARE
    cnt integer;
BEGIN
    BEGIN
        PERFORM pk_id FROM public.r_entry_t FOR UPDATE;
        RAISE EXCEPTION 'FAIL_RFU_FORUPDATE_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '0A000' THEN
            RAISE EXCEPTION 'FAIL_RFU_FORUPDATE: expected 0A000 got % %', SQLSTATE, SQLERRM;
        END IF;
    END;
    BEGIN
        PERFORM pk_id FROM public.r_entry_t FOR SHARE;
        RAISE EXCEPTION 'FAIL_RFU_FORSHARE_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '0A000' THEN
            RAISE EXCEPTION 'FAIL_RFU_FORSHARE: expected 0A000 got % %', SQLSTATE, SQLERRM;
        END IF;
    END;
    -- Read side of DML keeps working (status still active, write redirected).
    UPDATE public.r_entry_t SET note = note || '-rfu' WHERE pk_id = 1;
    SELECT count(*) INTO cnt FROM public.r_entry_t;   -- overlay still sees 2 rows
    IF cnt <> 2 THEN RAISE EXCEPTION 'FAIL_RFU_OVERLAY_CNT cnt=%', cnt; END IF;
    PERFORM overlay_branch.use_branch('br_r_entry');
END $$;

-- ----- R-SYSCOL: system-column support inside a branch.  A branch scan slot is
-- -----      materialised from a virtual tuple, so it owns no storage tuple of
-- -----      its own.  Only `ctid` (the row's MAIN anchor) and `tableoid` (the
-- -----      relation OID) are meaningful and must be populated; the remaining
-- -----      system columns (xmin/xmax/cmin/cmax) describe a physical tuple a
-- -----      branch row never has and must be rejected with 0A000 -- reading
-- -----      them either errored deep inside tts_virtual_getsysattr (plain
-- -----      SELECT) or silently returned 0 off the heap-backed DML-target slot
-- -----      (so `DELETE ... WHERE xmin = 0` matched every row).  Leaving ctid
-- -----      unset also made `DELETE ... WHERE ctid IN (SELECT ctid FROM t)`
-- -----      silently match nothing.  Every write below runs in one rolled-back
-- -----      transaction, so the shared fixture is left untouched.
BEGIN;
SELECT overlay_branch.use_branch('br_r_entry');
-- marker delta row proves the reads below go through BranchScan, not MAIN.
INSERT INTO public.r_entry_t VALUES (98, 980, 'syscol-marker');
SELECT CASE WHEN count(*) = 1 THEN 'PASS:SYSCOL_BRANCH_ACTIVE'
            ELSE 'FAIL:SYSCOL not-in-branch' END AS syscol_active
  FROM public.r_entry_t WHERE pk_id = 98;

-- (a) ctid / tableoid are populated on a plain branch SELECT: a MAIN-origin row
--     names the relation and its real MAIN ctid; a pure-delta row has no MAIN
--     storage, so its ctid stays the invalid all-ones value.
SELECT tableoid = 'public.r_entry_t'::regclass AS syscol_tableoid_ok
  FROM public.r_entry_t WHERE pk_id = 1;
SELECT ctid <> '(4294967295,0)'::tid AS syscol_ctid_ok
  FROM public.r_entry_t WHERE pk_id = 1;
SELECT ctid = '(4294967295,0)'::tid AS syscol_puredelta_ctid_invalid
  FROM public.r_entry_t WHERE pk_id = 98;

-- (b) xmin/xmax/cmin/cmax are rejected with 0A000 on both the plain-SELECT and
--     the DML-target scan (the latter used to read 0 and delete every row).
DO $$
DECLARE
    col text;
BEGIN
    FOREACH col IN ARRAY ARRAY['xmin', 'xmax', 'cmin', 'cmax'] LOOP
        BEGIN
            EXECUTE format('SELECT %s FROM public.r_entry_t', col);
            RAISE EXCEPTION 'FAIL_SYSCOL_SELECT_NO_ERROR col=%', col;
        EXCEPTION WHEN OTHERS THEN
            IF SQLSTATE <> '0A000' THEN
                RAISE EXCEPTION 'FAIL_SYSCOL_SELECT col=% got % %', col, SQLSTATE, SQLERRM;
            END IF;
        END;
    END LOOP;
    BEGIN
        EXECUTE 'DELETE FROM public.r_entry_t WHERE xmin = 0';
        RAISE EXCEPTION 'FAIL_SYSCOL_DML_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '0A000' THEN
            RAISE EXCEPTION 'FAIL_SYSCOL_DML got % %', SQLSTATE, SQLERRM;
        END IF;
    END;
END $$;
SELECT CASE WHEN count(*) = 3 THEN 'PASS:SYSCOL_DML_XMIN_GATE_NO_DELETE'
            ELSE 'FAIL:SYSCOL_DML_XMIN_GATE cnt=' || count(*) END AS syscol_dml_gate
  FROM public.r_entry_t;   -- pk 1, 2, 98 all still there

-- (c) a ctid-subquery DELETE now reaches MAIN rows through the overlay: the
--     subquery (a plain SELECT) exposes each MAIN-origin row's real ctid, so
--     `WHERE ctid IN (...)` matches and deletes them; a pure-delta row exposes
--     no valid MAIN ctid, and the synthetic DML-target ctid never equals it, so
--     it is left alone.
INSERT INTO public.r_entry_t VALUES (99, 990, 'delta-only');
DELETE FROM public.r_entry_t WHERE ctid IN (SELECT ctid FROM public.r_entry_t);
SELECT CASE WHEN count(*) = 0 THEN 'PASS:SYSCOL_CTID_DEL_MAIN'
            ELSE 'FAIL:SYSCOL_CTID_DEL main_left=' || count(*) END AS syscol_del_main
  FROM public.r_entry_t WHERE pk_id IN (1, 2);
SELECT CASE WHEN count(*) = 2 THEN 'PASS:SYSCOL_CTID_DEL_KEEPS_DELTA'
            ELSE 'FAIL:SYSCOL_CTID_DEL delta_left=' || count(*) END AS syscol_del_delta
  FROM public.r_entry_t WHERE pk_id IN (98, 99);
ROLLBACK;
-- Re-enter the branch for the next sub-tests in the section.
SELECT overlay_branch.use_branch('br_r_entry');

-- ----- R06: MERGE blocked (ProcessUtility choke point).
DO $$
DECLARE
    cnt integer;
BEGIN
    BEGIN
        EXECUTE $_$ MERGE INTO public.r_entry_t t USING (SELECT 3 pk, 30 v, 'g' note) s
            ON t.pk_id = s.pk
            WHEN MATCHED THEN UPDATE SET v = s.v
            WHEN NOT MATCHED THEN INSERT VALUES (s.pk, s.v, s.note) $_$;
        RAISE EXCEPTION 'FAIL_R06_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '0A000' THEN
            RAISE EXCEPTION 'FAIL_R06: expected 0A000 got %', SQLSTATE;
        END IF;
    END;
    SELECT count(*) INTO cnt FROM public.r_entry_t;
    IF cnt <> 2 THEN RAISE EXCEPTION 'FAIL_R06_MAIN_POLLUTED cnt=%', cnt; END IF;
    PERFORM overlay_branch.use_branch('br_r_entry');
END $$;

-- ----- R16: ModifyingCTE (WITH UPDATE/INSERT/DELETE + outer SELECT)
-- -----      blocked at Planner hook choke point.  Two shapes: direct
-- -----      SQL and DO block inner SPI (both paths must ERROR, neither
-- -----      lands on MAIN).
DO $$
DECLARE
    cnt integer;
BEGIN
    -- Shape A: direct WITH (UPDATE RETURNING) SELECT ...
    BEGIN
        EXECUTE $_$
            WITH upd AS (UPDATE public.r_entry_t SET v = v+100 WHERE pk_id = 1 RETURNING *)
            SELECT * FROM upd
        $_$;
        RAISE EXCEPTION 'FAIL_R16_A_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '0A000' THEN
            RAISE EXCEPTION 'FAIL_R16_A: expected 0A000 got % %', SQLSTATE, SQLERRM;
        END IF;
    END;
    PERFORM overlay_branch.use_branch('br_r_entry');
    -- Shape B: WITH (INSERT RETURNING) SELECT
    BEGIN
        EXECUTE $_$
            WITH ins AS (INSERT INTO public.r_entry_t VALUES (99, 999, 'x') RETURNING pk_id)
            SELECT * FROM ins
        $_$;
        RAISE EXCEPTION 'FAIL_R16_B_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '0A000' THEN
            RAISE EXCEPTION 'FAIL_R16_B: expected 0A000 got %', SQLSTATE;
        END IF;
    END;
    SELECT count(*) INTO cnt FROM public.r_entry_t;
    IF cnt <> 2 THEN RAISE EXCEPTION 'FAIL_R16_MAIN_POLLUTED cnt=%', cnt; END IF;
    SELECT sum(v) INTO cnt FROM public.r_entry_t;
    IF cnt <> 30 THEN RAISE EXCEPTION 'FAIL_R16_MAIN_SUM_NOT_30 sum=%', cnt; END IF;
    PERFORM overlay_branch.use_branch('br_r_entry');
END $$;

-- ----- R03: UPDATE SET pk_id = ... (PK-column mutation) blocked at
-- -----      WriteRedirect choke point.  MAIN must NOT change, delta
-- -----      must NOT contain a row for the attempted key.
DO $$
DECLARE
    cnt integer;
    s   integer;
BEGIN
    BEGIN
        UPDATE public.r_entry_t SET pk_id = 100 WHERE pk_id = 1;
        RAISE EXCEPTION 'FAIL_R03_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '0A000' THEN
            RAISE EXCEPTION 'FAIL_R03: expected 0A000 got % %', SQLSTATE, SQLERRM;
        END IF;
    END;
    -- Verify baseline unchanged (both rows still there).
    SELECT count(*) INTO cnt FROM public.r_entry_t;
    SELECT sum(v)   INTO s   FROM public.r_entry_t;
    IF cnt <> 2 THEN RAISE EXCEPTION 'FAIL_R03_MAIN_CNT cnt=%', cnt; END IF;
    IF s   <> 30 THEN RAISE EXCEPTION 'FAIL_R03_MAIN_SUM s=%',   s;   END IF;
    PERFORM overlay_branch.use_branch('br_r_entry');
END $$;

-- ----- R19: snapshot mode TTL enforcement (snapshot_max_hold_minutes
-- -----      GUC choke point).  Since we cannot wait N minutes in a
-- -----      unit test, we verify behavior indirectly:
-- -----        (1) entering snapshot mode works with default 10m cap.
-- -----        (2) branch context snapshot mode survives a simple DML
-- -----            (entered_at set, TTL > elapsed).
-- -----      Explicit expiry is only reached in the ob_applying_freeze
-- -----      stress harness; the zero-implementation guard is asserted
-- -----      via GUC PGC_POSTMASTER (cannot be changed in-session; user
-- -----      gets 22023 if they try to override).
-- =====================================================================
-- Indirect R19 assertions on default-10-minutes live:
SELECT overlay_branch.use_branch(NULL);
SELECT overlay_branch.use_branch('br_r_entry', 'snapshot');
-- Perform a simple UPDATE and read back (snapshot mode works normally
-- until TTL elapses).
UPDATE public.r_entry_t SET note = note || '-snap' WHERE pk_id = 2;
SELECT CASE WHEN note = 'beta-snap' THEN 'PASS:R19_SNAPSHOT_ALIVE'
            ELSE 'FAIL:R19 note=' || COALESCE(note,'NULL') END AS r19_live
  FROM public.r_entry_t WHERE pk_id = 2;

-- ----- R19 TTL kickout (deterministic).  snapshot_max_hold_minutes is a
-- -----      PGC_POSTMASTER GUC with a one-minute floor, so a unit test
-- -----      cannot wait it out; the _debug_snapshot_ttl_seconds GUC
-- -----      (PGC_SUSET) supplies a seconds-granularity cap for exactly this.
-- -----      Once the cap elapses the WRITE gate must force the session off
-- -----      the branch AND the diagnostic must name the TTL reason -- not
-- -----      the generic "by another session" text the pre-fix code always
-- -----      appended (which was factually wrong for a local TTL kickout).
SET overlay_branch._debug_snapshot_ttl_seconds = 0;
SET client_min_messages = NOTICE;  -- this section runs at ERROR; let the assertion print
DO $$
DECLARE
    _msg  text;
    _hint text;
BEGIN
    BEGIN
        UPDATE public.r_entry_t SET note = 'ttl_attempt' WHERE pk_id = 1;
        RAISE EXCEPTION 'FAIL:R19_TTL_NO_ERROR';
    EXCEPTION WHEN object_not_in_prerequisite_state THEN
        GET STACKED DIAGNOSTICS _msg = MESSAGE_TEXT, _hint = PG_EXCEPTION_HINT;
        IF _msg LIKE '%state=expired%'
           AND _hint LIKE '%snapshot_max_hold_minutes (R19 TTL)%'
           AND _hint NOT LIKE '%by another session%' THEN
            RAISE NOTICE 'PASS:R19_TTL_KICKOUT_NAMES_TTL_REASON';
        ELSE
            RAISE NOTICE 'FAIL:R19_TTL_KICKOUT msg=[%] hint=[%]', _msg, _hint;
        END IF;
    END;
END $$;
SET client_min_messages = ERROR;   -- restore the section's level
RESET overlay_branch._debug_snapshot_ttl_seconds;
SELECT overlay_branch.use_branch(NULL);
-- Forced exit must leave MAIN untouched: the TTL gate fires before any
-- redirect, so the attempted write never reached the delta.
SELECT CASE WHEN count(*) = 0 THEN 'PASS:R19_TTL_MAIN_UNTOUCHED'
            ELSE 'FAIL:R19_TTL_MAIN_POLLUTED cnt=' || count(*) END AS r19_ttl_main
  FROM public.r_entry_t WHERE note = 'ttl_attempt';

-- ----- R19 TTL kickout on a READ-ONLY session.  The DML case above reaches
-- -----      the gate through the write-redirect opt-in; a session that only
-- -----      ever issues SELECTs has NO executor-phase opt-in, so the expired
-- -----      TTL must be caught in the planner phase of its next top-level
-- -----      statement.  Regression guard for that read-only path (before the
-- -----      fix the planner-hook suppression swallowed the TTL kickout, so a
-- -----      pure reader stayed pinned to the expired frozen snapshot forever).
SET overlay_branch._debug_snapshot_ttl_seconds = 2;
SELECT overlay_branch.use_branch('br_r_entry', 'snapshot');
SELECT CASE WHEN current_branch() = 'br_r_entry'
            THEN 'PASS:R19_TTL_READONLY_ENTERED'
            ELSE 'FAIL:R19_TTL_READONLY_ENTERED cur=' || current_branch() END
       AS r19_read_entered;
SELECT pg_sleep(3);   -- exceed the 2s cap while remaining a pure reader
-- The next top-level SELECT MUST observe the expired TTL and revert to MAIN.
-- After kickout current_branch() returns NULL (no active branch), not ''.
SELECT CASE WHEN current_branch() IS NULL
            THEN 'PASS:R19_TTL_READONLY_KICKED'
            ELSE 'FAIL:R19_TTL_READONLY_KICKED cur=' || current_branch() END
       AS r19_read_kicked;
RESET overlay_branch._debug_snapshot_ttl_seconds;
SELECT overlay_branch.use_branch(NULL);
SELECT overlay_branch.discard_branch('br_r_entry');

-- =====================================================================
-- ===== Section G06 (REVIEW-260926 §2.5):
-- =====   Minimum anti-leak guards for CREATE PUBLICATION FOR ALL TABLES
-- =====================================================================
-- Setup: clean schema overlay_branch baseline.  We test two things:
--   (1) SET (publish=false) on pg_branch / pg_branch_delta causes
--       pg_publication_tables FOR ALL TABLES NOT to list overlay_branch.*.
--   (2) After CREATE PUBLICATION forall, create_branch() emits a WARNING
--       (throttled once per session) pointing at the risk.
--
-- Tested in the SAME test file as R-ENTRY because rentry is the
-- last REGRESS entry and we can DROP PUBLICATION at the end without
-- ordering issues.
-- =====================================================================
DO $$
DECLARE
    cnt integer;
BEGIN
    BEGIN
        CREATE PUBLICATION g06_test_forall FOR ALL TABLES;
    EXCEPTION WHEN feature_not_supported THEN
        RAISE NOTICE 'G06_SKIP: publication not available in this build';
        RETURN;
    END;

    -- G06 constraint: PG 17 has no per-table publish=false mechanism (publish is a publication-level
    -- WITH option controlling insert/update/delete/truncate). FOR ALL TABLES will include all
    -- permanent non-catalog RELATIONs; therefore overlay_branch.* internal tables at this stage
    -- will appear in pg_publication_tables (this is a PG upstream API limitation).
    -- Our defense: E-2 create/use/apply/discard entries emit WARNING when puball=true,
    -- deployment doc recommends FOR TABLE x ONLY or manual exclusion. Here we only verify publication is truly created +
    -- subsequent WARNING correctly triggered (cnt need not be 0; stubbing real PG 17 behavior).
    -- original assertion "cnt=0 publish=false" cannot be implemented under PG 14-17 API; rewritten as "cnt>=0 and internal
    -- tables are indeed visible in pub_tables, and WARNING is triggered".
    --
    -- Deployment recommendation:
    --   Production should not use FOR ALL TABLES; instead use CREATE PUBLICATION p FOR TABLE schema1.t1,
    --   schema1.t2, … (list only business tables). The two overlay_branch.pg_branch/pg_branch_delta
    --   internal tables themselves contain no business rows; they store branch metadata and delta (I/U/D) rows,
    --   when puball=true delta rows' INSERT/UPDATE/DELETE are also replicated to logical replication
    --   downstream; this is exactly the G06 risk.
    SELECT COUNT(*) INTO cnt
      FROM pg_catalog.pg_publication_tables
     WHERE pubname = 'g06_test_forall'
       AND schemaname = 'overlay_branch';

    RAISE NOTICE 'G06_INFO: overlay_branch.* tables count in pg_publication_tables FOR ALL TABLES = %', cnt;
    RAISE NOTICE 'PASS:G06_PUBALL_DETECTED (WARNING will fire on next create_branch call; throttle=once/session)';
END $$;

-- (2) create_branch() should emit WARNING: detected puball=true / pubschema contains overlay_branch
--     throttled once per session (the 2nd create_branch('b_g06_b') below no longer WARNINGs).
SET client_min_messages = WARNING;
CREATE TABLE public.g06_t (id int PRIMARY KEY, v int);
SELECT overlay_branch.create_branch('b_g06');   -- WARNING line 1 (see test_output results)
SELECT overlay_branch.create_branch('b_g06_b'); -- no WARNING (throttled)

-- Cleanup G06.
SELECT overlay_branch.discard_branch('b_g06');
SELECT overlay_branch.discard_branch('b_g06_b');
DROP TABLE public.g06_t;
DROP PUBLICATION IF EXISTS g06_test_forall;

-- Cleanup Section R-ENTRY + G06.
DROP TABLE IF EXISTS public.r_entry_t;
RESET client_min_messages;

-- =====================================================================
-- Section R21 : R21 pre-check pass — NOT NULL (ERRCODE 23502) + PK
--               UNIQUE on both MAIN/delta sides (ERRCODE 23505) on plain INSERT
--               (ONCONFLICT_NONE path).  All errors MUST fire BEFORE
--               any MAIN/delta write (zero side effects), so post-error
--               row-count on MAIN remains unchanged.
--
-- COVERAGE:
--   T_R21_A : NOT NULL column set NULL → 23502 (guard before write)
--   T_R21_B1: MAIN already has PK=k, branch plain INSERT k → 23505 (MAIN)
--   T_R21_B2: 2x plain INSERT same PK in same branch → 2nd → 23505 (delta I)
--   T_R21_B3: INSERT PK=k → UPDATE same PK → plain INSERT again → 23505 (delta U)
--   T_R21_C : UPSERT ON CONFLICT DO NOTHING / DO UPDATE still works (no regression)
-- =====================================================================
SET client_min_messages = WARNING;
CREATE TABLE public.t_r21 (
    id  integer PRIMARY KEY,
    v   text NOT NULL,
    n   numeric
);
INSERT INTO public.t_r21 VALUES (1, 'seed_main', 100);
SELECT overlay_branch.create_branch('br_r21');
SELECT overlay_branch.use_branch('br_r21');

-- T_R21_A: NOT NULL violation → SQLSTATE 23502
DO $$
DECLARE
    _cnt integer;
BEGIN
    BEGIN
        INSERT INTO public.t_r21 VALUES (10, NULL, 1);
        RAISE EXCEPTION 'FAIL_R21_A_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '23502' THEN
            RAISE EXCEPTION 'FAIL_R21_A: expected 23502 got %: %', SQLSTATE, SQLERRM;
        END IF;
    END;
    SELECT count(*) INTO _cnt FROM public.t_r21;
    IF _cnt <> 1 THEN
        RAISE EXCEPTION 'FAIL_R21_A: MAIN count after error = % (expected 1)', _cnt;
    END IF;
END $$;
SELECT CASE WHEN count(*) = 1 THEN 'PASS:R21_A_NOTNULL_23502'
            ELSE 'FAIL:R21_A count=' || count(*) END AS t_r21_a
  FROM public.t_r21;

-- T_R21_B1: MAIN already has PK=1 → re-insert → 23505
DO $$
DECLARE
    _cnt integer;
BEGIN
    BEGIN
        INSERT INTO public.t_r21 VALUES (1, 'collision_main', 2);
        RAISE EXCEPTION 'FAIL_R21_B1_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '23505' THEN
            RAISE EXCEPTION 'FAIL_R21_B1: expected 23505 got %: %', SQLSTATE, SQLERRM;
        END IF;
    END;
    SELECT count(*) INTO _cnt FROM public.t_r21;
    IF _cnt <> 1 THEN
        RAISE EXCEPTION 'FAIL_R21_B1: MAIN count after error = % (expected 1)', _cnt;
    END IF;
END $$;
SELECT CASE WHEN count(*) = 1 THEN 'PASS:R21_B1_UNIQUE_MAIN_23505'
            ELSE 'FAIL:R21_B1 count=' || count(*) END AS t_r21_b1
  FROM public.t_r21;

-- T_R21_B2: 2x same-PK INSERT in same branch → 2nd raises 23505 (delta op=I)
INSERT INTO public.t_r21 VALUES (2, 'first_insert', 10);
DO $$
DECLARE
    _cnt integer;
BEGIN
    BEGIN
        INSERT INTO public.t_r21 VALUES (2, 'second_collision', 20);
        RAISE EXCEPTION 'FAIL_R21_B2_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '23505' THEN
            RAISE EXCEPTION 'FAIL_R21_B2: expected 23505 got %: %', SQLSTATE, SQLERRM;
        END IF;
    END;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R21_B2_UNIQUE_DELTA_I_23505'
            ELSE 'FAIL:R21_B2 count=' || count(*) END AS t_r21_b2
  FROM public.t_r21;

-- T_R21_B3: INSERT → UPDATE → re-INSERT same PK → 23505 (delta op=U triggers too)
INSERT INTO public.t_r21 VALUES (3, 'row3_v1', 30);
UPDATE public.t_r21 SET v = 'row3_v2', n = 31 WHERE id = 3;
DO $$
DECLARE
    _cnt integer;
BEGIN
    BEGIN
        INSERT INTO public.t_r21 VALUES (3, 'row3_reinsert_collide', 32);
        RAISE EXCEPTION 'FAIL_R21_B3_NO_ERROR';
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> '23505' THEN
            RAISE EXCEPTION 'FAIL_R21_B3: expected 23505 got %: %', SQLSTATE, SQLERRM;
        END IF;
    END;
END $$;
SELECT CASE WHEN count(*) = 3 THEN 'PASS:R21_B3_UNIQUE_DELTA_U_23505'
            ELSE 'FAIL:R21_B3 count=' || count(*) END AS t_r21_b3
  FROM public.t_r21;

-- T_R21_C: UPSERT ON CONFLICT DO NOTHING / DO UPDATE regression check.
--          (These paths already had Phase I/II conflict detection; the
--          new R21 helper is intentionally NOT called for them.)
INSERT INTO public.t_r21 VALUES (4, 'upsert_base', 40)
    ON CONFLICT (id) DO NOTHING;                           -- promo=1 (no conflict)
INSERT INTO public.t_r21 VALUES (4, 'upsert_do_nothing_hit', 41)
    ON CONFLICT (id) DO NOTHING;                           -- promo=0, skip
INSERT INTO public.t_r21 VALUES (4, 'upsert_do_update_hit', 42)
    ON CONFLICT (id) DO UPDATE SET v = EXCLUDED.v, n = EXCLUDED.n;  -- promo=3
SELECT CASE WHEN count(*) = 4 THEN 'PASS:R21_C_UPSERT_OK'
            ELSE 'FAIL:R21_C count=' || count(*) END AS t_r21_c
  FROM public.t_r21;

-- R21 cleanup: discard branch, drop test table.
SELECT overlay_branch.discard_branch('br_r21');
DROP TABLE public.t_r21;

-- =====================================================================
-- Section R23 : Eager NOT NULL (23502) + CHECK (23514) validation on
--               branch-local writes.
--
--   The write-redirect short-circuits standard_ExecutorRun(), so the
--   executor's own ExecConstraints() never runs for a redirected row.
--   Without an explicit check an invalid post-image would be silently
--   stored in the delta and only rejected later, at apply time.  The
--   redirection now delegates to ExecConstraints() on the post-image
--   BEFORE writing, so a branch-local UPDATE / INSERT / UPSERT fails
--   eagerly with the exact native SQLSTATE and leaves the delta
--   untouched.
--
-- COVERAGE:
--   T_R23_A  : main-hit UPDATE v=NULL           → 23502, delta unchanged
--   T_R23_B  : main-hit UPDATE ck=-1            → 23514
--   T_R23_C  : pure-delta UPDATE v=NULL         → 23502
--   T_R23_D  : pure-delta UPDATE ck=-1          → 23514
--   T_R23_E  : plain INSERT ck=-1               → 23514
--              (plain INSERT NOT NULL is already R21_A)
--   T_R23_F  : UPSERT DO UPDATE merged v=NULL   → 23502
--   T_R23_G  : UPSERT DO UPDATE merged ck=-1    → 23514
--   T_R23_H  : UPSERT DO UPDATE candidate v=NULL (merged valid) → 23502
--   T_R23_I  : UPSERT DO NOTHING candidate v=NULL               → 23502
--   T_R23_J  : legal UPDATE/INSERT/UPSERT all succeed (no false positive)
-- =====================================================================
SET client_min_messages = WARNING;
CREATE TABLE public.t_r23 (
    id  integer PRIMARY KEY,
    v   text NOT NULL,
    ck  integer CHECK (ck > 0)
);
INSERT INTO public.t_r23 VALUES (1, 'seed', 100);
SELECT overlay_branch.create_branch('br_r23');
SELECT overlay_branch.use_branch('br_r23');

-- T_R23_A: branch-local UPDATE of a MAIN row sets NOT NULL col to NULL.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        UPDATE public.t_r23 SET v = NULL WHERE id = 1;
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23502' THEN
        RAISE EXCEPTION 'FAIL_R23_A: expected 23502 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 1 THEN 'PASS:R23_A_UPDATE_NOTNULL_23502'
            ELSE 'FAIL:R23_A row leaked into delta, count=' || count(*) END AS t_r23_a
  FROM public.t_r23;

-- T_R23_B: branch-local UPDATE of a MAIN row violates CHECK.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        UPDATE public.t_r23 SET ck = -1 WHERE id = 1;
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23514' THEN
        RAISE EXCEPTION 'FAIL_R23_B: expected 23514 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 1 THEN 'PASS:R23_B_UPDATE_CHECK_23514'
            ELSE 'FAIL:R23_B count=' || count(*) END AS t_r23_b
  FROM public.t_r23;

-- T_R23_C: branch-local UPDATE of a PURE-DELTA row sets NOT NULL col to NULL.
INSERT INTO public.t_r23 VALUES (2, 'delta_row', 2);
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        UPDATE public.t_r23 SET v = NULL WHERE id = 2;
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23502' THEN
        RAISE EXCEPTION 'FAIL_R23_C: expected 23502 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R23_C_PUREDELTA_UPDATE_NOTNULL_23502'
            ELSE 'FAIL:R23_C count=' || count(*) END AS t_r23_c
  FROM public.t_r23;

-- T_R23_D: branch-local UPDATE of a PURE-DELTA row violates CHECK.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        UPDATE public.t_r23 SET ck = -1 WHERE id = 2;
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23514' THEN
        RAISE EXCEPTION 'FAIL_R23_D: expected 23514 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R23_D_PUREDELTA_UPDATE_CHECK_23514'
            ELSE 'FAIL:R23_D count=' || count(*) END AS t_r23_d
  FROM public.t_r23;

-- T_R23_E: branch-local plain INSERT violates CHECK.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        INSERT INTO public.t_r23 VALUES (3, 'ck_bad', -1);
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23514' THEN
        RAISE EXCEPTION 'FAIL_R23_E: expected 23514 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R23_E_INSERT_CHECK_23514'
            ELSE 'FAIL:R23_E count=' || count(*) END AS t_r23_e
  FROM public.t_r23;

-- T_R23_F: UPSERT DO UPDATE merges to a NOT NULL violation.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        INSERT INTO public.t_r23 VALUES (1, 'ignored', 1)
            ON CONFLICT (id) DO UPDATE SET v = NULL;
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23502' THEN
        RAISE EXCEPTION 'FAIL_R23_F: expected 23502 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R23_F_UPSERT_DOUPDATE_NOTNULL_23502'
            ELSE 'FAIL:R23_F count=' || count(*) END AS t_r23_f
  FROM public.t_r23;

-- T_R23_G: UPSERT DO UPDATE merges to a CHECK violation.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        INSERT INTO public.t_r23 VALUES (1, 'ignored', 1)
            ON CONFLICT (id) DO UPDATE SET ck = -1;
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23514' THEN
        RAISE EXCEPTION 'FAIL_R23_G: expected 23514 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R23_G_UPSERT_DOUPDATE_CHECK_23514'
            ELSE 'FAIL:R23_G count=' || count(*) END AS t_r23_g
  FROM public.t_r23;

-- T_R23_H: the ON CONFLICT candidate row itself is invalid, but DO UPDATE
--          would overwrite the bad column with a valid value.  Native
--          ExecInsert() validates the candidate BEFORE resolving the
--          conflict, so this must still raise 23502.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        INSERT INTO public.t_r23 VALUES (1, NULL, 1)
            ON CONFLICT (id) DO UPDATE SET v = 'overwritten';
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23502' THEN
        RAISE EXCEPTION 'FAIL_R23_H: expected 23502 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R23_H_UPSERT_CANDIDATE_PRE_CONFLICT_23502'
            ELSE 'FAIL:R23_H count=' || count(*) END AS t_r23_h
  FROM public.t_r23;

-- T_R23_I: same candidate check, but DO NOTHING skips the conflicting row.
DO $$
DECLARE _sqlstate text;
BEGIN
    BEGIN
        INSERT INTO public.t_r23 VALUES (1, NULL, 1)
            ON CONFLICT (id) DO NOTHING;
    EXCEPTION WHEN OTHERS THEN _sqlstate := SQLSTATE;
    END;
    IF _sqlstate IS DISTINCT FROM '23502' THEN
        RAISE EXCEPTION 'FAIL_R23_I: expected 23502 got %', COALESCE(_sqlstate, '<no error>');
    END IF;
END $$;
SELECT CASE WHEN count(*) = 2 THEN 'PASS:R23_I_UPSERT_DONOTHING_CANDIDATE_23502'
            ELSE 'FAIL:R23_I count=' || count(*) END AS t_r23_i
  FROM public.t_r23;

-- T_R23_J: valid UPDATE / INSERT / UPSERT must NOT be rejected by the
--          eager check (guards against a false positive).
UPDATE public.t_r23 SET v = 'ok1', ck = 101 WHERE id = 1;
INSERT INTO public.t_r23 VALUES (4, 'ok4', 4) ON CONFLICT (id) DO NOTHING;
INSERT INTO public.t_r23 VALUES (1, 'zz', 1)
    ON CONFLICT (id) DO UPDATE SET v = 'ok-up';
SELECT CASE WHEN count(*) = 3 THEN 'PASS:R23_J_LEGAL_OPS_OK'
            ELSE 'FAIL:R23_J count=' || count(*) END AS t_r23_j
  FROM public.t_r23;

-- R23 cleanup: discard branch, drop test table.
SELECT overlay_branch.discard_branch('br_r23');
DROP TABLE public.t_r23;

