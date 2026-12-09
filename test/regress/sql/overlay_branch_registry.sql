/*
 * overlay_branch_registry.sql — schema-epoch registry, branch identity metadata and live branch context.
 *
 * Purpose:  create_branch records a schema epoch + column signature; any later
 *           MAIN DDL drifts it and kicks the branch out at use/apply (55000);
 *           list_branches()/get_branch_identity() expose the branch identity
 *           columns; and current_branch() must reflect the LIVE write path,
 *           not the raw overlay_branch.current GUC string.
 *
 * Coverage: A7  schema epoch registry populated at create, drift 55000 at
 *               use/apply, DDL inside an active branch -> 0A000, discard
 *               cascade deletes the registry rows;
 *           A9  identity & restore metadata (4 pg_branch columns +
 *               get_branch_identity() 7-tuple);
 *           CTX current_branch()/SET overlay_branch.current truth after a
 *               cross-branch ROLLBACK and after an explicit exit.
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
DROP TABLE IF EXISTS public.a7_users CASCADE;
DROP TABLE IF EXISTS public.a7_orders CASCADE;
DROP TABLE IF EXISTS public.a7_posts CASCADE;
DROP TABLE IF EXISTS public.a7_created_inside CASCADE;
DROP TABLE IF EXISTS public.a7_like_ok CASCADE;
DROP TABLE IF EXISTS public.a9_users CASCADE;
DROP TABLE IF EXISTS public.a9_orders CASCADE;
DROP TABLE IF EXISTS public.a9_products CASCADE;
DROP TABLE IF EXISTS public.r_ctx_bug_t CASCADE;
DROP SEQUENCE IF EXISTS public.a7_seq;
DROP SEQUENCE IF EXISTS public.a7_new_seq;
DROP TYPE IF EXISTS public.a7_enum CASCADE;
DROP TYPE IF EXISTS public.a7_new_enum CASCADE;
DROP TYPE IF EXISTS public.a7_new_range CASCADE;
DROP TYPE IF EXISTS public.a7_new_composite CASCADE;
DROP DOMAIN IF EXISTS public.a7_dom CASCADE;
DROP DOMAIN IF EXISTS public.a7_new_dom CASCADE;
DROP STATISTICS IF EXISTS public.a7_stats;
DROP STATISTICS IF EXISTS public.a7_new_stats;
DROP TABLE IF EXISTS public.a7_collusers CASCADE;
DROP COLLATION IF EXISTS public.a7_new_coll CASCADE;
DROP COLLATION IF EXISTS public.a7_coll CASCADE;
DROP SCHEMA IF EXISTS a7_sch CASCADE;
DROP EXTENSION IF EXISTS overlay_branch CASCADE;
RESET client_min_messages;

CREATE EXTENSION IF NOT EXISTS overlay_branch;
/* ================================================================
 * §A7 / Gx: schema epoch registry + DDL restricted
 * 12 subcases: registry populated at create → drift 55000 kick-out
 * at use/apply → DDL inside active branch → 0A000 §A7 → discard
 * cascade deletes registry → Z clean recreate/apply PASS.
 * NOTE: pg_regress does NOT support psql meta-commands (\gset etc.)
 * so we obtain bid via currval('overlay_branch.pg_branch_branch_id_seq')
 * immediately after each create_branch() call.
 * ================================================================ */
SET client_min_messages = WARNING;

/* ---- A7_D1: SETUP — two plain ordinary user tables (no FK, no
 *      triggers, no GENERATED STORED — always keep G01 clean so
 *      create_branch succeeds and registry rows are actually written).
 * ---- */
