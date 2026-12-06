# Tests

The extension is verified by three layers. Only **L1 + L3** are gates for
`make installcheck`; **L2** is a manual stress/performance harness.

| Layer | Harness | Count | Gate? | What it proves |
|---|---|---|---|---|
| L3 | `pg_regress` (`test/regress/`) | 32 suites | yes | Functional correctness of the public API, guards, overlay semantics, planner pushdown, error paths |
| L1 | `pg_isolation_regress` (`test/isolation/`) | 17 specs | yes | Concurrency correctness — CAS mutex, applying-freeze, snapshot mode, snapshot-VACUUM horizon pin, invalidation kickout, cross-session ReScan, pure-delta, keyless |
| L2 | `pgbench` (`test/bench/`) | manual | no | High-concurrency stress and reproducible performance baselines |

## Running

PGXS does not provide a temp-instance `make check`; install first and run against a server
with `shared_preload_libraries='overlay_branch'`:

```bash
make USE_PGXS=1 install
make USE_PGXS=1 installcheck          # runs L3 + L1
```

Always use a real installed UTF-8 locale — `LC_ALL=C.utf8`. `LANG=C` mis-measures
multibyte column widths and produces bogus column-width diffs.

## L3 — `pg_regress` (`test/regress/sql/`, expected in `test/regress/expected/`)

Each file is standalone-idempotent: it starts with
`DROP EXTENSION IF EXISTS overlay_branch CASCADE; RESET ALL; CREATE EXTENSION ...`.

| File | Focus |
|---|---|
| `overlay_branch_basic` | Engineering happy path across the four lifecycle steps (Parts A-F); branch-context GUC semantics; delta physics; write redirect; guard and idempotency coverage |
| `overlay_branch_basic_scan` | BranchScan transparent MAIN⊕delta merge, write-redirect RETURNING replay, EXPLAIN root-node instrumentation, DELETE→re-INSERT rebirth (Parts 6/G/H/I) |
| `overlay_branch_user` | Clean user-facing end-to-end story (mirrors `doc/user_guide.md`) |
| `overlay_branch_view_unify` | Read/write view unification: self-join with two BranchScan instances, same-CSS rescan |
| `overlay_branch_scan_pk` | BranchScan P0/P1/P2 core paths: PK fast path, RETURNING, non-PK qual pushdown (Sections A/B/C/E) |
| `overlay_branch_scan_read` | BranchScan read-path: RD-8 shortcut/serialiser, RD-7 de-SPI heap scan, RD-6 streaming iterator, relaxed PK predicate pushdown (Sections F-J) |
| `overlay_branch_scan_type` | PK type diversity (SMALLINT/BIGINT/NUMERIC/BPCHAR/VARCHAR/TIMESTAMPTZ/TEXT/UUID) and PK edge cases |
| `overlay_branch_identity` | `GENERATED ... AS IDENTITY` columns across the lifecycle and apply (batch + per-row replay) |
| `overlay_branch_pushdown` | Non-PK qual pushdown and Pass 2 orphan emission |
| `overlay_branch_planner_cost` | CustomScan cost model is non-zero and derives from the O(M log M + N log M) merge |
| `overlay_branch_puredelta` | Pure-delta UPDATE/DELETE MAIN-miss chains (I→U, I→D, apply/discard) |
| `overlay_branch_puredelta_mix` | Pure-delta mixed DML lifecycle, rebirth chains, BPCHAR/NUMERIC typmod PK |
| `overlay_branch_upsert` | Pure-delta UPSERT 2-phase conflict detection and the 4-way promotion matrix |
| `overlay_branch_upsert_arbiter` | UPSERT arbiter selection (named constraint / inference / partial index) |
| `overlay_branch_acc1` | DML-target BranchScan (ACC-1): overlay pre-image for chained in-branch DML |
| `overlay_branch_execcontext` | Per-statement branch identity (`BranchExecContext`) A1/A6 |
| `overlay_branch_plancache` | WR-1a parameterized prepared-plan cache produces identical delta bytes |
| `overlay_branch_parallel` | No parallel scan over bare MAIN while a branch is active (MF-2/MF-3) |
| `overlay_branch_memgrow` | Repeated full-table reads do not grow backend memory (MF-1) |
| `overlay_branch_keyless` | Experimental keyless ctid identity (`overlay_branch.keyless_tables`) |
| `overlay_branch_deltastats` | Branch delta size observability (`branch_delta_stats`) and the delta row-count warning GUC |
| `overlay_branch_mvcc_usage` | MVCC basic usage, mode/threshold GUCs, invalidation DQL/DML split |
| `overlay_branch_mvcc_bounds` | MVCC advanced boundaries: advisory-lock key equivalence, cross-branch isolation, API bounds (Sections L-O) |
| `overlay_branch_mvcc_rescan` | FR6 BranchScan rescan/rewind, T8 acceptance + FR7 GUC ABI, A4 10K-row performance fixture (Sections P/Q/A4) |
| `overlay_branch_mvcc_review` | API/versioning contracts and R15/R18 apply conflict detection (Sections R-API/R-CTX/R-VERSION) |
| `overlay_branch_mvcc_apply` | apply_branch replay paths: per-row (AP1) and set-based batch (AP2) conflict handling |
| `overlay_branch_rentry` | Write-entry hard interception (drift-write, FOR UPDATE, system columns) + R19 snapshot TTL + G06 anti-leak + R21/R23 eager constraint gates |
| `overlay_branch_scope` | Lifecycle ACL hardening (G02) and create_branch scope pre-flight (G01) |
| `overlay_branch_registry` | Schema-epoch registry and DDL drift (A7), branch identity metadata (A9), live branch context (CTX) |
| `overlay_branch_typecanon` | Eager non-PK UNIQUE probe (R24) and PK-identity canonicalization (R25-R27) |
| `overlay_branch_pktypes` | PK identity across ARRAY / INTERVAL / RANGE-multirange / money / jsonb / json (R28-R33) |
| `overlay_branch_index_rls` | INCLUDE and not-ready index gates, RLS, UPSERT clause and float-key identity (R34-R38) |

