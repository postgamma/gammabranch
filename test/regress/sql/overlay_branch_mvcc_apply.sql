/*
 * overlay_branch_mvcc_apply.sql — apply_branch replay paths: per-row (AP1) and
 *                                 set-based batch (AP2) conflict handling.
 *
 * Purpose:  the post-merge apply path must replay D + U + I and detect every way a
 *           MAIN anchor can be missing or stale.  Sections AP1/AP2 were split out of
 *           overlay_branch_mvcc_review.sql to keep each file focused.
 *
 * Coverage: SECTION AP1 (milestone 3A, per-row apply) — positive D+U+I replay on one
 *           relation; the DELETE anchor missing / UPDATE anchor missing / INSERT pk
 *           already-present conflict branches (55000) that must leave MAIN untouched,
 *           then a clean branch still applies;
 *           SECTION AP2 (milestone 3B, set-based batch apply) — D+U+I batch replay;
 *           six conflict classes (D/U anchor missing + token mismatch, orphan-U
 *           conflict, INSERT pk already present, 55000); orphan-U→INSERT coalescing,
 *           keyless ctid-anchor batching, and apply_batch off/on differential
 *           equivalence.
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
DROP TABLE IF EXISTS public.ap1_t CASCADE;
DROP TABLE IF EXISTS public.ap2_t CASCADE;
DROP TABLE IF EXISTS public.ap2_kn CASCADE;
DROP TABLE IF EXISTS public.ap2_da CASCADE;
DROP TABLE IF EXISTS public.ap2_db CASCADE;
DROP EXTENSION IF EXISTS overlay_branch CASCADE;
RESET client_min_messages;

CREATE EXTENSION IF NOT EXISTS overlay_branch;
SET client_min_messages = WARNING;
/* =====================================================================
 * SECTION AP1 (milestone 3A) — consolidated per-row apply path
 * =====================================================================
 * 3A rewrote the per-row apply path of overlay_branch_apply_internal():
 *   * ob_build_pk_where_clause     : jsonb key -> WHERE, 3 SPI calls -> 1
 *   * ob_fetch_main_version        : existence + (ctid,xmin) token from one
 *                                    "SELECT ctid::text, xmin::text ... FOR UPDATE LIMIT 1"
 *                                    (replaces ob_fetch_main_current_slot +
 *                                     overlay_tuple_version on the apply path)
 *   * apply_check_base_image_match : "_base" probe merged into the compare query
 *   * ob_apply_rel_info_build      : per-relation metadata (quoted name, column
 *                                    list, bytea output fn, PK name/type lists)
 *                                    computed once per relation
 *   * apply_relation_insert_pass   : existence probe via "SELECT 1" (4 SPI -> 3)
 *
 * Semantics MUST be unchanged.  Positive replay of D+U+I on one relation plus
 * the three conflict branches that locate / probe the MAIN anchor are asserted
 * here; each conflict branch raises 55000 (overlay_guard_ereport_conflict) and MUST
 * leave MAIN untouched.
 * (A NULL entry in the key JSON array is unreachable through the public API --
 *  a single-column PRIMARY KEY is NOT NULL by construction -- so the merged
 *  builder's quote_nullable branch stays defensive only.)
 * ===================================================================== */

DISCARD ALL;
SET client_min_messages = WARNING;

CREATE TABLE public.ap1_t (
  id INT4 PRIMARY KEY,
  v  TEXT
);
INSERT INTO public.ap1_t VALUES (1,'m1'),(2,'m2'),(3,'m3');

-- -------- AP1-1: one apply replays D + U + I on the same relation --------
SELECT create_branch('br_ap1_pos') AS id_br_ap1_pos;
SELECT use_branch('br_ap1_pos');
DELETE FROM public.ap1_t WHERE id = 3;
UPDATE public.ap1_t SET v = 'm1-upd' WHERE id = 1;
INSERT INTO public.ap1_t VALUES (4,'ins4');
SELECT use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_ap1_pos');
SELECT CASE WHEN string_agg(id::text||'='||v, ',' ORDER BY id) = '1=m1-upd,2=m2,4=ins4'
            THEN 'PASS:AP1_1_APPLY_DUI_OK'
            ELSE 'FAIL:AP1_1 '||COALESCE(string_agg(id::text||'='||v, ',' ORDER BY id),'NULL')
       END AS ap1_1