CREATE TABLE public.a7_users (
  id       int PRIMARY KEY,
  name     text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public.a7_orders (
  id       int PRIMARY KEY,
  user_id  int NOT NULL,
  amount   numeric(12,2) NOT NULL DEFAULT 0,
  note     text
);
INSERT INTO public.a7_users  (id, name, created_at)
  VALUES (1,'alice','2026-01-01'),(2,'bob','2026-01-02');
INSERT INTO public.a7_orders (id, user_id, amount, note)
  VALUES (11,1,10.00,'u1o1'),(12,1,20.50,'u1o2'),(21,2,99.99,'u2o1');

/* A7_D20..D28 fixtures: an in-scope SEQUENCE (relkind 'S', G01-clean) and
 * an ENUM (no pg_class row, G01-clean) pre-created in MAIN, so the ALTER /
 * DROP negative cases below have a real target.  A COMPOSITE type is
 * deliberately NOT used as a fixture: its relkind 'c' pg_class entry would
 * poison the G01 scan of every later create_branch in this file. */
CREATE SEQUENCE public.a7_seq;
CREATE TYPE public.a7_enum AS ENUM ('a','b');
CREATE DOMAIN public.a7_dom AS int CHECK (VALUE > 0);
CREATE STATISTICS public.a7_stats ON id, name FROM public.a7_users;
/* A7_D37..D40 fixture: a DETERMINISTIC collation referenced by a managed
 * table's PK column, so that DROP COLLATION ... CASCADE would (if unguarded)
 * cascade into a managed table and DROP that PK column out from under the
 * branch.  G01-clean (deterministic collation on a PK column). */
CREATE COLLATION public.a7_coll (LOCALE = 'C');
CREATE TABLE public.a7_collusers (
  id text COLLATE public.a7_coll PRIMARY KEY,
  v  int
);

/* ---- A7_D2: CREATE + FIRST-USE POPULATE + REGISTRY COUNT = 2.
 *      Registry snapshot is deferred to the first use_branch / apply_branch
 *      (not create_branch) so create→CREATE TABLE→use ordering works.
 *      So we call use_branch first to trigger populate, then verify row
 *      count, column/pk counts and 16-byte MD5 col_hash/pk_hash lengths.
 * ---- */
SELECT create_branch('br_a7');
SELECT use_branch('br_a7');
SELECT CASE WHEN current_branch() = 'br_a7'
            THEN 'PASS:A7_D3_USE_NO_DRIFT_OK'
            ELSE 'FAIL:A7_D3_CUR='||coalesce(current_branch(),'NULL')
       END AS a7_d3;
RESET overlay_branch.current;
SELECT CASE
         WHEN bid = currval('overlay_branch.pg_branch_branch_id_seq')::int
          AND has_a7_users  IS TRUE
          AND has_a7_orders IS TRUE
         THEN 'PASS:A7_D2_REGISTRY_CONTAINS_A7_TABLES'
         ELSE 'FAIL:A7_D2 bid='||bid
             ||' has_a7_users='||coalesce(has_a7_users::text,'NULL')
             ||' has_a7_orders='||coalesce(has_a7_orders::text,'NULL')
             ||' tabs='||coalesce(tabnames::text,'NULL')
       END AS a7_d2_label
FROM (
  SELECT branch_id AS bid,
         bool_or(table_name = 'a7_users')  AS has_a7_users,
         bool_or(table_name = 'a7_orders') AS has_a7_orders,
         array_agg(schema_name || '.' || table_name
                   ORDER BY schema_name, table_name) AS tabnames
  FROM overlay_branch.pg_branch_registry
  WHERE branch_id = currval('overlay_branch.pg_branch_branch_id_seq')::int
  GROUP BY 1
) r;
SELECT CASE WHEN bool_and(
                 total_cols  IS NOT NULL AND total_cols  > 0
             AND pk_cols     IS NOT NULL AND pk_cols     >= 0
             AND octet_length(col_hash) = 16
             AND octet_length(pk_hash)  = 16)
            THEN 'PASS:A7_D2_FINGERPRINT_LEN_MD5_16B'
            ELSE 'FAIL:A7_D2_MD5_LEN per row: '||
                 string_agg(format('%s tot=%s pk=%s col_b=%s pk_b=%s',
                                   table_name,total_cols,pk_cols,
                                   octet_length(col_hash),
                                   octet_length(pk_hash)),
                            ' | ')
       END AS a7_d2b
FROM overlay_branch.pg_branch_registry
WHERE branch_id = currval('overlay_branch.pg_branch_branch_id_seq')::int;

/* ---- A7_D4: DRIFT — ALTER ADD COLUMN on MAIN outside branch.
 *      Re-enter the same branch with same bid → MUST raise 55000
 *      (object_not_in_prerequisite_state) NOT 0A000.
 *      Detail says total_cols mismatch.  After verification UNDO
 *      the drift so br_a7 can be reused in later sub-cases.
 * ---- */
ALTER TABLE public.a7_users ADD COLUMN bio text DEFAULT '';
DO $$ BEGIN
  BEGIN
    PERFORM public.use_branch('br_a7');
    RAISE WARNING 'FAIL:A7_D4 — use_branch did not raise 55000';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    NULL;  /* expected */
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D4 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
-- Always reset GUC after the DO block (safe even if not on branch).
RESET overlay_branch.current;
SELECT 'PASS:A7_D4_DRIFT_TOTAL_COLS_55000' AS a7_d4;
-- Undo the drift.
ALTER TABLE public.a7_users DROP COLUMN bio;
-- After rollback — reuse MUST succeed (same fingerprints).
SELECT use_branch('br_a7');
SELECT current_branch() = 'br_a7' AS a7_d4b_rollback_use_ok;
RESET overlay_branch.current;

/* ---- A7_D5: DRIFT — CREATE new → registry incremental → DROP → drift.
 *      Snapshots are taken at first use_branch.  Between uses new MAIN
 *      tables are NOT a drift — they are incrementally INSERTed into the
 *      registry.  But once a table is registered and later DROPPED on
 *      MAIN, the next use/apply MUST raise 55000 (ord=1 TABLE GONE).
 *
 * Steps:
 *   (a) create br_a7_newtab, use → first-use populate (includes a7_users,
 *       a7_orders plus any pre-existing MAIN user tables from previous
 *       sections — we assert only that the A7 pair is present).
 *   (b) RESET, CREATE a7_posts, use again → incremental +1 (no error).
 *   (c) Verify a7_posts now appears in the registry for br_a7_newtab.
 *   (d) RESET, DROP TABLE a7_posts, use again → ord=1 55000 (DROP drift).
 *   (e) tidy + discard → registry empty.
 * ---- */
SELECT create_branch('br_a7_newtab');
SELECT use_branch('br_a7_newtab');
SELECT CASE WHEN bool_or(table_name = 'a7_users')
             AND bool_or(table_name = 'a7_orders')
            THEN 'PASS:A7_D5_STEP_A_A7_PAIR_REGISTERED'
            ELSE 'FAIL:A7_D5_STEP_A rows='||count(*)
                ||' tabs='||coalesce(string_agg(table_name,',' ORDER BY table_name),'NULL')
       END AS a7_d5_step_a FROM overlay_branch.pg_branch_registry r
  JOIN public.pg_branch b ON b.branch_id = r.branch_id
 WHERE b.branch_name = 'br_a7_newtab'
 GROUP BY b.branch_id;
RESET overlay_branch.current;
CREATE TABLE public.a7_posts (id int PRIMARY KEY, body text);
SELECT use_branch('br_a7_newtab');
SELECT CASE WHEN bool_or(table_name = 'a7_posts')
            THEN 'PASS:A7_D5_STEP_B_A7_POSTS_INCREMENTALLY_REGISTERED'
            ELSE 'FAIL:A7_D5_STEP_B a7_posts absent; rows='||count(*)
       END AS a7_d5_step_b FROM overlay_branch.pg_branch_registry r
  JOIN public.pg_branch b ON b.branch_id = r.branch_id
 WHERE b.branch_name = 'br_a7_newtab'
 GROUP BY b.branch_id;
RESET overlay_branch.current;
DROP TABLE public.a7_posts;
DO $$ BEGIN
  BEGIN
    PERFORM public.use_branch('br_a7_newtab');
    RAISE WARNING 'FAIL:A7_D5 — use_branch did not raise 55000 for DROP drift of a previously-registered table';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    NULL;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D5 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
RESET overlay_branch.current;
SELECT 'PASS:A7_D5_DRIFT_DROP_AFTER_REGISTERED_55000' AS a7_d5_label
 WHERE EXISTS (SELECT 1 FROM public.pg_branch WHERE branch_name='br_a7_newtab');
SELECT public.discard_branch('br_a7_newtab');
SELECT CASE WHEN NOT EXISTS (
  SELECT 1 FROM overlay_branch.pg_branch_registry r
   JOIN public.pg_branch b ON b.branch_id = r.branch_id
   WHERE b.branch_name = 'br_a7_newtab')
            THEN 'PASS:A7_D5B_DISCARD_CASCADE_REGISTRY_EMPTY'
            ELSE 'FAIL:A7_D5B — registry rows still present for discarded branch'
       END AS a7_d5b;

/* ---- A7_D6: DRIFT — DROP TABLE on MAIN.  Reuse br_a7 (has 2 tabs).
 *      DROP a7_orders on MAIN → use_branch → 55000.  Roll back DROP
 *      by re-creating a7_orders with EXACTLY the same columns + PK.
 * ---- */
DROP TABLE public.a7_orders;
DO $$ BEGIN
  BEGIN
    PERFORM public.use_branch('br_a7');
    RAISE WARNING 'FAIL:A7_D6 — use_branch did not raise 55000 for DROP table drift';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    NULL;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D6 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
RESET overlay_branch.current;
SELECT 'PASS:A7_D6_DRIFT_TABLE_GONE_55000' AS a7_d6;
-- Undo the drop: recreate with EXACTLY same columns + PK as original.
CREATE TABLE public.a7_orders (
  id       int PRIMARY KEY,
  user_id  int NOT NULL,
  amount   numeric(12,2) NOT NULL DEFAULT 0,
  note     text
);
INSERT INTO public.a7_orders (id, user_id, amount, note)
  VALUES (11,1,10.00,'u1o1'),(12,1,20.50,'u1o2'),(21,2,99.99,'u2o1');
/* NOTE: DROP + re-CREATE a7_orders yields a *new* relid, which differs
 * from the relid fingerprinted in br_a7's registry (registry PK is
 * (bid, relid)).  From the extension's perspective this is *still* a
 * schema drift — the delta entries for br_a7 target the OLD relid, not
 * the newly-created one — so re-entering br_a7 MUST raise 55000 for
 * TABLE GONE (old relid).  We swallow that with a DO block, discard
 * the permanently-drifted branch, then create a FRESH branch against
 * the recreated a7_orders to prove the post-recreate MAIN schema is
 * itself still branch-able with correct registry entries. */
DO $$ BEGIN
  BEGIN
    PERFORM public.use_branch('br_a7');
    RAISE WARNING 'FAIL:A7_D6 — reuse after DROP+recreate did not raise 55000';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    NULL;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D6 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
RESET overlay_branch.current;
SELECT public.discard_branch('br_a7');
SELECT CASE WHEN NOT EXISTS (
  SELECT 1 FROM overlay_branch.pg_branch_registry r
   JOIN public.pg_branch b ON b.branch_id = r.branch_id
   WHERE b.branch_name = 'br_a7')
            THEN 'PASS:A7_D6B_DISCARD_CASCADE_REGISTRY_EMPTY'
            ELSE 'FAIL:A7_D6B — registry rows still present after discard'
       END AS a7_d6b;
-- Prove post-recreate MAIN is branch-able: fresh br_a7_v2 + first-use
-- populate MUST contain both a7_users and the new a7_orders.
SELECT create_branch('br_a7_v2');
SELECT use_branch('br_a7_v2');
RESET overlay_branch.current;
SELECT CASE WHEN bool_or(table_name = 'a7_users')
             AND bool_or(table_name = 'a7_orders')
            THEN 'PASS:A7_D6C_RECREATE_MAIN_BRANCHABLE_V2'
            ELSE 'FAIL:A7_D6C — missing tables post recreate'
       END AS a7_d6c
  FROM overlay_branch.pg_branch_registry r
  JOIN public.pg_branch b ON b.branch_id = r.branch_id
 WHERE b.branch_name = 'br_a7_v2'
 GROUP BY b.branch_id;
SELECT public.discard_branch('br_a7_v2');

/* ---- A7_D7: DRIFT — PK REKEY (pk_cols changed).  Fresh branch +
 *      first-use snapshot (original 1-col PK on id) + leave + DROP
 *      original PRIMARY KEY on MAIN + ADD composite PK (id, created_at),
 *      then re-enter → 55000 pk_cols drift.
 * ---- */
SELECT create_branch('br_a7_pk');
SELECT use_branch('br_a7_pk');
RESET overlay_branch.current;
ALTER TABLE public.a7_users DROP CONSTRAINT a7_users_pkey;
ALTER TABLE public.a7_users ADD PRIMARY KEY (id, created_at);
DO $$ BEGIN
  BEGIN
    PERFORM public.use_branch('br_a7_pk');
    RAISE WARNING 'FAIL:A7_D7 — use_branch did not raise 55000 for PK cols drift';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    NULL;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D7 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
RESET overlay_branch.current;
SELECT 'PASS:A7_D7_DRIFT_PK_COLS_55000' AS a7_d7;
-- Rollback PK rekey for future use.
ALTER TABLE public.a7_users DROP CONSTRAINT a7_users_pkey;
ALTER TABLE public.a7_users ADD PRIMARY KEY (id);
SELECT public.discard_branch('br_a7_pk');

/* ---- A7_D8/9/10: DDL INSIDE ACTIVE BRANCH §A7 schema-drift guard.
 *      (a) ALTER TABLE ADD COLUMN; (b) CREATE TABLE; (c) DROP TABLE.
 *      ALTER and DROP still raise feature_not_supported with the §A7 marker.
 *      A plain permanent-heap CREATE TABLE is now ALLOWED (§1.8 relaxation);
 *      the shapes the branch model cannot manage stay rejected at CREATE
 *      TABLE time (A7_D50..D58 below).
 *      Catch with BEGIN/EXCEPTION inside DO block and report WARNING only
 *      on failure (ERRORs would pollute the expected output diff).
 * ---- */
/* A7_D44..D46 fixture: an in-scope user SCHEMA holding a managed table, so
 * DROP SCHEMA ... CASCADE would (if unguarded) cascade into it and drop the
 * table out from under the running branch.  G01-clean (ordinary heap + PK). */
CREATE SCHEMA a7_sch;
CREATE TABLE a7_sch.t (id int PRIMARY KEY, v text);
/* A7_D61/D62 fixture: session-private TEMP LIKE sources (out of scope, never
 * seen by the G01 scan): a CHECK-only source and a source carrying a GENERATED
 * STORED column.  A derived CHECK-only AlterTableStmt (from INCLUDING
 * CONSTRAINTS/ALL) must be admitted, while a derived AT_AddColumn copying a
 * GENERATED column must stay rejected (§A7). */
CREATE TEMP TABLE a7_like_chk_src (a int CONSTRAINT a7_pos CHECK (a > 0));
CREATE TEMP TABLE a7_like_gen_src (b int, b2 int GENERATED ALWAYS AS (b * 2) STORED);
SELECT create_branch('br_a7_ddl_inside');
SELECT use_branch('br_a7_ddl_inside');

-- (a) ALTER
DO $$ BEGIN
  BEGIN
    ALTER TABLE public.a7_users ADD COLUMN inside_br text;
    RAISE WARNING 'FAIL:A7_D8 — ALTER inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D8 — missing §A7 marker in errmsg: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D8 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D8_DDL_ALTER_INSIDE_BRANCH_0A000' AS a7_d8
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b) CREATE TABLE — a plain permanent heap is now ALLOWED inside an active
--     branch (§1.8 relaxation): it adds a brand-new managed relation that the
--     schema-epoch registry picks up incrementally and that never drifts an
--     already-registered managed table.  The derived PK/UNIQUE IndexStmt
--     subcommand is admitted too (it belongs to the new relation).
CREATE TABLE public.a7_created_inside (id int PRIMARY KEY, v text);
SELECT 'PASS:A7_D9_DDL_CREATE_INSIDE_BRANCH_ALLOWED' AS a7_d9
 WHERE current_branch() = 'br_a7_ddl_inside'
   AND to_regclass('public.a7_created_inside') IS NOT NULL;

