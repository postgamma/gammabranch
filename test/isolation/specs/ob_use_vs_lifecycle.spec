# ob_use_vs_lifecycle.spec — L1 pg_isolation_regress (T8)
#
# Direction-2 coverage: use_branch takes NO advisory lock (doc/internals.md
# §3.3, §6.1 inv-7) — it only reads the catalog and installs session state.
# This spec drives the window in which another session flips the branch state
# (DISCARD) AFTER we have entered, exercising the LAYER-1 cross-session kickout
# for the DISCARD transition (ob_state_inval only covers the APPLY transition)
# and the SNAPSHOT-mode frozen-view cleanup path.
#
#   P1  use(live)     then another session DISCARDS -> the next DML is kicked
#       out (ERROR 55000), current_branch() drops to NULL, MAIN is untouched.
#   P2  use(snapshot) then another session DISCARDS -> identical kickout, and
#       the frozen-snapshot reference is released on cleanup.
#   P3  two sessions use_branch() a FRESH branch at the same time.  Because
#       use_branch takes no advisory lock, both run the lazy registry
#       populate concurrently; the loser's INSERT must NOT raise a
#       pg_branch_registry_pkey duplicate (the populate is ON CONFLICT DO
#       NOTHING, doc/internals.md §1.4/§3.3) — it only waits for the winner's
#       commit and then no-ops.
#
# s1 forces the throttle check on every call via
# _debug_invalidation_counter_throttle_override=1 so the SPI ground-truth state
# re-read fires deterministically.

setup
{
    CREATE SCHEMA IF NOT EXISTS overlay_branch;
    CREATE EXTENSION IF NOT EXISTS overlay_branch WITH SCHEMA overlay_branch;
    CREATE TABLE public.t8_use(id int PRIMARY KEY, v text);
    INSERT INTO public.t8_use SELECT g, 'm_'||g FROM generate_series(1, 100) AS g;
}

teardown
{
    RESET overlay_branch.current;
    DROP TABLE IF EXISTS public.t8_use;
    DO $$ DECLARE b text;
    BEGIN
        FOR b IN SELECT branch_name FROM overlay_branch.pg_branch
                 WHERE branch_name LIKE 'bs_use_%'
                   AND state IN ('active','applied','applying','discarded') LOOP
            BEGIN PERFORM overlay_branch.discard_branch(b); EXCEPTION WHEN OTHERS THEN NULL; END;
        END LOOP;
    END $$;
}

session "s1"
setup {
    SET client_min_messages = WARNING;
    SET overlay_branch._debug_invalidation_counter_throttle_override = 1;
}
step "s1_p1_use" { SELECT overlay_branch.use_branch('bs_use_p1', 'live'); }
step "s1_p1_r1"  { SELECT count(*) AS c FROM public.t8_use; }
step "s1_p1_r2"  { SELECT count(*) AS c FROM public.t8_use; }
step "s1_p1_ins" { INSERT INTO public.t8_use VALUES (901, 'kick_p1'); }
step "s1_p1_cur" { SELECT overlay_branch.current_branch() AS cur; }
step "s1_p2_use" { SELECT overlay_branch.use_branch('bs_use_p2', 'snapshot'); }
step "s1_p2_r1"  { SELECT count(*) AS c FROM public.t8_use; }
step "s1_p2_r2"  { SELECT count(*) AS c FROM public.t8_use; }
step "s1_p2_ins" { INSERT INTO public.t8_use VALUES (902, 'kick_p2'); }
step "s1_p2_cur" { SELECT overlay_branch.current_branch() AS cur; }

session "s2"
setup { SET client_min_messages = WARNING; }
step "s2_p1_discard" { SELECT overlay_branch.discard_branch('bs_use_p1'); }
step "s2_p2_discard" { SELECT overlay_branch.discard_branch('bs_use_p2'); }

session "ctrl"
setup { SET client_min_messages = WARNING; }
step "ctrl_p1_setup" {
    SELECT overlay_branch.create_branch('bs_use_p1');
    SELECT overlay_branch.use_branch('bs_use_p1', 'live');
    INSERT INTO public.t8_use VALUES (101, 'd1'), (102, 'd2');
    COMMIT;
    RESET overlay_branch.current;
}
step "ctrl_p2_setup" {
    SELECT overlay_branch.create_branch('bs_use_p2');
    SELECT overlay_branch.use_branch('bs_use_p2', 'live');
    INSERT INTO public.t8_use VALUES (103, 'd3'), (104, 'd4');
    COMMIT;
    RESET overlay_branch.current;
}
step "ctrl_p3_setup" { SELECT overlay_branch.create_branch('bs_use_p3'); }

# P3 sessions: two lock-free entrants racing the lazy registry populate.
session "u3a"
setup { SET client_min_messages = WARNING; }
step "u3a_begin"  { BEGIN; }
step "u3a_use"    { SELECT overlay_branch.use_branch('bs_use_p3', 'live'); }
step "u3a_commit" { COMMIT; }

session "u3b"
setup { SET client_min_messages = WARNING; }
step "u3b_use" { SELECT overlay_branch.use_branch('bs_use_p3', 'live'); }
step "u3b_cur" { SELECT overlay_branch.current_branch() AS cur; }

session "v3"
setup { SET client_min_messages = WARNING; }
step "v3_reg" {
    SELECT count(*) > 0 AS has_registry
      FROM overlay_branch.pg_branch_registry
     WHERE branch_id = (SELECT branch_id FROM overlay_branch.pg_branch
                         WHERE branch_name = 'bs_use_p3');
}

# P1: enter LIVE, another session discards mid-view, next DML is kicked out.
permutation "ctrl_p1_setup" "s1_p1_use" "s1_p1_r1" "s2_p1_discard" "s1_p1_r2" "s1_p1_ins" "s1_p1_cur"

# P2: enter SNAPSHOT, another session discards mid-view, next DML is kicked out.
permutation "ctrl_p2_setup" "s1_p2_use" "s1_p2_r1" "s2_p2_discard" "s1_p2_r2" "s1_p2_ins" "s1_p2_cur"

# P3: two lock-free use_branch() on a fresh branch -> loser waits then no-ops.
permutation "ctrl_p3_setup" "u3a_begin" "u3a_use" "u3b_use" "u3a_commit" "u3b_cur" "v3_reg"
