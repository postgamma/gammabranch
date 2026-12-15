# ob_discard_concurrency.spec — L1 pg_isolation_regress (T8)
#
# Direction-1 coverage: discard_branch as a participant in the branch-lifecycle
# advisory mutex.  Before this spec NO L1 test drove discard_branch under
# concurrency (only apply_branch was exercised, e.g. ob_apply_mutex /
# ob_applying_freeze).  Contract: doc/internals.md §3.3 (advisory-first,
# non-blocking ExclusiveLock; a loser fails fast) and §3.7 (an apply/discard
# racing an in-flight delta writer fails fast).
#
#   P1  discard vs an IN-FLIGHT APPLY   -> discard refused with ERROR 55000;
#       after the apply commits the branch is 'applied' and MAIN carries the
#       merged rows.
#   P2  discard vs an IN-FLIGHT WRITER  -> refused (writer holds SHARE until it
#       commits); the retried discard then succeeds (state='discarded').
#   P3  apply   vs an IN-FLIGHT WRITER  -> refused; the retried apply then
#       succeeds and merges the delta into MAIN.
#
# Branch names are per-permutation unique (bs_disc_p1..p3).

setup
{
    CREATE SCHEMA IF NOT EXISTS overlay_branch;
    CREATE EXTENSION IF NOT EXISTS overlay_branch WITH SCHEMA overlay_branch;
    CREATE TABLE public.t8_disc(id int PRIMARY KEY, v text);
    INSERT INTO public.t8_disc SELECT g, 'm_'||g FROM generate_series(1, 100) AS g;
}

teardown
{
    RESET overlay_branch.current;
    DROP TABLE IF EXISTS public.t8_disc;
    DO $$ DECLARE b text;
    BEGIN
        FOR b IN SELECT branch_name FROM overlay_branch.pg_branch
                 WHERE branch_name LIKE 'bs_disc_%'
                   AND state IN ('active','applied','applying','discarded') LOOP
            BEGIN PERFORM overlay_branch.discard_branch(b); EXCEPTION WHEN OTHERS THEN NULL; END;
        END LOOP;
    END $$;
}

session "ctrl"
setup { SET client_min_messages = WARNING; }
step "ctrl_p1_setup" {
    SELECT overlay_branch.create_branch('bs_disc_p1');
    SELECT overlay_branch.use_branch('bs_disc_p1', 'live');
    INSERT INTO public.t8_disc VALUES (101, 'd1'), (102, 'd2');
    COMMIT;
    RESET overlay_branch.current;
}
step "ctrl_p2_setup" { SELECT overlay_branch.create_branch('bs_disc_p2'); }
step "ctrl_p3_setup" { SELECT overlay_branch.create_branch('bs_disc_p3'); }

# ---- P1: discard vs in-flight apply (apply widens its hold with a sleep) ----
session "s1"
setup { SET client_min_messages = WARNING; }
step "s1_p1_apply" {
    BEGIN;
    SET LOCAL overlay_branch._debug_apply_sleep_sec = 2;
    SELECT overlay_branch.apply_branch('bs_disc_p1');
}
step "s1_p1_commit" { COMMIT; }

session "s2"
setup { SET client_min_messages = WARNING; }
step "s2_p1_discard" { SELECT overlay_branch.discard_branch('bs_disc_p1'); }

session "v1"
setup { SET client_min_messages = WARNING; }
step "v1_p1_state" { SELECT state FROM overlay_branch.pg_branch WHERE branch_name='bs_disc_p1'; }
step "v1_p1_main"  { SELECT count(*) AS main_rows FROM public.t8_disc; }

# ---- P2: discard vs in-flight delta writer (writer holds SHARE, uncommitted) ----
session "w2"
setup { SET client_min_messages = WARNING; }
step "w2_begin"  { BEGIN; }
step "w2_use"    { SELECT overlay_branch.use_branch('bs_disc_p2', 'live'); }
step "w2_ins"    { INSERT INTO public.t8_disc VALUES (103, 'd3'); }
step "w2_commit" { COMMIT; }

session "d2"
setup { SET client_min_messages = WARNING; }
step "d2_refused" { SELECT overlay_branch.discard_branch('bs_disc_p2'); }
step "d2_ok"      { SELECT overlay_branch.discard_branch('bs_disc_p2'); }

session "v2"
setup { SET client_min_messages = WARNING; }
step "v2_state" { SELECT state FROM overlay_branch.pg_branch WHERE branch_name='bs_disc_p2'; }

# ---- P3: apply vs in-flight delta writer ----
session "w3"
setup { SET client_min_messages = WARNING; }
step "w3_begin"  { BEGIN; }
step "w3_use"    { SELECT overlay_branch.use_branch('bs_disc_p3', 'live'); }
step "w3_ins"    { INSERT INTO public.t8_disc VALUES (104, 'd4'); }
step "w3_commit" { COMMIT; }

session "a3"
setup { SET client_min_messages = WARNING; }
step "a3_refused" { SELECT overlay_branch.apply_branch('bs_disc_p3'); }
step "a3_ok"      { SELECT overlay_branch.apply_branch('bs_disc_p3'); }

session "v3"
setup { SET client_min_messages = WARNING; }
step "v3_state" { SELECT state FROM overlay_branch.pg_branch WHERE branch_name='bs_disc_p3'; }
step "v3_main"  { SELECT count(*) AS main_rows FROM public.t8_disc; }

permutation "ctrl_p1_setup" "s1_p1_apply" "s2_p1_discard" "s1_p1_commit" "v1_p1_state" "v1_p1_main"
permutation "ctrl_p2_setup" "w2_begin" "w2_use" "w2_ins" "d2_refused" "w2_commit" "d2_ok" "v2_state"
permutation "ctrl_p3_setup" "w3_begin" "w3_use" "w3_ins" "a3_refused" "w3_commit" "a3_ok" "v3_state" "v3_main"