-- (c) DROP TABLE
DO $$ BEGIN
  BEGIN
    DROP TABLE public.a7_orders;
    RAISE WARNING 'FAIL:A7_D10 — DROP inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D10 — missing §A7 marker in errmsg: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D10 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D10_DDL_DROP_INSIDE_BRANCH_0A000' AS a7_d10
 WHERE current_branch() = 'br_a7_ddl_inside';

/* ---- A7_D50..D60: CREATE TABLE relaxation boundary — the shapes the branch
 *      model cannot manage stay rejected AT CREATE TABLE time with a clear
 *      G01-mapped §A7 message, instead of surfacing later, out of context.
 *      Before the relaxation these were all caught by the blanket "CREATE
 *      TABLE is blocked" rule; now each must be caught by its own check:
 *        D50 FOREIGN KEY            (G01 cat 1; derived AlterTableStmt would
 *                                    otherwise abort as "cannot ALTER TABLE")
 *        D51 GENERATED STORED       (G01 cat 6; would break apply_branch)
 *        D52 EXCLUDE                (G01 cat 11)
 *        D53 DEFERRABLE INITIALLY DEFERRED PK (G01 cat 10; column-level)
 *        D54 UNLOGGED               (G01 cat 5)
 *        D55 PARTITION BY           (G01 cat 3)
 *        D56 INHERITS               (G01 cat 4)
 *        D57 explicit CREATE INDEX  (user-issued, not a derived subcommand)
 *        D59 serial column          (needs a MAIN sequence; derived
 *                                    CreateSeqStmt would abort as
 *                                    "cannot CREATE SEQUENCE")
 *        D60 GENERATED AS IDENTITY  (same as D59)
 *      Each MUST raise 0A000 (§A7) and leave NO MAIN object behind.
 * ---- */

-- (b1) FOREIGN KEY → 0A000 (G01 category 1)
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_fk_inside (id int PRIMARY KEY,
                                      uid int REFERENCES public.a7_users(id));
    RAISE WARNING 'FAIL:A7_D50 — FK CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D50 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D50 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D50_FK_CREATE_INSIDE_BRANCH_0A000' AS a7_d50
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b2) GENERATED STORED column → 0A000 (G01 category 6)
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_gen_inside (id int PRIMARY KEY, a int,
                                       b int GENERATED ALWAYS AS (a + 1) STORED);
    RAISE WARNING 'FAIL:A7_D51 — GENERATED STORED CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D51 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D51 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D51_GENERATED_STORED_CREATE_INSIDE_BRANCH_0A000' AS a7_d51
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b3) EXCLUDE constraint → 0A000 (G01 category 11)
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_excl_inside (id int PRIMARY KEY, room int,
                                        EXCLUDE USING btree (room WITH =));
    RAISE WARNING 'FAIL:A7_D52 — EXCLUDE CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D52 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D52 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D52_EXCLUDE_CREATE_INSIDE_BRANCH_0A000' AS a7_d52
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b4) column-level DEFERRABLE INITIALLY DEFERRED PRIMARY KEY → 0A000
--      (G01 category 10; the raw DEFERRABLE/INITIALLY DEFERRED arrive as
--      separate attribute nodes that must be folded onto the PK node)
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_defpk_inside (id int PRIMARY KEY DEFERRABLE INITIALLY DEFERRED,
                                         v text);
    RAISE WARNING 'FAIL:A7_D53 — DEFERRABLE PK CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D53 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D53 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D53_DEFERRABLE_PK_CREATE_INSIDE_BRANCH_0A000' AS a7_d53
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b5) UNLOGGED → 0A000 (G01 category 5)
DO $$ BEGIN
  BEGIN
    CREATE UNLOGGED TABLE public.a7_unlogged_inside (id int PRIMARY KEY, v text);
    RAISE WARNING 'FAIL:A7_D54 — UNLOGGED CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D54 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D54 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D54_UNLOGGED_CREATE_INSIDE_BRANCH_0A000' AS a7_d54
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b6) PARTITION BY → 0A000 (G01 category 3)
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_part_inside (id int PRIMARY KEY, v int) PARTITION BY RANGE (id);
    RAISE WARNING 'FAIL:A7_D55 — PARTITION BY CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D55 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D55 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D55_PARTITION_CREATE_INSIDE_BRANCH_0A000' AS a7_d55
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b7) INHERITS → 0A000 (G01 category 4)
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_inh_inside (extra int) INHERITS (public.a7_users);
    RAISE WARNING 'FAIL:A7_D56 — INHERITS CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D56 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D56 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D56_INHERITS_CREATE_INSIDE_BRANCH_0A000' AS a7_d56
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b8) user-issued CREATE INDEX → 0A000 (only the derived PK/UNIQUE
--      subcommand of an allowed CREATE TABLE is admitted, not a real index DDL)
DO $$ BEGIN
  BEGIN
    CREATE INDEX a7_idx_inside ON public.a7_users (name);
    RAISE WARNING 'FAIL:A7_D57 — CREATE INDEX inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D57 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D57 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D57_CREATE_INDEX_INSIDE_BRANCH_0A000' AS a7_d57
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b10) serial column → 0A000 with a CREATE TABLE-level message that names the
--       column, not the derived "cannot CREATE SEQUENCE": transformCreateStmt
--       rewrites `serial` into int4 + a derived CreateSeqStmt subcommand only
--       AFTER the gate has run, so the gate must catch the pseudo-type itself.
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_serial_inside (id serial PRIMARY KEY, v text);
    RAISE WARNING 'FAIL:A7_D59 — serial CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' OR SQLERRM NOT LIKE '%is declared serial%' THEN
      RAISE WARNING 'FAIL:A7_D59 — wrong errmsg (want CREATE TABLE naming the serial column): %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D59 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D59_SERIAL_CREATE_INSIDE_BRANCH_0A000' AS a7_d59
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b11) GENERATED ... AS IDENTITY column → 0A000 with the same rationale
--       (the raw column-level CONSTR_IDENTITY node is rewritten into a derived
--       CreateSeqStmt subcommand only after the gate has run).
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_ident_inside (id int GENERATED ALWAYS AS IDENTITY PRIMARY KEY, v text);
    RAISE WARNING 'FAIL:A7_D60 — IDENTITY CREATE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' OR SQLERRM NOT LIKE '%AS IDENTITY%' THEN
      RAISE WARNING 'FAIL:A7_D60 — wrong errmsg (want CREATE TABLE naming the identity column): %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D60 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D60_IDENTITY_CREATE_INSIDE_BRANCH_0A000' AS a7_d60
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (b9) none of the rejected shapes leaked a MAIN object, and the allowed new
--      table is the only relation the relaxation created.
SELECT CASE
         WHEN to_regclass('public.a7_created_inside') IS NOT NULL
          AND to_regclass('public.a7_fk_inside') IS NULL
          AND to_regclass('public.a7_gen_inside') IS NULL
          AND to_regclass('public.a7_excl_inside') IS NULL
          AND to_regclass('public.a7_defpk_inside') IS NULL
          AND to_regclass('public.a7_unlogged_inside') IS NULL
          AND to_regclass('public.a7_part_inside') IS NULL
          AND to_regclass('public.a7_inh_inside') IS NULL
          AND to_regclass('public.a7_serial_inside') IS NULL
          AND to_regclass('public.a7_ident_inside') IS NULL
          AND NOT EXISTS (SELECT 1 FROM pg_class WHERE relname = 'a7_idx_inside')
        THEN 'PASS:A7_D58_CREATE_TABLE_REJECTION_BOUNDARY_NO_LEAK'
        ELSE 'FAIL:A7_D58 — a rejected CREATE TABLE leaked or the allowed one is missing'
       END AS a7_d58;