FROM public.ap1_t;

-- -------- AP1-2: DELETE anchor gone from MAIN at apply time -> 55000 --------
SELECT create_branch('br_ap1_del') AS id_br_ap1_del;
SELECT use_branch('br_ap1_del');
DELETE FROM public.ap1_t WHERE id = 2;
SELECT use_branch(NULL);
RESET overlay_branch.current;
DELETE FROM public.ap1_t WHERE id = 2;   -- concurrent MAIN delete of the anchor
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap1_del');
  RAISE EXCEPTION 'AP1_2_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP1_2_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN count(*) = 0 THEN 'PASS:AP1_2_DEL_ANCHOR_GONE'
            ELSE 'FAIL:AP1_2 rows=' || count(*) END AS ap1_2
FROM public.ap1_t WHERE id = 2;
SELECT discard_branch('br_ap1_del');

-- -------- AP1-3: UPDATE anchor gone from MAIN at apply time -> 55000 --------
SELECT create_branch('br_ap1_upd') AS id_br_ap1_upd;
SELECT use_branch('br_ap1_upd');
UPDATE public.ap1_t SET v = 'm1-branch' WHERE id = 1;
SELECT use_branch(NULL);
RESET overlay_branch.current;
DELETE FROM public.ap1_t WHERE id = 1;   -- concurrent MAIN delete of the anchor
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap1_upd');
  RAISE EXCEPTION 'AP1_3_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP1_3_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN count(*) = 0 THEN 'PASS:AP1_3_UPD_ANCHOR_GONE'
            ELSE 'FAIL:AP1_3 rows=' || count(*) END AS ap1_3
FROM public.ap1_t WHERE id = 1;
SELECT discard_branch('br_ap1_upd');

-- -------- AP1-4: INSERT pk already in MAIN at apply time -> 55000 --------
SELECT create_branch('br_ap1_ins') AS id_br_ap1_ins;
SELECT use_branch('br_ap1_ins');
INSERT INTO public.ap1_t VALUES (9,'branch9');
SELECT use_branch(NULL);
RESET overlay_branch.current;
INSERT INTO public.ap1_t VALUES (9,'main9');  -- concurrent MAIN insert, same pk
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap1_ins');
  RAISE EXCEPTION 'AP1_4_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP1_4_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN v = 'main9' THEN 'PASS:AP1_4_INS_PK_PRESENT'
            ELSE 'FAIL:AP1_4 v=' || COALESCE(v,'NULL') END AS ap1_4
FROM public.ap1_t WHERE id = 9;
SELECT discard_branch('br_ap1_ins');

-- -------- AP1-5: after the conflicts a clean branch still applies --------
SELECT create_branch('br_ap1_ok') AS id_br_ap1_ok;
SELECT use_branch('br_ap1_ok');
INSERT INTO public.ap1_t VALUES (5,'ins5');
UPDATE public.ap1_t SET v = 'ins5-upd' WHERE id = 5;
SELECT use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_ap1_ok');
SELECT CASE WHEN v = 'ins5-upd' THEN 'PASS:AP1_5_RECOVERY_APPLY_OK'
            ELSE 'FAIL:AP1_5 v=' || COALESCE(v,'NULL') END AS ap1_5
FROM public.ap1_t WHERE id = 5;

-- ===== AP1 global cleanup =====
DROP TABLE public.ap1_t;

SELECT 'PASS:AP1_APPLY_PATH_SECTION_OK' AS ap1_section_ok;

/* =====================================================================
 * SECTION AP2 (milestone 3B) — set-based batch apply replay
 * =====================================================================
 * 3B folds one relation's deltas into a single validation SELECT plus a
 * single batch DML per operation (D/U/I), removing the per-row planning
 * cost (doc/internals.md §5.5).  GUC overlay_branch.apply_batch (default
 * on) selects the path; keyless tables join on their ctid anchor, and
 * relations whose delta rows carry a "_base" image fall back to the 3A
 * per-row replay.
 *
 * Asserted here:
 *   AP2-1    : D+U+I replay on one relation via the batch path -> state
 *   AP2-2..7 : the six conflict branches of 6.4.6, each raising 55000 and
 *              leaving MAIN untouched
 *   AP2-8    : orphan-U (pure-delta UPDATE, no MAIN anchor) -> INSERT pass
 *   AP2-9    : keyless relation batches through the ctid-anchor join
 *   AP2-10   : differential equivalence - apply_batch off vs on on two
 *              clone tables yields byte-identical results
 * ===================================================================== */

