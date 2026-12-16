# AGENTS.md

> Agent-only instructions for the `overlay_branch` PostgreSQL extension
> (standalone repository, built with PGXS).
> This is the "README for agents": context, build/test commands, and hard rules.
> Anything detailed lives in `doc/` — see the index at the end. Do NOT mirror
> trackers or test plans here.

---

## 1. Project overview

A PostgreSQL contrib extension that adds **overlay branch** semantics:

- `use_branch(name)` — the session sees a snapshot + write-redirected view of
  managed tables; writes land in the branch delta, not MAIN.
- `apply_branch(name)` — 3-pass (D→U→I) merge of the branch delta back to MAIN.
- `discard_branch(name)` — drop branch-local writes.

Think "git for SQL rows": xact-scoped, protected by branch-level advisory locks.

**Managed tables** = plain heap tables with a **PRIMARY KEY** (single- or
multi-column; composite keys are fully supported).
No-PK tables are rejected by default; they are supported only as an
**experimental** feature behind the GUC `overlay_branch.keyless_tables`
(`bool`, `PGC_SUSET`, default `off`), which falls back to a best-effort `ctid`
identity (`A:<blk>:<off>` anchored / `S:<seq>` synthetic) after a one-shot
WARNING. See `doc/internals.md` §4.

**Flat version 0.1, no upgrade scripts.** Always mutate `overlay_branch--0.1.sql`
in place — append `CREATE OR REPLACE FUNCTION` / `ALTER TYPE ... ADD ATTRIBUTE`
at the bottom. Never (re)create `--0.1--0.x.sql`.

### Public API (copy these signatures, never guess)

| Callable | Signature | Notes |
|---|---|---|
| `create_branch` | `create_branch(branch_name name) RETURNS integer` | **single argument only** — pre-create user tables in MAIN first. |
| `use_branch` | `use_branch(branch_name name)` / `use_branch(branch_name name, mode text)` | `mode` ∈ `'live'` / `'snapshot'` (the two-argument form has **no** SQL `DEFAULT`); pass `NULL`/empty as the branch name to exit branch mode. |
| `apply_branch` | `apply_branch(branch_name name) RETURNS void` | CAS `active→applying`, then 3-pass merge. |
| `discard_branch` | `discard_branch(branch_name name) RETURNS void` | CAS `active→discarding`, then bulk-delete the delta. |
| `overlay_main_plus_delta` | `overlay_main_plus_delta(tbl regclass) RETURNS SETOF record` | Live latest-wins overlay view; used by tests. |
| `is_active` / `force_invalidation_check` | notify/throttle layer | See `doc/internals.md` §3. |

There is **no `diff_branch`** — it never existed.

---

## 2. Build & install

Always run from the repository root.

```bash
# clean rebuild (drop every stale artifact first)
rm -rf src/*.o src/*.o.d *.so \
       test_output test_output_iso output_iso output_l3 tmp_check tmp_check_iso

# standalone (PGXS) — pg_config on PATH must point at the PG 17 install
make -j4 USE_PGXS=1
make install USE_PGXS=1     # may need sudo
#   Zero-warning policy: gcc -Wall must print 0 warnings + 0 errors.
#   `-Wdeclaration-after-statement` is a HARD FAIL (see §4).
```

---

## 3. Tests

Three layers — do **not** force cross-session races into L3.

```bash
# L3 + L1.
#   PGXS does NOT support `make check`; install first, then run against a
#   running server that has shared_preload_libraries='overlay_branch'.
make installcheck USE_PGXS=1
#   accept: L3 "ok 1..32" + "# All 32 tests passed.", L1 17/17, 0 diff
```

- **L2** — `pgbench` stress harness under `test/bench/`, run manually; see
  `test/bench/README.md`.

**Locale prerequisite for `make installcheck`.** The temp
`initdb` needs a *real, installed* UTF-8 locale. A `LANG`/`LC_*` naming a missing
locale (e.g. `zh_CN.UTF-8` on a bare host) aborts with `invalid locale settings`;
forcing `LANG=C` instead mis-measures multibyte widths and yields bogus
column-width diffs in `mvcc_review` / `rentry`. Use `LC_ALL=C.utf8`.