## L1 — `pg_isolation_regress` (`test/isolation/specs/`)

| Spec | Focus |
|---|---|
| `ob_apply_mutex` | Dual-apply CAS mutex; the loser fast-fails without deadlock |
| `ob_applying_freeze` | `applying` transient state freezes delta writes during the merge |
| `ob_state_inval` | FR4 kickout via the throttled SPI counter; DML hard error on a stale branch |
| `ob_snapshot_mode` | SNAPSHOT freeze contract: MAIN frozen, delta stays visible |
| `ob_branchscan_rescan` | Cross-session fresh ReScan sees a newly committed delta |
| `ob_view_unify_rescan` | Same-CSS ReScan inside a nested-loop/LATERAL plan |
| `pure_delta_upsert` | Pure-delta UPSERT conflict promotion across sessions |
| `pure_delta_update` | Pure-delta UPDATE MAIN-miss permutations |
| `pure_delta_delete` | Pure-delta DELETE MAIN-miss permutations |
| `keyless_basic` | Keyless GUC warning, overlay consistency, independent branches |
| `keyless_pure_delta_repeat` | Keyless synthetic-key stability across repeated UPDATEs |
| `keyless_apply_conflict` | Keyless cross-session apply conflict → `0A000`, branch stays active |
| `keyless_version_chain` | Keyless read-side version-chain resolution: the overlay still shows the branch edit after a concurrent MAIN rewrite moves the anchor's ctid |
| `keyless_upsert` | Keyless cross-session UPSERT arbitration: MAIN-hit re-anchoring, delta-hit key reuse, no-hit synthetic insert; a stale anchor → `0A000` |
| `keyless_delete_invalidation` | Keyless anchor invalidated by a concurrent DELETE: the delta is dropped on the read side, apply → `0A000`, branch stays active |
| `ob_snapshot_vacuum` | SNAPSHOT freeze survives a concurrent MAIN rewrite + `VACUUM` (replication-slot horizon pin) |

## L2 — `pgbench` (`test/bench/`)

Manual only (not a gate): concurrency stress fixtures, the reproducible
performance baseline, the SRF peak-memory probe, and the mixed-foreground /
multi-agent scalability probes. See [bench/README.md](bench/README.md).