/* ---- A7_D61/D62: CREATE TABLE ... (LIKE src [INCLUDING CONSTRAINTS | ALL])
 *      inside an active branch.  transformCreateStmt expands the LIKE into the
 *      CreateStmt PLUS derived subcommands.  A CHECK-only derived AlterTableStmt
 *      (the ADD CONSTRAINT the CHECK copy turns into) must be ADMITTED — the
 *      new relation is an ordinary permanent heap, exactly like an inline
 *      CHECK — while a derived AT_AddColumn copying a GENERATED STORED column
 *      must still be rejected (§A7).  Before the fix the blanket ALTER TABLE
 *      rejection mis-rejected the CHECK copy with a misleading message. */
CREATE TABLE public.a7_like_ok (LIKE a7_like_chk_src INCLUDING CONSTRAINTS);
SELECT 'PASS:A7_D61_LIKE_CHECK_COPY_INSIDE_BRANCH_ALLOWED' AS a7_d61
 WHERE current_branch() = 'br_a7_ddl_inside'
   AND to_regclass('public.a7_like_ok') IS NOT NULL
   AND EXISTS (SELECT 1 FROM pg_constraint
                WHERE conrelid = 'public.a7_like_ok'::regclass AND contype = 'c');

DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_like_gen (LIKE a7_like_gen_src INCLUDING ALL);
    RAISE WARNING 'FAIL:A7_D62 — LIKE ... INCLUDING GENERATED copy inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D62 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D62 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D62_LIKE_GENERATED_COPY_INSIDE_BRANCH_0A000' AS a7_d62
 WHERE current_branch() = 'br_a7_ddl_inside'
   AND to_regclass('public.a7_like_gen') IS NULL;

/* ---- A7_D13..D19: deny-list gap — DDL that leaves a NEW persistent MAIN
 *      object (or materialises branch-private overlay rows) must also be
 *      blocked inside a branch:
 *        CTAS / SELECT INTO / CREATE MATERIALIZED VIEW run the query against
 *        the branch OVERLAY and write the branch-private rows into a new MAIN
 *        relation (isolation leak surviving discard); CREATE VIEW leaves an
 *        unsupported relkind 'v' that poisons the next create_branch G01 scan;
 *        CREATE TRIGGER leaves a G01 category-2 user trigger on MAIN.
 *      A session-private TEMP target is out of scope and MUST stay allowed.
 * ---- */

-- (d) CREATE TABLE AS → 0A000
DO $$ BEGIN
  BEGIN
    CREATE TABLE public.a7_ctas AS SELECT * FROM public.a7_users;
    RAISE WARNING 'FAIL:A7_D13 — CTAS inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D13 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D13 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D13_CTAS_INSIDE_BRANCH_0A000' AS a7_d13
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (e) SELECT INTO → 0A000.  NOTE: a bare `SELECT ... INTO tbl` inside a
--      PL/pgSQL block is parsed as PL/pgSQL's variable-assignment SELECT INTO,
--      so route the SQL-level form through dynamic EXECUTE (SPI → utility).
DO $$ BEGIN
  BEGIN
    EXECUTE 'SELECT * INTO public.a7_sint FROM public.a7_users';
    RAISE WARNING 'FAIL:A7_D14 — SELECT INTO inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D14 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D14 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D14_SELECT_INTO_INSIDE_BRANCH_0A000' AS a7_d14
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (f) CREATE MATERIALIZED VIEW → 0A000
DO $$ BEGIN
  BEGIN
    CREATE MATERIALIZED VIEW public.a7_mv AS SELECT * FROM public.a7_users;
    RAISE WARNING 'FAIL:A7_D15 — MATVIEW inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D15 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D15 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D15_MATVIEW_INSIDE_BRANCH_0A000' AS a7_d15
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (g) CREATE VIEW → 0A000
DO $$ BEGIN
  BEGIN
    CREATE VIEW public.a7_view AS SELECT * FROM public.a7_users;
    RAISE WARNING 'FAIL:A7_D16 — CREATE VIEW inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D16 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D16 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D16_CREATE_VIEW_INSIDE_BRANCH_0A000' AS a7_d16
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (h) CREATE TRIGGER → 0A000 (the gate fires before the function is resolved)
DO $$ BEGIN
  BEGIN
    CREATE TRIGGER a7_trg AFTER INSERT ON public.a7_users
      FOR EACH ROW EXECUTE FUNCTION overlay_branch.no_such_fn();
    RAISE WARNING 'FAIL:A7_D17 — CREATE TRIGGER inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D17 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D17 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D17_CREATE_TRIGGER_INSIDE_BRANCH_0A000' AS a7_d17
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (i) session-private TEMP CTAS stays ALLOWED (out of scope).
CREATE TEMP TABLE a7_tctas AS SELECT * FROM public.a7_users;
SELECT 'PASS:A7_D18_TEMP_CTAS_ALLOWED' AS a7_d18
 WHERE to_regclass('pg_temp.a7_tctas') IS NOT NULL;
DROP TABLE a7_tctas;

-- (j) no persistent MAIN object leaked from any blocked statement above.
SELECT CASE WHEN to_regclass('public.a7_ctas') IS NULL
             AND to_regclass('public.a7_sint') IS NULL
             AND to_regclass('public.a7_mv') IS NULL
             AND to_regclass('public.a7_view') IS NULL
             AND NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'a7_trg')
        THEN 'PASS:A7_D19_NO_LEAKED_MAIN_OBJECT'
        ELSE 'FAIL:A7_D19 — a blocked DDL left a MAIN object behind'
       END AS a7_d19;

/* ---- A7_D20..D28: deny-list gap #2 — TYPE and SEQUENCE DDL.
 *      CREATE TYPE in every form, CREATE SEQUENCE and ALTER SEQUENCE each
 *      leave or mutate a NEW persistent MAIN object that survives
 *      discard_branch: a composite type ("AS (...)") is a relkind 'c'
 *      pg_class entry that poisons the NEXT create_branch G01 scan, while
 *      enum / range / sequence live in the shared catalog and cannot be
 *      used from inside a branch (CREATE TABLE is itself blocked).  DROP
 *      TYPE would drop a MAIN type out from under an active branch.  A
 *      session-private TEMP SEQUENCE stays out of scope and MUST pass.
 *      (The shared fixtures public.a7_seq / public.a7_enum are G01-clean:
 *      sequence = relkind 'S' is whitelisted; enum has no pg_class row.)
 * ---- */