**Changing or adding a test → baseline management**

1. First run FAILs when you add lines; `cat test_output/regression.diffs` and
   confirm **only `+` lines** (no `-`, no `ERROR:`, no `syntax error`).
2. `cp test_output/results/<FILE>.out test/regress/expected/` (L3),
   or `cp output_iso/results/<SPEC>.out test/isolation/expected/` (L1).
3. Re-run and confirm **0 diff** (`diff -r test_output/results test/regress/expected`,
   `diff -r output_iso/results test/isolation/expected`). Never leave `.diffs`
   files behind.

**Green-Bar = definition of "delivered"** — ALL of: 0-warning build,
**two independent clean rebuilds**, and after rebuild #2 L3 32/32 + L1 17/17
with both `diff -r` = 0 lines.

---

## 4. Critical rules (read before editing C or SQL)

### C code
- **Strict C90 top-declaration.** Declare every local at the top of its block,
  before the first executable line. `-Wdeclaration-after-statement` is a hard fail.
- **Virtual tuple slots**: call `slot_getsomeattrs(slot, N)` before touching
  `tts_values` / `tts_isnull`. `tts_nvalid` is a "valid up to N" marker, not a
  promise the Datums are materialized.
- **Recursive re-entry guards**: balance the static depth / opt-in bool guards in
  the invalidation + planner hooks on every path (use `PG_TRY`/`PG_FINALLY`).
  Never widen the throttle kickout opt-in beyond DML CmdTypes.
- **CMD_UPDATE ProjInfo clone**: skip junk columns (`attnum ≤ 0`) — they point
  into the parent plan and dangle after `ExecEndNode`.
- **Error helpers**: never pass `NULL` to `errtablecol` / `errtableconstraint`.
  Inside the redirect helper, restore the WR counter **before** any
  `ereport(ERROR)`, or the session PANICs on the next command.

### API & SQL harness
- `create_branch` takes **exactly one** argument; the two-argument form never existed.
- pg_regress runs SQL through the backend, **not** the psql lexer: no `\gset`,
  `\set`, `:variable`, `\gexec`, `\if`. Carry a `branch_id` with an inline
  subquery or CTE.
- SQL test files are standalone-idempotent: start with
  `DROP EXTENSION IF EXISTS overlay_branch CASCADE; RESET ALL;
  CREATE EXTENSION IF NOT EXISTS overlay_branch;` plus a
  `Purpose / Coverage / Dependencies` header comment. Register new files in the
  Makefile at a dependency-correct position. Every `PASS:` label must be unique
  across `test/regress/sql/`.

### Locking / concurrency
- **Lock order**: apply/discard take the xact-scoped **Exclusive** branch
  advisory lock **first** (non-blocking `dontWait`), *then* run the CAS
  `active→{applying,discarding}` state UPDATE — both before opening any user
  relation and before the final catalog write. Delta writers take the **Share**
  form (blocking). `use_branch` takes **no** advisory lock.
- Never reintroduce a SHARED→EXCLUSIVE advisory upgrade — it is a classic 40P01
  deadlock.
- **Apply freeze**: STEP ZERO is `UPDATE ... SET state='applying' WHERE
  state='active'` (row-count 0 → ERROR 55000). The write path re-checks
  `state='active'` right before inserting the delta.
- **Plan cache invalidation on branch switch is two steps**:
  `CacheInvalidateRelcacheAll()` **then** `CommandEndInvalidationMessages()`.
  Skipping the second step leaves prepared statements reading MAIN silently.

### Apply path
- **Verify the MAIN row before overwriting it**: fetch by `_base_ctid`, assert
  `xmin == _base_xmin`; mismatch → ERROR 55000. Pure-origin rows skip this.
- **Pure-delta DML loop** is latest-wins (I/U/D) and must NOP when the statement
  produces no net change (otherwise re-apply double-inserts).
- **SET NULL parity**: store the column as JSON `null` — never omit it — on both
  the MAIN and pure-delta paths.
