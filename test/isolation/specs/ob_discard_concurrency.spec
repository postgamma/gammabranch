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
#   P4  discard vs an IN-FLIGHT DISCARD -> the FIRST discard holds the branch
#       ExclusiveLock (xact-scoped, kept until COMMIT); the second discard must
#       fail fast on the non-blocking acquire.  P1..P3 only ever made APPLY the
#       lock holder, so this is the symmetric DISCARD-holder mutex case.
#   P5  apply   vs an IN-FLIGHT DISCARD -> apply is the lock loser (fail fast).
#   P6  writer  vs an IN-FLIGHT DISCARD -> the writer blocks on the holder's
#       ExclusiveLock, then its fresh state re-read sees 'discarded' and the
#       write is refused (mirror of ob_applying_freeze for the discard path).
#
# Branch names are per-permutation unique (bs_disc_p1..p6).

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
step "ctrl_p4_setup" {
    SELECT overlay_branch.create_branch('bs_disc_p4');
    SELECT overlay_branch.use_branch('bs_disc_p4', 'live');
    INSERT INTO public.t8_disc VALUES (105, 'd5');
    COMMIT;
    RESET overlay_branch.current;
}
step "ctrl_p5_setup" {
    SELECT overlay_branch.create_branch('bs_disc_p5');
    SELECT overlay_branch.use_branch('bs_disc_p5', 'live');
    INSERT INTO public.t8_disc VALUES (106, 'd6');
    COMMIT;
    RESET overlay_branch.current;
}
step "ctrl_p6_setup" {
    SELECT overlay_branch.create_branch('bs_disc_p6');
    SELECT overlay_branch.use_branch('bs_disc_p6', 'live');
    INSERT INTO public.t8_disc VALUES (108, 'd8');
    COMMIT;
    RESET overlay_branch.current;
}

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

# ---- P4: discard vs in-flight DISCARD (first holder keeps the xact open) ----
session "dl1"
setup { SET client_min_messages = WARNING; }
step "dl1_p4_begin"   { BEGIN; }
step "dl1_p4_discard" { SELECT overlay_branch.discard_branch('bs_disc_p4'); }
step "dl1_p4_commit"  { COMMIT; }

session "dl2"
setup { SET client_min_messages = WARNING; }
step "dl2_p4_discard" { SELECT overlay_branch.discard_branch('bs_disc_p4'); }

session "v4"
setup { SET client_min_messages = WARNING; }
step "v4_p4_state" { SELECT state FROM overlay_branch.pg_branch WHERE branch_name='bs_disc_p4'; }

# ---- P5: apply vs in-flight DISCARD (apply is the lock loser) ----
session "ad1"
setup { SET client_min_messages = WARNING; }
step "ad1_p5_begin"   { BEGIN; }
step "ad1_p5_discard" { SELECT overlay_branch.discard_branch('bs_disc_p5'); }
step "ad1_p5_commit"  { COMMIT; }

session "ad2"
setup { SET client_min_messages = WARNING; }
step "ad2_p5_apply" { SELECT overlay_branch.apply_branch('bs_disc_p5'); }

session "v5"
setup { SET client_min_messages = WARNING; }
step "v5_p5_state" { SELECT state FROM overlay_branch.pg_branch WHERE branch_name='bs_disc_p5'; }

# ---- P6: delta writer vs in-flight DISCARD (writer enters first, then blocks
#          on the discard holder's ExclusiveLock and is refused on unblock) ----
session "wd2"
setup { SET client_min_messages = WARNING; }
step "wd2_p6_use" { SELECT overlay_branch.use_branch('bs_disc_p6', 'live'); }
step "wd2_p6_ins" { INSERT INTO public.t8_disc VALUES (107, 'WR_by_wd2_should_freeze'); }

session "wd1"
setup { SET client_min_messages = WARNING; }
step "wd1_p6_begin"   { BEGIN; }
step "wd1_p6_discard" { SELECT overlay_branch.discard_branch('bs_disc_p6'); }
step "wd1_p6_commit"  { COMMIT; }

session "v6"
setup { SET client_min_messages = WARNING; }
step "v6_p6_state" { SELECT state FROM overlay_branch.pg_branch WHERE branch_name='bs_disc_p6'; }
step "v6_p6_main"  { SELECT count(*) AS main_rows_107 FROM public.t8_disc WHERE id = 107; }
step "v6_p6_delta" {
    SELECT count(*) AS delta_rows
      FROM overlay_branch.pg_branch_delta d
      JOIN overlay_branch.pg_branch b USING (branch_id)
     WHERE b.branch_name = 'bs_disc_p6';
}

permutation "ctrl_p1_setup" "s1_p1_apply" "s2_p1_discard" "s1_p1_commit" "v1_p1_state" "v1_p1_main"
permutation "ctrl_p2_setup" "w2_begin" "w2_use" "w2_ins" "d2_refused" "w2_commit" "d2_ok" "v2_state"
permutation "ctrl_p3_setup" "w3_begin" "w3_use" "w3_ins" "a3_refused" "w3_commit" "a3_ok" "v3_state" "v3_main"

# P4: dl1 discards (holds Exclusive until COMMIT); dl2's discard fails fast.
permutation "ctrl_p4_setup" "dl1_p4_begin" "dl1_p4_discard" "dl2_p4_discard" "dl1_p4_commit" "v4_p4_state"

# P5: ad1 discards (holds Exclusive); ad2's apply fails fast on the same lock.
permutation "ctrl_p5_setup" "ad1_p5_begin" "ad1_p5_discard" "ad2_p5_apply" "ad1_p5_commit" "v5_p5_state"

# P6: wd2 enters, then wd1 discards; wd2's INSERT blocks on the ExclusiveLock
# and its fresh state re-read sees 'discarded' -> refused; MAIN + delta clean.
permutation "ctrl_p6_setup" "wd2_p6_use" "wd1_p6_begin" "wd1_p6_discard" "wd2_p6_ins" "wd1_p6_commit" "v6_p6_state" "v6_p6_main" "v6_p6_delta"
