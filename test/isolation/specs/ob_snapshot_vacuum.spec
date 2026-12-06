# ob_snapshot_vacuum.spec — L1 pg_isolation_regress
# SNAPSHOT-mode MVCC horizon pin (doc/internals.md §3.9).
#
# Contract: a SNAPSHOT-mode session reads MAIN through a frozen snapshot whose
# xmin is pinned cluster-wide by a per-session replication slot.  A concurrent
# session that UPDATEs the same MAIN rows and then VACUUMs them must NOT be able
# to reclaim the pre-snapshot row versions (nor mark the page all-visible), so
# the frozen reader keeps seeing its frozen view.
#
# Without the pin, VACUUM would prune the dead pre-snapshot heap tuples and set
# PD_ALL_VISIBLE on the page; the frozen reader's next heap scan would then take
# the all-visible short circuit and silently return the NEW MAIN rows.
#
#   s1 enters snapshot mode + reads the frozen signature (m_1..m_20).
#   s2 rewrites every row on MAIN ('changed') and VACUUMs.
#   s1 reads again -> the signature MUST be unchanged (still 'm_1..m_20').

setup
{
    CREATE SCHEMA IF NOT EXISTS overlay_branch;
    CREATE EXTENSION IF NOT EXISTS overlay_branch WITH SCHEMA overlay_branch;
    DROP TABLE IF EXISTS public.t8_vac;
    CREATE TABLE public.t8_vac(id int PRIMARY KEY, v text)
        WITH (autovacuum_enabled = off);
    INSERT INTO public.t8_vac SELECT g, 'm_'||g FROM generate_series(1, 20) AS g;
}

teardown
{
    RESET overlay_branch.current;
    DROP TABLE IF EXISTS public.t8_vac;
    DO $$ DECLARE b text;
    BEGIN
        FOR b IN SELECT branch_name FROM overlay_branch.pg_branch
                 WHERE branch_name LIKE 'bv_vac%'
                   AND state IN ('active','applied','applying','discarded') LOOP
            BEGIN PERFORM overlay_branch.discard_branch(b); EXCEPTION WHEN OTHERS THEN NULL; END;
        END LOOP;
    END $$;
}

session "ctrl"
setup { SET client_min_messages = WARNING; }
step "ctrl_setup" {
    SELECT overlay_branch.create_branch('bv_vac');
    COMMIT;
}

session "s1"
setup { SET client_min_messages = WARNING; }
step "s1_use"   { SELECT overlay_branch.use_branch('bv_vac', 'snapshot'); }
step "s1_r1"    { SELECT count(*) AS c, md5(string_agg(v, ',' ORDER BY id)) AS sig
                    FROM public.t8_vac; }
step "s1_r2"    { SELECT count(*) AS c, md5(string_agg(v, ',' ORDER BY id)) AS sig
                    FROM public.t8_vac; }
step "s1_exit"  { SELECT overlay_branch.use_branch(NULL); }

session "s2"
setup { SET client_min_messages = WARNING; }
step "s2_update_main" { UPDATE public.t8_vac SET v = 'changed'; }
step "s2_vacuum"      { VACUUM public.t8_vac; }

# Frozen view must survive a concurrent MAIN rewrite + VACUUM: s1_r1 and s1_r2
# report the SAME md5 signature over the original 'm_N' values.
permutation "ctrl_setup" "s1_use" "s1_r1" "s2_update_main" "s2_vacuum" "s1_r2" "s1_exit"