- **R21 INSERT pre-check** fires only for `ONCONFLICT_NONE`: NOT NULL + PK UNIQUE
  checked on the delta **first** (a tombstone `op='D'` legally allows rebirth),
  then MAIN. UPSERT keeps its own 2-phase conflict detection.

### Identity & types
- **Never compare PKs as text.** Use the `TypedKey` struct (real datum +
  typid/typmod/collid + lt/eq `FmgrInfo`) so BPCHAR rtrim, NUMERIC precision, and
  TIMESTAMPTZ timezone differences don't collide.
- **Never call SPI inside a qsort/bsearch comparator** — SPI memory is freed at
  `SPI_finish`, giving a `pfree: invalid pointer` PANIC. Anchor TypedKey memory in
  `TopMemoryContext` (or the scan node's ExprContext).
- SNAPSHOT mode is TTL-bounded; exceeding `overlay_branch.snapshot_max_hold_minutes`
  forcibly exits branch mode (do not let snapshotters pin the MVCC horizon).

### Scope & gating
- Reject at `create_branch` time (0A000/55000), never at execution: partitioned /
  foreign tables, views, matviews, foreign keys.  A **resolvable** non-PK UNIQUE
  (plain, non-partial) is *supported* — the delta keys on the PK and the write
  path enforces it eagerly with `23505`; only an **unresolvable** one (expression
  or partial index) is accepted and surfaces at apply (see `doc/internals.md`
  §3 — "Resolvable non-PK UNIQUE enforcement").
- **Write interceptions** — at the very top of the executor intercept before
  any redirect: `COPY FROM` → 0A000, `MERGE` → 0A000, data-modifying CTE on a
  managed table → 0A000.
- **Write-through choke**: if a managed-table write reaches
  `standard_ExecutorRun` without going through the redirect → ERROR 55000.
- **Never UPDATE the PK column** (0A000) — on both the MAIN and pure-delta paths.
- **Anti-leak (G06)**: PG 17 has no table-level `publish=false` for plain heaps,
  so emit a throttled one-shot WARNING at the four lifecycle entry points, and
  fail open under `PG_TRY` (never break user DML on a publication issue).

---

## 5. Development conventions (apply to EVERY change)

- **Conv-1 — every change ships with a test.** No behavior change (C, catalog SQL,
  hooks, GUC) without an L3 Section or L1 spec covering the positive path and,
  where applicable, the negative error path. Scope: public API → `user` /
  `mvcc_review`; gates / errors → `rentry` / `scope` / `typecanon` / `index_rls`;
  cross-session → `test/isolation/specs/`;
  pure-delta → `puredelta` / `puredelta_mix`.
- **Conv-2 — design first.** Write the design into the matching section of
  `doc/internals.md` BEFORE coding — architecture / catalog → §1; BranchScan →
  §2; concurrency / MVCC → §3; keyless ctid → §4; performance → §5. Then code
  (`include/*.h` → `src/*.c` → `overlay_branch--0.1.sql`), then tests, then
  Green-Bar.
- **Conv-3 — sync the user examples.** For every new/changed public API or
  recommended pattern, open `doc/user_guide.md` and add or update a minimal,
  runnable example block.

**Before declaring done**: Green-Bar passes (§3); docs synced (Conv-2 + Conv-3). No
"trust me" entries.

---

## 6. Commit hygiene

Avoid frequent tiny commits. Batch one milestone / one bug-fix batch — code +
its tests + baseline copy + doc sync — into a **single** commit. Subject format:
`overlay_branch: <short description>` (Chinese is fine inside the description when
clearer).

---

## 7. Documentation index

| File | What it covers |
|---|---|
| `README.md` | Human-facing feature overview + quick start. |
| `doc/user_guide.md` | Copy-pasteable user scenarios (keep in sync — Conv-3). |
| `doc/internals.md` | The single internal doc: architecture, BranchScan, concurrency, keyless ctid, performance, invariants. |
| `test/README.md` | Test layout: L3 / L1 / L2 suites and how to run them. |
| `test/bench/README.md` | L2 `pgbench` stress harness. |