DISCARD ALL;
SET client_min_messages = WARNING;
SET overlay_branch.apply_batch = on;

CREATE TABLE public.ap2_t (id INT4 PRIMARY KEY, v TEXT);
INSERT INTO public.ap2_t VALUES (1,'m1'),(2,'m2'),(3,'m3');

-- -------- AP2-1: batch path replays D + U + I on one relation --------
SELECT create_branch('br_ap2_pos') AS id_br_ap2_pos;
SELECT use_branch('br_ap2_pos');
DELETE FROM public.ap2_t WHERE id = 3;
UPDATE public.ap2_t SET v = 'm1-upd' WHERE id = 1;
INSERT INTO public.ap2_t VALUES (4,'ins4');
SELECT use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_ap2_pos');
SELECT CASE WHEN string_agg(id::text||'='||v, ',' ORDER BY id) = '1=m1-upd,2=m2,4=ins4'
            THEN 'PASS:AP2_1_BATCH_DUI_OK'
            ELSE 'FAIL:AP2_1 '||COALESCE(string_agg(id::text||'='||v, ',' ORDER BY id),'NULL')
       END AS ap2_1
FROM public.ap2_t;

-- -------- AP2-2: DELETE token mismatch (MAIN row rewritten) -> 55000 --------
SELECT create_branch('br_ap2_dtoken') AS id_br_ap2_dtoken;
SELECT use_branch('br_ap2_dtoken');
DELETE FROM public.ap2_t WHERE id = 2;
SELECT use_branch(NULL);
RESET overlay_branch.current;
UPDATE public.ap2_t SET v = 'm2-race' WHERE id = 2;   -- concurrent MAIN rewrite
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap2_dtoken');
  RAISE EXCEPTION 'AP2_2_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP2_2_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN v = 'm2-race' THEN 'PASS:AP2_2_DEL_TOKEN_MISMATCH'
            ELSE 'FAIL:AP2_2 v=' || COALESCE(v,'NULL') END AS ap2_2
FROM public.ap2_t WHERE id = 2;
SELECT discard_branch('br_ap2_dtoken');

-- -------- AP2-3: DELETE anchor gone from MAIN at apply time -> 55000 --------
DELETE FROM public.ap2_t;
INSERT INTO public.ap2_t VALUES (1,'m1'),(2,'m2'),(3,'m3');
SELECT create_branch('br_ap2_dgone') AS id_br_ap2_dgone;
SELECT use_branch('br_ap2_dgone');
DELETE FROM public.ap2_t WHERE id = 2;
SELECT use_branch(NULL);
RESET overlay_branch.current;
DELETE FROM public.ap2_t WHERE id = 2;   -- concurrent MAIN delete of the anchor
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap2_dgone');
  RAISE EXCEPTION 'AP2_3_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP2_3_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN count(*) = 0 THEN 'PASS:AP2_3_DEL_ANCHOR_GONE'
            ELSE 'FAIL:AP2_3 rows=' || count(*) END AS ap2_3
FROM public.ap2_t WHERE id = 2;
SELECT discard_branch('br_ap2_dgone');

-- -------- AP2-4: UPDATE anchor gone from MAIN at apply time -> 55000 --------
DELETE FROM public.ap2_t;
INSERT INTO public.ap2_t VALUES (1,'m1'),(2,'m2'),(3,'m3');
SELECT create_branch('br_ap2_ugone') AS id_br_ap2_ugone;
SELECT use_branch('br_ap2_ugone');
UPDATE public.ap2_t SET v = 'br-u2' WHERE id = 2;
SELECT use_branch(NULL);
RESET overlay_branch.current;
DELETE FROM public.ap2_t WHERE id = 2;   -- concurrent MAIN delete of the anchor
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap2_ugone');
  RAISE EXCEPTION 'AP2_4_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP2_4_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN count(*) = 0 THEN 'PASS:AP2_4_UPD_ANCHOR_GONE'
            ELSE 'FAIL:AP2_4 rows=' || count(*) END AS ap2_4