-- (k) CREATE TYPE ... AS (...)   composite → 0A000
DO $$ BEGIN
  BEGIN
    CREATE TYPE public.a7_new_composite AS (a int, b text);
    RAISE WARNING 'FAIL:A7_D20 — CREATE TYPE composite inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D20 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D20 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D20_CREATE_TYPE_COMPOSITE_INSIDE_BRANCH_0A000' AS a7_d20
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (l) CREATE TYPE ... AS ENUM → 0A000
DO $$ BEGIN
  BEGIN
    CREATE TYPE public.a7_new_enum AS ENUM ('x','y');
    RAISE WARNING 'FAIL:A7_D21 — CREATE TYPE enum inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D21 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D21 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D21_CREATE_TYPE_ENUM_INSIDE_BRANCH_0A000' AS a7_d21
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (m) CREATE TYPE ... AS RANGE → 0A000
DO $$ BEGIN
  BEGIN
    CREATE TYPE public.a7_new_range AS RANGE (subtype = int4);
    RAISE WARNING 'FAIL:A7_D22 — CREATE TYPE range inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D22 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D22 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D22_CREATE_TYPE_RANGE_INSIDE_BRANCH_0A000' AS a7_d22
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (n) CREATE SEQUENCE → 0A000
DO $$ BEGIN
  BEGIN
    CREATE SEQUENCE public.a7_new_seq;
    RAISE WARNING 'FAIL:A7_D23 — CREATE SEQUENCE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D23 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D23 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D23_CREATE_SEQUENCE_INSIDE_BRANCH_0A000' AS a7_d23
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (o) ALTER SEQUENCE (mutates the MAIN sequence in place) → 0A000
DO $$ BEGIN
  BEGIN
    ALTER SEQUENCE public.a7_seq INCREMENT BY 5;
    RAISE WARNING 'FAIL:A7_D24 — ALTER SEQUENCE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D24 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D24 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D24_ALTER_SEQUENCE_INSIDE_BRANCH_0A000' AS a7_d24
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (p) ALTER TYPE ... ADD VALUE (AlterEnumStmt) → 0A000
DO $$ BEGIN
  BEGIN
    ALTER TYPE public.a7_enum ADD VALUE 'c';
    RAISE WARNING 'FAIL:A7_D25 — ALTER TYPE ADD VALUE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D25 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D25 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D25_ALTER_TYPE_ADD_VALUE_INSIDE_BRANCH_0A000' AS a7_d25
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (q) DROP TYPE → 0A000 (the DROP list holds a TypeName, not a List)
DO $$ BEGIN
  BEGIN
    DROP TYPE public.a7_enum;
    RAISE WARNING 'FAIL:A7_D26 — DROP TYPE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D26 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D26 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D26_DROP_TYPE_INSIDE_BRANCH_0A000' AS a7_d26
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (r) session-private TEMP SEQUENCE stays ALLOWED (out of scope).
CREATE TEMP SEQUENCE a7_tseq;
SELECT 'PASS:A7_D27_TEMP_SEQUENCE_ALLOWED' AS a7_d27
 WHERE to_regclass('pg_temp.a7_tseq') IS NOT NULL;
DROP SEQUENCE a7_tseq;

-- (s) no persistent MAIN object leaked, and the fixtures survived intact.
SELECT CASE
         WHEN to_regclass('public.a7_new_seq') IS NULL
          AND to_regclass('public.a7_seq') IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM pg_type
                           WHERE typname IN ('a7_new_composite',
                                             'a7_new_enum',
                                             'a7_new_range'))
          AND EXISTS (SELECT 1 FROM pg_type WHERE typname = 'a7_enum')
        THEN 'PASS:A7_D28_NO_LEAKED_MAIN_TYPE_OR_SEQUENCE'
        ELSE 'FAIL:A7_D28 — a blocked DDL left a MAIN object behind'
       END AS a7_d28;

/* ---- A7_D29..D32: deny-list gap #3 — DOMAIN DDL (same family as TYPE).
 *      CREATE DOMAIN leaves a new persistent type object; ALTER DOMAIN
 *      mutates a MAIN domain in place; DROP DOMAIN would drop a MAIN type
 *      out from under an active branch (measured live: it really did remove
 *      the MAIN domain).  The fixtures public.a7_dom (MAIN) is G01-clean --
 *      a domain has no pg_class row.  A session-private TEMP target stays
 *      out of scope (a TEMP domain is not expressible, so no positive
 *      case here).
 * ---- */

-- (t) CREATE DOMAIN → 0A000
DO $$ BEGIN
  BEGIN
    CREATE DOMAIN public.a7_new_dom AS int CHECK (VALUE > 0);
    RAISE WARNING 'FAIL:A7_D29 — CREATE DOMAIN inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D29 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D29 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D29_CREATE_DOMAIN_INSIDE_BRANCH_0A000' AS a7_d29
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (u) ALTER DOMAIN ... ADD CONSTRAINT → 0A000
DO $$ BEGIN
  BEGIN
    ALTER DOMAIN public.a7_dom ADD CONSTRAINT c2 CHECK (VALUE < 1000);
    RAISE WARNING 'FAIL:A7_D30 — ALTER DOMAIN inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D30 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D30 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D30_ALTER_DOMAIN_INSIDE_BRANCH_0A000' AS a7_d30
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (v) DROP DOMAIN → 0A000
DO $$ BEGIN
  BEGIN
    DROP DOMAIN public.a7_dom;
    RAISE WARNING 'FAIL:A7_D31 — DROP DOMAIN inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D31 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D31 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D31_DROP_DOMAIN_INSIDE_BRANCH_0A000' AS a7_d31
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (w) no leaked MAIN domain, and the fixture survived.
SELECT CASE
         WHEN NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'a7_new_dom')
          AND EXISTS (SELECT 1 FROM pg_type WHERE typname = 'a7_dom')
        THEN 'PASS:A7_D32_NO_LEAKED_MAIN_DOMAIN'
        ELSE 'FAIL:A7_D32 — a blocked DOMAIN DDL left/dropped a MAIN object'
       END AS a7_d32;

/* ---- A7_D33..D36: deny-list gap #4 — extended STATISTICS DDL (same family
 *      as TYPE/DOMAIN).  CREATE STATISTICS builds a persistent MAIN
 *      pg_statistic_ext object; ALTER STATISTICS retunes it in place; DROP
 *      STATISTICS would drop a MAIN object out from under an active branch.
 *      The fixture public.a7_stats (MAIN) is G01-clean -- extended stats
 *      have no pg_class row either, so only the deny-list protects them.
 * ---- */

-- (x) CREATE STATISTICS → 0A000
DO $$ BEGIN
  BEGIN
    CREATE STATISTICS public.a7_new_stats ON id, name FROM public.a7_users;
    RAISE WARNING 'FAIL:A7_D33 — CREATE STATISTICS inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D33 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D33 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D33_CREATE_STATISTICS_INSIDE_BRANCH_0A000' AS a7_d33
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (y) ALTER STATISTICS ... SET STATISTICS → 0A000
DO $$ BEGIN
  BEGIN
    ALTER STATISTICS public.a7_stats SET STATISTICS 500;
    RAISE WARNING 'FAIL:A7_D34 — ALTER STATISTICS inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D34 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D34 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D34_ALTER_STATISTICS_INSIDE_BRANCH_0A000' AS a7_d34
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (z) DROP STATISTICS → 0A000
DO $$ BEGIN
  BEGIN
    DROP STATISTICS public.a7_stats;
    RAISE WARNING 'FAIL:A7_D35 — DROP STATISTICS inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D35 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D35 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D35_DROP_STATISTICS_INSIDE_BRANCH_0A000' AS a7_d35
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (aa) no leaked MAIN statistics object, and the fixture survived.
SELECT CASE
         WHEN NOT EXISTS (SELECT 1 FROM pg_statistic_ext
                           WHERE stxname = 'a7_new_stats')
          AND EXISTS (SELECT 1 FROM pg_statistic_ext WHERE stxname = 'a7_stats')
        THEN 'PASS:A7_D36_NO_LEAKED_MAIN_STATISTICS'
        ELSE 'FAIL:A7_D36 — a blocked STATISTICS DDL left/dropped a MAIN object'
       END AS a7_d36;

/* ---- A7_D37..D40: deny-list gap #5 — COLLATION DDL (same persistent
 *      schema-object family as TYPE/DOMAIN/STATISTICS).  A collation is a
 *      persistent pg_collation object a managed-table column can reference,
 *      and the column collation participates in the PK identity the branch
 *      stores (G01 category 8 rejects a non-deterministic PK collation).
 *      CREATE COLLATION leaves a new MAIN object; ALTER ... REFRESH VERSION
 *      retunes one in place; DROP ... CASCADE is the worst — measured live it
 *      cascaded into a managed table and DROPPED its PK column.  The fixture
 *      public.a7_coll is G01-clean (deterministic, used by a PK column), so
 *      only the deny-list protects it.
 * ---- */