FROM public.ap2_t WHERE id = 2;
SELECT discard_branch('br_ap2_ugone');

-- -------- AP2-5: UPDATE token mismatch (MAIN row rewritten) -> 55000 --------
DELETE FROM public.ap2_t;
INSERT INTO public.ap2_t VALUES (1,'m1'),(2,'m2'),(3,'m3');
SELECT create_branch('br_ap2_utoken') AS id_br_ap2_utoken;
SELECT use_branch('br_ap2_utoken');
UPDATE public.ap2_t SET v = 'br-u2' WHERE id = 2;
SELECT use_branch(NULL);
RESET overlay_branch.current;
UPDATE public.ap2_t SET v = 'm2-race' WHERE id = 2;   -- concurrent MAIN rewrite
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap2_utoken');
  RAISE EXCEPTION 'AP2_5_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP2_5_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN v = 'm2-race' THEN 'PASS:AP2_5_UPD_TOKEN_MISMATCH'
            ELSE 'FAIL:AP2_5 v=' || COALESCE(v,'NULL') END AS ap2_5
FROM public.ap2_t WHERE id = 2;
SELECT discard_branch('br_ap2_utoken');

-- -------- AP2-6: orphan-U (old_version NULL) but MAIN row present -> 55000 --------
DELETE FROM public.ap2_t;
INSERT INTO public.ap2_t VALUES (1,'m1'),(2,'m2'),(3,'m3');
SELECT create_branch('br_ap2_orphan_conf') AS id_br_ap2_orphan_conf;
SELECT use_branch('br_ap2_orphan_conf');
INSERT INTO public.ap2_t VALUES (9,'br9');
UPDATE public.ap2_t SET v = 'br9-x' WHERE id = 9;   -- pure-delta U: old_version NULL
SELECT use_branch(NULL);
RESET overlay_branch.current;
INSERT INTO public.ap2_t VALUES (9,'main9');         -- MAIN gains the same pk
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap2_orphan_conf');
  RAISE EXCEPTION 'AP2_6_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP2_6_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN v = 'main9' THEN 'PASS:AP2_6_ORPHAN_U_CONFLICT'
            ELSE 'FAIL:AP2_6 v=' || COALESCE(v,'NULL') END AS ap2_6
FROM public.ap2_t WHERE id = 9;
SELECT discard_branch('br_ap2_orphan_conf');

-- -------- AP2-7: INSERT pk already present in MAIN at apply time -> 55000 --------
DELETE FROM public.ap2_t;
INSERT INTO public.ap2_t VALUES (1,'m1'),(2,'m2'),(3,'m3');
SELECT create_branch('br_ap2_ins_conf') AS id_br_ap2_ins_conf;
SELECT use_branch('br_ap2_ins_conf');
INSERT INTO public.ap2_t VALUES (9,'br9');
SELECT use_branch(NULL);
RESET overlay_branch.current;
INSERT INTO public.ap2_t VALUES (9,'main9');         -- concurrent MAIN insert, same pk
DO $$
BEGIN
  PERFORM overlay_branch.apply_branch('br_ap2_ins_conf');
  RAISE EXCEPTION 'AP2_7_EXPECTED_55000_NOT_RAISED';
EXCEPTION WHEN OTHERS THEN
  IF SQLSTATE <> '55000' THEN
    RAISE EXCEPTION 'AP2_7_EXPECTED_55000_GOT_% MSG=%', SQLSTATE, SQLERRM;
  END IF;
END $$;
SELECT CASE WHEN v = 'main9' THEN 'PASS:AP2_7_INS_PK_PRESENT'
            ELSE 'FAIL:AP2_7 v=' || COALESCE(v,'NULL') END AS ap2_7
FROM public.ap2_t WHERE id = 9;
SELECT discard_branch('br_ap2_ins_conf');

-- -------- AP2-8: orphan-U with no MAIN anchor materialises via INSERT --------
DELETE FROM public.ap2_t;
INSERT INTO public.ap2_t VALUES (1,'m1'),(2,'m2'),(3,'m3');
SELECT create_branch('br_ap2_orphan_ok') AS id_br_ap2_orphan_ok;
SELECT use_branch('br_ap2_orphan_ok');
INSERT INTO public.ap2_t VALUES (9,'br9');
UPDATE public.ap2_t SET v = 'br9-x' WHERE id = 9;
SELECT use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_ap2_orphan_ok');
SELECT CASE WHEN v = 'br9-x' THEN 'PASS:AP2_8_ORPHAN_U_INSERTED'
            ELSE 'FAIL:AP2_8 v=' || COALESCE(v,'NULL') END AS ap2_8
FROM public.ap2_t WHERE id = 9;

-- -------- AP2-9: keyless relation batches via the ctid-anchor join --------
DROP TABLE public.ap2_t;
SET overlay_branch.keyless_tables = on;
CREATE TABLE public.ap2_kn (v text);
INSERT INTO public.ap2_kn VALUES ('k1'),('k2'),('k3');
SELECT create_branch('br_ap2_kn') AS id_br_ap2_kn;
SELECT use_branch('br_ap2_kn');
INSERT INTO public.ap2_kn VALUES ('kn-ins');
UPDATE public.ap2_kn SET v = 'k1-br' WHERE v = 'k1';
DELETE FROM public.ap2_kn WHERE v = 'k2';
SELECT use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_ap2_kn');
SELECT CASE WHEN string_agg(v, ',' ORDER BY v) = 'k1-br,k3,kn-ins'
            THEN 'PASS:AP2_9_KEYLESS_FALLBACK_OK'
            ELSE 'FAIL:AP2_9 '||COALESCE(string_agg(v, ',' ORDER BY v),'NULL')
       END AS ap2_9
FROM public.ap2_kn;
DROP TABLE public.ap2_kn;
RESET overlay_branch.keyless_tables;

-- -------- AP2-10: differential equivalence - apply_batch off vs on --------
CREATE TABLE public.ap2_da (id INT4 PRIMARY KEY, v TEXT);
CREATE TABLE public.ap2_db (id INT4 PRIMARY KEY, v TEXT);
INSERT INTO public.ap2_da SELECT g, 'm'||g FROM generate_series(1,10) g;
INSERT INTO public.ap2_db SELECT g, 'm'||g FROM generate_series(1,10) g;

-- clone A replayed with apply_batch = off (legacy per-row)
SET overlay_branch.apply_batch = off;
SELECT create_branch('br_ap2_diff_off') AS id_br_ap2_diff_off;
SELECT use_branch('br_ap2_diff_off');
DELETE FROM public.ap2_da WHERE id <= 3;
UPDATE public.ap2_da SET v = v || '-u' WHERE id IN (4,5);
INSERT INTO public.ap2_da VALUES (11,'insA'),(12,'insB');
SELECT use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_ap2_diff_off');

-- clone B replayed with apply_batch = on (set-based batch)
SET overlay_branch.apply_batch = on;
SELECT create_branch('br_ap2_diff_on') AS id_br_ap2_diff_on;
SELECT use_branch('br_ap2_diff_on');
DELETE FROM public.ap2_db WHERE id <= 3;
UPDATE public.ap2_db SET v = v || '-u' WHERE id IN (4,5);
INSERT INTO public.ap2_db VALUES (11,'insA'),(12,'insB');
SELECT use_branch(NULL);
RESET overlay_branch.current;
SELECT apply_branch('br_ap2_diff_on');

SELECT CASE WHEN a.s = b.s THEN 'PASS:AP2_10_DIFF_EQUIV_OK'
            ELSE 'FAIL:AP2_10 off=' || COALESCE(a.s,'NULL') || ' on=' || COALESCE(b.s,'NULL')
       END AS ap2_10
FROM (SELECT string_agg(id::text||'='||v, ',' ORDER BY id) AS s FROM public.ap2_da) a,
     (SELECT string_agg(id::text||'='||v, ',' ORDER BY id) AS s FROM public.ap2_db) b;

-- ===== AP2 global cleanup =====
DROP TABLE public.ap2_da, public.ap2_db;
RESET overlay_branch.apply_batch;

SELECT 'PASS:AP2_BATCH_APPLY_SECTION_OK' AS ap2_section_ok;