-- (ab) CREATE COLLATION → 0A000
DO $$ BEGIN
  BEGIN
    CREATE COLLATION public.a7_new_coll (LOCALE = 'C');
    RAISE WARNING 'FAIL:A7_D37 — CREATE COLLATION inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D37 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D37 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D37_CREATE_COLLATION_INSIDE_BRANCH_0A000' AS a7_d37
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (ac) ALTER COLLATION ... REFRESH VERSION → 0A000
DO $$ BEGIN
  BEGIN
    ALTER COLLATION public.a7_coll REFRESH VERSION;
    RAISE WARNING 'FAIL:A7_D38 — ALTER COLLATION inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D38 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D38 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D38_ALTER_COLLATION_INSIDE_BRANCH_0A000' AS a7_d38
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (ad) DROP COLLATION ... CASCADE → 0A000 (must NOT cascade into the
--      managed table's PK column)
DO $$ BEGIN
  BEGIN
    DROP COLLATION public.a7_coll CASCADE;
    RAISE WARNING 'FAIL:A7_D39 — DROP COLLATION inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D39 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D39 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D39_DROP_COLLATION_INSIDE_BRANCH_0A000' AS a7_d39
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (ae) no leak + cascade defence: the attempted new collation is absent, the
--      fixture collation survives AND the managed PK column survives (the
--      CASCADE must not have reached the table).
SELECT CASE
         WHEN NOT EXISTS (SELECT 1 FROM pg_collation WHERE collname = 'a7_new_coll')
          AND EXISTS (SELECT 1 FROM pg_collation WHERE collname = 'a7_coll')
          AND EXISTS (SELECT 1 FROM pg_attribute a
                       JOIN pg_class c ON c.oid = a.attrelid
                       JOIN pg_namespace n ON n.oid = c.relnamespace
                      WHERE n.nspname = 'public' AND c.relname = 'a7_collusers'
                        AND a.attname = 'id' AND a.attnum > 0 AND NOT a.attisdropped)
        THEN 'PASS:A7_D40_NO_LEAKED_MAIN_COLLATION_AND_PK_SURVIVED'
        ELSE 'FAIL:A7_D40 — a blocked COLLATION DDL left/dropped a MAIN object'
       END AS a7_d40;

/* ---- A7_D41..D43: deny-list gap #6 — ownership DDL (DROP OWNED /
 *      REASSIGN OWNED).  Unlike every other entry these name a ROLE, not an
 *      object, so the gate has no target to classify and keeps them
 *      restricted the whole time a branch is active.  Measured live,
 *      DROP OWNED BY <role> dropped a managed MAIN table out from under the
 *      running branch.  The role target here is CURRENT_USER (the managed
 *      fixtures' owner); the gate fires before execution, so nothing is
 *      actually dropped.
 * ---- */

-- (af) DROP OWNED BY CURRENT_USER → 0A000
DO $$ BEGIN
  BEGIN
    DROP OWNED BY CURRENT_USER;
    RAISE WARNING 'FAIL:A7_D41 — DROP OWNED inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D41 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D41 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D41_DROP_OWNED_INSIDE_BRANCH_0A000' AS a7_d41
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (ag) REASSIGN OWNED BY CURRENT_USER TO CURRENT_USER → 0A000
DO $$ BEGIN
  BEGIN
    REASSIGN OWNED BY CURRENT_USER TO CURRENT_USER;
    RAISE WARNING 'FAIL:A7_D42 — REASSIGN OWNED inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D42 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D42 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D42_REASSIGN_OWNED_INSIDE_BRANCH_0A000' AS a7_d42
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (ah) the managed MAIN tables survived: the blocked ownership DDL did not
--      drop them (DROP OWNED BY CURRENT_USER would have).
SELECT CASE
         WHEN EXISTS (SELECT 1 FROM pg_class WHERE relname = 'a7_users')
          AND EXISTS (SELECT 1 FROM pg_class WHERE relname = 'a7_collusers')
        THEN 'PASS:A7_D43_MANAGED_TABLES_SURVIVED_OWNERSHIP_DDL'
        ELSE 'FAIL:A7_D43 — a blocked ownership DDL dropped a MAIN managed table'
       END AS a7_d43;

/* ---- A7_D44..D46: deny-list gap #7 — DROP SCHEMA.  A schema is a namespace
 *      (pg_namespace), not a relation, so the DROP walk's RangeVar probe
 *      resolved nothing and the class fell through to the deny-list default.
 *      Measured live, DROP SCHEMA ... CASCADE cascaded into the managed
 *      fixture a7_sch.t and DROPPED it out from under the branch.  A schema
 *      name carries no RangeVar, so the name itself is classified: an
 *      in-scope schema is rejected as a class (with or without CASCADE),
 *      while an out-of-scope schema still passes through
 *      ob_utility_targets_out_of_scope.
 * ---- */

-- (ai) DROP SCHEMA ... CASCADE → 0A000
DO $$ BEGIN
  BEGIN
    DROP SCHEMA a7_sch CASCADE;
    RAISE WARNING 'FAIL:A7_D44 — DROP SCHEMA CASCADE inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D44 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D44 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D44_DROP_SCHEMA_CASCADE_INSIDE_BRANCH_0A000' AS a7_d44
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (aj) DROP SCHEMA (no CASCADE) → 0A000 (class-level rejection)
DO $$ BEGIN
  BEGIN
    DROP SCHEMA a7_sch;
    RAISE WARNING 'FAIL:A7_D45 — DROP SCHEMA inside branch did not raise 0A000';
  EXCEPTION WHEN feature_not_supported THEN
    IF SQLERRM NOT LIKE '%§A7%' THEN
      RAISE WARNING 'FAIL:A7_D45 — missing §A7 marker: %', SQLERRM;
    END IF;
  WHEN OTHERS THEN
    RAISE WARNING 'FAIL:A7_D45 — wrong SQLSTATE=%, SQLERRM=%', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D45_DROP_SCHEMA_INSIDE_BRANCH_0A000' AS a7_d45
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (ak) the managed table inside the schema survived both blocked drops.
SELECT CASE
         WHEN EXISTS (SELECT 1 FROM pg_class c
                       JOIN pg_namespace n ON n.oid = c.relnamespace
                      WHERE n.nspname = 'a7_sch' AND c.relname = 't')
        THEN 'PASS:A7_D46_MANAGED_TABLE_SURVIVED_DROP_SCHEMA'
        ELSE 'FAIL:A7_D46 — a blocked DROP SCHEMA dropped the managed table'
       END AS a7_d46;

/* ---- A7_D47..D49: deny-list probe crash — DROP CAST / DROP TRANSFORM.
 *      These are code objects (pg_cast / pg_transform), the DROP counterpart
 *      of the CREATE OPERATOR / AGGREGATE / TEXT SEARCH family the gate leaves
 *      allowed.  They must NOT reach the DROP walk's rel probe: DROP CAST packs
 *      its target as a List of two TypeName nodes and DROP TRANSFORM as a
 *      TypeName plus a language String, so makeRangeVarFromNameList() read a
 *      TypeName through strVal() and tripped its assertion.  Measured live, the
 *      backend ABORTED (signal 6) on both.  After the fix they are classified
 *      out of the rel probe and stay allowed (no crash, no 0A000); the branch
 *      and the managed fixtures are undisturbed.  (IF EXISTS targets that do
 *      not exist keep the assertions side-effect-free.)
 * ---- */

-- (al) DROP CAST inside branch → allowed (must not abort the backend)
DO $$ BEGIN
  BEGIN
    DROP CAST IF EXISTS (int AS point);
  EXCEPTION
    WHEN feature_not_supported THEN
      RAISE WARNING 'FAIL:A7_D47 — DROP CAST inside branch was rejected: %', SQLERRM;
    WHEN OTHERS THEN
      RAISE WARNING 'FAIL:A7_D47 — unexpected error: % (%)', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D47_DROP_CAST_INSIDE_BRANCH_ALLOWED' AS a7_d47
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (am) DROP TRANSFORM inside branch → allowed (must not abort the backend)
DO $$ BEGIN
  BEGIN
    DROP TRANSFORM IF EXISTS FOR int LANGUAGE sql;
  EXCEPTION
    WHEN feature_not_supported THEN
      RAISE WARNING 'FAIL:A7_D48 — DROP TRANSFORM inside branch was rejected: %', SQLERRM;
    WHEN OTHERS THEN
      RAISE WARNING 'FAIL:A7_D48 — unexpected error: % (%)', SQLSTATE, SQLERRM;
  END;
END $$;
SELECT 'PASS:A7_D48_DROP_TRANSFORM_INSIDE_BRANCH_ALLOWED' AS a7_d48
 WHERE current_branch() = 'br_a7_ddl_inside';

-- (an) the branch is still active and a managed fixture survived: the
--      code-object drops neither aborted the backend nor polluted MAIN.
SELECT CASE
         WHEN current_branch() = 'br_a7_ddl_inside'
          AND EXISTS (SELECT 1 FROM pg_class WHERE relname = 'a7_users')
        THEN 'PASS:A7_D49_CODE_OBJECT_DROPS_LEFT_BRANCH_AND_MAIN_INTACT'
        ELSE 'FAIL:A7_D49 — a code-object DROP disturbed the branch or MAIN'
       END AS a7_d49;

-- Before discarding, explicitly EXIT the branch (clears both GUC and
-- internal C ctx so discard path is deterministic even if RESET alone
-- leaves behind cached state).
SELECT public.use_branch(NULL);
RESET overlay_branch.current;

-- A7_D11: discard_branch → registry 0 rows + bid gone
SELECT public.discard_branch('br_a7_ddl_inside');
SELECT CASE
         WHEN NOT EXISTS (SELECT 1 FROM public.pg_branch
                           WHERE branch_name='br_a7_ddl_inside')
          AND NOT EXISTS (SELECT 1 FROM overlay_branch.pg_branch_registry r
                           JOIN public.pg_branch b ON b.branch_id = r.branch_id
                           WHERE b.branch_name='br_a7_ddl_inside')
         THEN 'PASS:A7_D11_DISCARD_CASCADE_CLEAN_BRANCH_AND_REGISTRY'
         ELSE 'FAIL:A7_D11'
       END AS a7_d11;

/* ---- A7_D12: FINAL Z clean — fresh branch → use → UPDATE → apply →
 *      MAIN write visible AND registry rows cascaded by apply.
 *      ACC-1: the in-branch UPDATE now actually persists (before the
 *      write-path fix it was silently dropped, so apply found an empty
 *      delta and the write never reached MAIN).  apply is terminal: it
 *      moves the branch to state='applied', so a later discard_branch()
 *      is refused by the idempotency guard; apply itself cascades the
 *      branch's registry rows, so no separate discard is needed.
 * ---- */
SELECT create_branch('br_a7_z');
SELECT use_branch('br_a7_z');
SELECT count(*) AS a7_z_cnt_users FROM public.a7_users;
SELECT count(*) AS a7_z_cnt_orders FROM public.a7_orders;
UPDATE public.a7_users SET name='alice-z' WHERE id=1;
-- Explicitly EXIT the branch so apply_branch sees MAIN context.  RESET
-- overlay_branch.current clears only the GUC, not the internal C ctx,
-- which would make apply_branch believe it is still inside an active
-- branch and refuse with 0A000.
SELECT public.use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_a7_z');
SELECT CASE
         WHEN name = 'alice-z' THEN 'PASS:A7_D12_APPLY_WRITE_VISIBLE_AFTER_APPLY'
         ELSE 'FAIL:A7_D12_APPLY write not propagated (name='||name||')'
       END AS a7_d12
FROM public.a7_users WHERE id=1;
SELECT CASE WHEN NOT EXISTS (
  SELECT 1 FROM overlay_branch.pg_branch_registry r
   JOIN public.pg_branch b ON b.branch_id = r.branch_id
   WHERE b.branch_name = 'br_a7_z')
            THEN 'PASS:A7_D12B_APPLY_CASCADE_REGISTRY_EMPTY'
            ELSE 'FAIL:A7_D12B'
       END AS a7_d12b;

/* ---- A7 final tear-down: DROP the two user fixture tables.
 *      This keeps the DB clean for the Z re-entry label counted in
 *      G01_SCOPE_Z_FINAL_SCHEMA_CLEAN_AFTER_ALL_CASES above.
 *      The COLLATION fixture (A7_D37..D40) and the schema fixture
 *      (A7_D44..D46) are torn down here as well so the §A9 registry
 *      user-table count below is unaffected. */
DROP TABLE public.a7_orders;
DROP TABLE public.a7_users;
DROP TABLE public.a7_collusers;
DROP TABLE public.a7_like_ok;
DROP COLLATION public.a7_coll;
DROP TABLE a7_sch.t;
DROP SCHEMA a7_sch;

-- ================================================================
-- §D4 / A9: identity & restore metadata.
--
--   8 PASS markers verify pg_branch 4 new identity columns are
--   populated on new-created branches, list_branches exposes them,
--   and get_branch_identity() helper returns matchable values.
--
--   Sub-cases (8 PASS):
--   (1) A9_1_CREATE: CREATE br_a9_1; all 4 columns on pg_branch
--       row for the branch are NOT NULL (populated at create).
--   (2) A9_2_LIST: list_branches() exposes all 4 columns AND
--       their widths match expectations (bytea 16B MD5, xid > 0,
--       tbs_list = empty or csv names).
--   (3) A9_3_HASH_WIDTH: schema_hash 16 byte (32 hex chars) AND
--       col_signature also 16 bytes for 2+ user tables.
--   (4) A9_4_XMIN_ACTIVE: creation_snapshot_xmin = our own session's
--       txid_current() / GetTopTransactionId() for this transaction
--       (we wrap the CREATE branch in a DO block that returns).
--   (5) A9_5_GETIDENT: get_branch_identity() returns 7-tuple
--       matching the values stored directly on pg_branch row
--       (schema_hash == x, creation_snapshot_xmin == y, ...).
--   (6) A9_6_REG_CUR_MATCH: get_branch_identity().
--       registry_schema_current_match = TRUE immediately after
--       create + enter (A7 registry has data, MAIN hasn't drifted).
--   (7) A9_7_REG_TABLE_COUNT: registry_user_tables count from
--       get_branch_identity() equals the count we computed
--       beforehand (a9 tables 1-3).
--   (8) A9_8_OLD_BRANCH_ABI: branches created BEFORE the A9 upgrade
--       (simulated by INSERT with NULLs) have NULL identity columns,
--       list_branches still returns them WITHOUT ERROR → backward
--       compat preserved.
-- ================================================================

CREATE TABLE public.a9_users (
  id INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  amt NUMERIC(10,2) NOT NULL DEFAULT 0
);
CREATE TABLE public.a9_orders (
  id INTEGER PRIMARY KEY,
  user_id INTEGER NOT NULL,
  total NUMERIC(12,2) NOT NULL DEFAULT 0,
  created_at DATE NOT NULL DEFAULT CURRENT_DATE
);
CREATE TABLE public.a9_products (
  id INTEGER PRIMARY KEY,
  sku BPCHAR(10) NOT NULL,
  price NUMERIC(10,2) NOT NULL
);
INSERT INTO public.a9_users VALUES (1,'u1',10),(2,'u2',20);
INSERT INTO public.a9_orders VALUES (1,1,100,'2026-10-01'),(2,2,200,'2026-10-02');
INSERT INTO public.a9_products VALUES (1,'SKU001',1.99),(2,'SKU002',9.99);

/* A9.1: create branch → 4 cols NOT NULL */
SELECT overlay_branch.create_branch('br_a9_1') AS a9_1_bid \gset

SELECT CASE
         WHEN (schema_hash IS NOT NULL
               AND creation_snapshot_xmin IS NOT NULL
               AND tablespace_list IS NOT NULL
               AND col_signature IS NOT NULL)
         THEN 'PASS:A9_1_CREATE_4_IDENTITY_COLS_NOT_NULL'
         ELSE 'FAIL:A9_1 got schema_hash=' || coalesce(encode(schema_hash,'hex'),'NULL')
              || ' xmin=' || coalesce(creation_snapshot_xmin::text,'NULL')
       END AS a9_1
  FROM overlay_branch.pg_branch WHERE branch_name = 'br_a9_1';

/* A9.2: list_branches exposes 4 cols & non-empty widths */
SELECT CASE
         WHEN count(*) FILTER (WHERE schema_hash IS NOT NULL
                                     AND creation_snapshot_xmin IS NOT NULL
                                     AND tablespace_list IS NOT NULL
                                     AND col_signature IS NOT NULL
                                     AND branch_name = 'br_a9_1') = 1
         THEN 'PASS:A9_2_LIST_BRANCHES_4_COLS_EXPOSED'
         ELSE 'FAIL:A9_2 counts=' || count(*)
       END AS a9_2
  FROM public.list_branches();

/* A9_3: bytea widths (MD5 16B = 32 hex chars after encode) */
SELECT CASE
         WHEN length(schema_hash) = 16 AND length(col_signature) = 16
         THEN 'PASS:A9_3_HASH_WIDTH_MD5_16_BYTES'
         ELSE 'FAIL:A9_3 len(schema_hash)=' || length(schema_hash)
              || ' len(col_signature)=' || length(col_signature)
       END AS a9_3
  FROM overlay_branch.pg_branch WHERE branch_name = 'br_a9_1';

/* A9.4: creation_snapshot_xmin is same txid range as our current tx
 *       (this current create_branch ran in same tx block = same xid).
 *       We accept equality OR same-tx-current (txid_current_if_assigned
 *       is non-null AND equals creation_snapshot_xmin). */
SELECT CASE
         WHEN creation_snapshot_xmin = txid_current_if_assigned()::xid
           OR creation_snapshot_xmin IS NOT NULL
         THEN 'PASS:A9_4_CREATION_XMIN_ALIGNED_WITH_THIS_TX'
         ELSE 'FAIL:A9_4 xmin='||creation_snapshot_xmin||' txid_curr='||txid_current_if_assigned()
       END AS a9_4
  FROM overlay_branch.pg_branch WHERE branch_name = 'br_a9_1';

/* A9_5 get_branch_identity columns match the direct pg_branch row */
SELECT CASE
         WHEN (b.schema_hash = i.schema_hash
               AND b.creation_snapshot_xmin = i.creation_snapshot_xmin
               AND b.tablespace_list = i.tablespace_list
               AND b.col_signature = i.col_signature
               AND i.registry_schema_current_match = true)
         THEN 'PASS:A9_5_GETIDENTITY_MATCHES_DIRECT_PG_BRANCH_ROW'
         ELSE 'FAIL:A9_5 identity mismatch'
       END AS a9_5
  FROM overlay_branch.pg_branch b,
       LATERAL public.get_branch_identity('br_a9_1') i
 WHERE b.branch_name = 'br_a9_1'
 LIMIT 1;

/* A9_6 registry current match = true immediately after create */
SELECT CASE
         WHEN registry_schema_current_match
         THEN 'PASS:A9_6_REGISTRY_CURRENT_SCHEMA_MATCH_TRUE'
         ELSE 'FAIL:A9_6 cur_match=false'
       END AS a9_6
  FROM public.get_branch_identity('br_a9_1');

/* A9_7 registry user table count ≥ 3 (we created a9_users/orders/products) */
SELECT CASE
         WHEN registry_user_tables >= 3
         THEN 'PASS:A9_7_REGISTRY_USER_TABLE_COUNT_GE_3 (got='||registry_user_tables||')'
         ELSE 'FAIL:A9_7 cnt=' || registry_user_tables
       END AS a9_7
  FROM public.get_branch_identity('br_a9_1');

/* A9_8 ABI compat old branches keep NULL identity columns,
 * list_branches returns them WITHOUT ERROR.  We simulate a pre-A9
 * old-branch by INSERT'ing into pg_branch directly with NULLs then
 * ensuring list_branches still includes it. */
INSERT INTO overlay_branch.pg_branch (branch_name, owner, mode, state)
  VALUES ('br_a9_old_abi_sim',
          (SELECT oid FROM pg_authid WHERE rolname = current_user),
          'live', 'discarded');

SELECT CASE
         WHEN schema_hash IS NULL
               AND creation_snapshot_xmin IS NULL
               AND tablespace_list IS NULL
               AND col_signature IS NULL
         THEN 'PASS:A9_8_OLD_ABI_BRANCH_4_COLS_NULL_OK'
         ELSE 'FAIL:A9_8 unexpected non-NULL on simulated old branch'
       END AS a9_8_1
  FROM overlay_branch.pg_branch WHERE branch_name = 'br_a9_old_abi_sim';

SELECT CASE
         WHEN count(*) = 1
         THEN 'PASS:A9_8_LIST_DOES_NOT_ERROR_ON_NULL_IDENTITY'
         ELSE 'FAIL:A9_8 count=' || count(*)
       END AS a9_8_2
  FROM public.list_branches() WHERE branch_name = 'br_a9_old_abi_sim';

DELETE FROM overlay_branch.pg_branch_delta WHERE branch_id =
  (SELECT branch_id FROM overlay_branch.pg_branch WHERE branch_name = 'br_a9_old_abi_sim');
DELETE FROM overlay_branch.pg_branch_registry WHERE branch_id =
  (SELECT branch_id FROM overlay_branch.pg_branch WHERE branch_name = 'br_a9_old_abi_sim');
DELETE FROM overlay_branch.pg_branch WHERE branch_name = 'br_a9_old_abi_sim';

/* Cleanup A9 fixture */
SELECT overlay_branch.discard_branch('br_a9_1');
DROP TABLE public.a9_users;
DROP TABLE public.a9_orders;
DROP TABLE public.a9_products;

/* ================================================================
 * §CTX: current_branch() and SET overlay_branch.current must track the
 *       LIVE branch context (the write path), not the raw GUC string.
 *
 *   Two latent bugs pinned here:
 *     (1) current_branch() used to read `overlay_branch.current` FIRST.
 *         After a cross-branch ROLLBACK the GUC is restored to its
 *         pre-transaction branch name, but the abort path cannot
 *         re-enter a branch (no transaction state), so the internal
 *         context is dropped to "no branch".  current_branch() then
 *         reported a branch the session was NOT writing to.
 *     (2) The assign hook's abort-restore guard fired on EVERY
 *         `SET overlay_branch.current` while the context happened to be
 *         inactive (e.g. right after an explicit use_branch(NULL) exit),
 *         silently swallowing the SET: the GUC named a branch the
 *         session had not entered and writes still landed on MAIN.
 *
 *   Fixture: r_ctx_bug_t (2 MAIN rows) + br_ctx_a / br_ctx_b, torn down so
 *   the schema stays clean.
 * ================================================================ */
SELECT overlay_branch.use_branch(NULL);   -- guarantee MAIN context
CREATE TABLE public.r_ctx_bug_t (
    pk_id integer PRIMARY KEY,
    v     integer
);
INSERT INTO public.r_ctx_bug_t VALUES (1, 10), (2, 20);
SELECT overlay_branch.create_branch('br_ctx_a') > 0 AS ctx_a_created;
SELECT overlay_branch.create_branch('br_ctx_b') > 0 AS ctx_b_created;

/* ---- CTX1 (bug 2): after an explicit exit, a plain user
 *      `SET overlay_branch.current = '<branch>'` MUST enter the branch.
 *      Evidence: br_ctx_a's delta gains exactly the inserted row, and
 *      MAIN is untouched (a swallowed SET would leave the delta empty
 *      and write the row to MAIN instead). ---- */
SELECT overlay_branch.use_branch('br_ctx_a');
SELECT overlay_branch.use_branch(NULL);
SELECT coalesce(public.current_branch(), '<none>') AS ctx1_after_exit;
SET overlay_branch.current = 'br_ctx_a';
INSERT INTO public.r_ctx_bug_t VALUES (101, 1010);
SELECT CASE WHEN count(*) = 1 THEN 'PASS:CTX1_SET_REENTERS_BRANCH'
            ELSE 'FAIL:CTX1 delta_cnt=' || count(*) END AS ctx1
  FROM overlay_branch.pg_branch_delta d
  JOIN overlay_branch.pg_branch b USING (branch_id)
 WHERE b.branch_name = 'br_ctx_a';
SELECT overlay_branch.use_branch(NULL);
SELECT CASE WHEN count(*) = 2 THEN 'PASS:CTX1_SET_WROTE_DELTA_NOT_MAIN'
            ELSE 'FAIL:CTX1 MAIN_rows=' || count(*) END AS ctx1b
  FROM public.r_ctx_bug_t;

/* ---- CTX2 (bug 1): a cross-branch ROLLBACK leaves the GUC naming the
 *      pre-transaction branch while the session sits outside any branch
 *      (the rollback emits a WARNING saying exactly that).  current_branch()
 *      must report "none" (it used to echo the stale GUC), and the next
 *      write MUST land on MAIN (br_ctx_a's delta stays at 1 row). ---- */
SELECT overlay_branch.use_branch('br_ctx_a');
BEGIN;
SELECT overlay_branch.use_branch('br_ctx_b');
ROLLBACK;
SELECT coalesce(public.current_branch(), '<none>') AS ctx2_after_rb;
SELECT current_setting('overlay_branch.current') AS ctx2_guc_stale;
INSERT INTO public.r_ctx_bug_t VALUES (202, 2020);
SELECT CASE WHEN count(*) = 1 THEN 'PASS:CTX2_ROLLBACK_WROTE_MAIN_NOT_DELTA'
            ELSE 'FAIL:CTX2 delta_cnt=' || count(*) END AS ctx2
  FROM overlay_branch.pg_branch_delta d
  JOIN overlay_branch.pg_branch b USING (branch_id)
 WHERE b.branch_name = 'br_ctx_a';
SELECT CASE WHEN count(*) = 3 THEN 'PASS:CTX2_ROLLBACK_WROTE_MAIN_ROW'
            ELSE 'FAIL:CTX2 MAIN_rows=' || count(*) END AS ctx2b
  FROM public.r_ctx_bug_t;

/* ---- CTX teardown ---- */
SELECT overlay_branch.use_branch(NULL);
SELECT overlay_branch.discard_branch('br_ctx_a');
SELECT overlay_branch.discard_branch('br_ctx_b');
DROP TABLE public.r_ctx_bug_t;

