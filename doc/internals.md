# Overlay Branch Internal Implementation

> Internals of the `overlay_branch` extension: module layout, architecture,
> BranchScan, concurrency control, keyless ctid identity, performance and key
> invariants. The only user-facing companion is [user_guide.md](user_guide.md)
> (runnable SQL examples).

---

## Contents

- [0. Module structure](#0-module-structure)
- [1. Architecture and basic implementation](#1-architecture-and-basic-implementation)
  - [1.1 Overview & the four-layer architecture](#11-overview--the-four-layer-architecture)
  - [1.2 Branch model: write redirect + read overlay](#12-branch-model-write-redirect--read-overlay)
  - [1.3 Apply semantics & conflict detection](#13-apply-semantics--conflict-detection)
  - [1.4 Catalog tables](#14-catalog-tables)
  - [1.5 The PK as row identity](#15-the-pk-as-row-identity)
  - [1.6 Incremental write path](#16-incremental-write-path)
  - [1.7 Incremental read path](#17-incremental-read-path)
  - [1.8 Scope & gating + ACL double-defense](#18-scope--gating--acl-double-defense)
- [2. BranchScan implementation](#2-branchscan-implementation)
  - [2.1 Injection mechanism](#21-injection-mechanism)
  - [2.2 The 2-pass overlay algorithm and the streaming iterator](#22-the-2-pass-overlay-algorithm-and-the-streaming-iterator)
  - [2.3 P0 PK-equality fast path (`WHERE pk = const`)](#23-p0-pk-equality-fast-path-where-pk--const)
  - [2.4 Predicate pushdown for `IN` / range / `OR`](#24-predicate-pushdown-for-in--range--or)
  - [2.5 DML-target BranchScan (ACC-1) and read sources](#25-dml-target-branchscan-acc-1-and-read-sources)
  - [2.6 Executor unpacking protocol](#26-executor-unpacking-protocol)
  - [2.7 ReScan semantics](#27-rescan-semantics)
  - [2.8 MemoryContext lifetime hard constraint](#28-memorycontext-lifetime-hard-constraint)
- [3. Concurrency control](#3-concurrency-control)
  - [3.1 The four-layer concurrency defense tower](#31-the-four-layer-concurrency-defense-tower)
  - [3.2 Layer 1 - cross-session state invalidation](#32-layer-1---cross-session-state-invalidation)
  - [3.3 Layer 2 - branch-level advisory lock](#33-layer-2---branch-level-advisory-lock)
  - [3.4 Layer 3 - `applying` transient state + delta-write guard](#34-layer-3---applying-transient-state--delta-write-guard)
  - [3.5 Layer 4 - SNAPSHOT vs LIVE mode](#35-layer-4---snapshot-vs-live-mode)
  - [3.6 FR6 BranchScan ReScan freshness](#36-fr6-branchscan-rescan-freshness)
  - [3.7 Apply/discard idempotency and the D→U→I replay](#37-applydiscard-idempotency-and-the-dui-replay)
  - [3.8 Mandatory engineering conventions](#38-mandatory-engineering-conventions)
- [4. Keyless ctid identity (experimental)](#4-keyless-ctid-identity-experimental)
  - [4.1 Goals & non-goals](#41-goals--non-goals)
  - [4.2 GUC semantics](#42-guc-semantics)
  - [4.3 Anchor identity encoding](#43-anchor-identity-encoding)
  - [4.4 Write / read / apply path mapping](#44-write--read--apply-path-mapping)
  - [4.5 Anchor-invalidation triggers](#45-anchor-invalidation-triggers)
  - [4.6 Persistence & retention](#46-persistence--retention)
  - [4.7 Scope](#47-scope)
- [5. Performance](#5-performance)
  - [5.1 Performance model & notation](#51-performance-model--notation)
  - [5.2 Identified bottlenecks / first-round measurement conclusions](#52-identified-bottlenecks--first-round-measurement-conclusions)
  - [5.3 Read-path optimizations](#53-read-path-optimizations)
  - [5.4 Write-path optimization WR-1 and redundant index](#54-write-path-optimization-wr-1-and-redundant-index)
  - [5.5 Apply batching (AP-1)](#55-apply-batching-ap-1)
  - [5.6 Delta size: observability](#56-delta-size-observability)
  - [5.7 Measurement pitfalls](#57-measurement-pitfalls)
  - [5.8 Baseline methodology](#58-baseline-methodology)
- [6. Key invariants and corner cases](#6-key-invariants-and-corner-cases)
  - [6.1 Invariants](#61-invariants)
  - [6.2 Corner cases](#62-corner-cases)

---

## 0. Module structure

| File | Responsibility |
|------|------|
| [overlay_branch.c](../src/overlay_branch.c) | `_PG_init`, GUCs, executor + utility hooks, guards, SQL dispatch, `overlay_main_plus_delta` SRF |
| [branch_lifecycle.c](../src/branch_lifecycle.c) | create/use/apply/discard, advisory lock + CAS, snapshot/mode caches, NOTIFY, invalidation, ACL |
| [write_redirect.c](../src/write_redirect.c) | redirect INSERT/UPDATE/DELETE, pure-delta target rows, UPSERT promotion, RETURNING |
| [delta_store.c](../src/delta_store.c) | PK/tuple serialization, `old_version` token, delta-table SPI, typed PK compare |
| [branch_scan.c](../src/branch_scan.c) | planner hook, CustomScan 2-pass overlay, cost model, pathlist pruning |

All logic is in the five `.c` files; `include/*.h` holds declarations only.

---

## 1. Architecture and basic implementation

### 1.1 Overview & the four-layer architecture

`overlay_branch` adds git-like draft branches over plain heap tables: MAIN is
never copied or written inside a branch, which stores only its own delta. Reads
overlay MAIN with the delta; the branch is resolved with `apply_branch` (3-pass
merge) or `discard_branch`. The real primitive is **Overlay Scan + Redirected
Modify + Transactional Apply**; `create_branch` is a thin SQL skin over it.

- **Layer 1 — Branch Context**: `BranchExecContext` (`bid`, `mode`, `stmt_snap`)
  is bound once per statement in `overlay_ExecutorStart` and kept on a fixed
  backend-local stack rather than in `es_query_cxt` (an error abort skips
  `ExecutorEnd`); recovery runs through the transaction and subtransaction-abort
  callbacks.
- **Layer 2 — Write Redirect**: intercepts at `ExecutorRun` before `ModifyTable`,
  routing mutations into the Delta Store so no MAIN heap write occurs.
- **Layer 3 — BranchScan**: a `CustomScan` replacing ordinary relation scans
  while a branch is active, producing the MAIN ⊕ Delta overlay.
- **Layer 4 — Delta Store**: latest-wins tuple deltas per
  `(branch_id, relid, pk)`.

### 1.2 Branch model: write redirect + read overlay

A branch is `{ base_snapshot, delta_tables, metadata }`. In branch mode an
UPDATE/DELETE does not touch MAIN; it writes a delta row
`(branch_id, op, pk, new_tuple, old_version)`. Reads are
`BranchScan(t) = BaseScan(t @ base_snapshot) ⊕ DeltaScan(t)` with delta priority:
a delta UPDATE overwrites the base tuple, a delta DELETE masks it, and a delta
INSERT is additionally returned.

- **Live** (default): Read Committed MAIN + overlay — the branch sees the latest
  MAIN unless it modified the row itself. A workspace, not a strict fork.
- **Snapshot**: freezes the MAIN read view on entry; later MAIN writes are
  invisible while the delta stays latest-committed. The freeze is backed by a
  session-scoped replication slot that pins the cluster MVCC horizon (§3.9), so a
  concurrent `VACUUM` cannot reclaim the MAIN row versions the view still needs.
  Bounded by `overlay_branch.snapshot_max_hold_minutes`; on timeout the session is
  forcibly exited (read-only sessions included — see §3.5) so long-lived
  snapshotters cannot pin the MVCC horizon indefinitely.

### 1.3 Apply semantics & conflict detection

`apply_branch` re-validates the branch result and merges it into MAIN (not
`MERGE`) **inside the caller's transaction** — there is no autonomous/independent
SPI transaction; the 3-pass DML and the catalog state updates share the caller's
xact, so any conflict, error, or crash rolls everything back together (`applying`
reverts to `active` via MVCC). Order is **Pass 1 DELETE** (child→parent FK safe),
**Pass 2
UPDATE** (conflict detection here), **Pass 3 INSERT** (parent→child FK safe).

Conflict detection uses `old_version = "<blk>:<off>-x<xmin>"` (`ctid:xmin`): the
MAIN row is fetched by `_base_ctid` and its `xmin` must equal the recorded
`_base_xmin` (mismatch → ERROR 55000); pure-origin rows skip the check. A single
codec (`overlay_base_ver_*`) is shared by the write path, apply and the read
path. **HOT secondary check**: since a HOT update leaves `ctid`/`xmin` unchanged
while rewriting data columns, the `_base` image in the delta is compared against
the current MAIN row, normalized by key. The `_base` image shares the top-level
JSON key namespace with the user columns, so a relation that declares a column
literally named `_base` is detected at apply-info build time and the whole
secondary check is skipped for it (its `_base` key is ordinary user data, not a
base image).

**Pure-delta rules** (`old_version IS NULL` = the row never existed in MAIN):
`op=D` (inserted then deleted inside the branch) is a NOP; `op=I` goes to Pass 3.
An `op=U` row always carries a version token — the MAIN baseline it was derived
from, or (after a DELETE→re-INSERT rebirth collapse, §1.6) the token of the deleted
MAIN row — so Pass 2 validates it; a pure-delta UPDATE with no MAIN baseline is
materialised by Pass 3. **PK type
constraint**: the chain must use the typmod-aware type name and `rtrim` BPCHAR
keys on both sides, else `BPCHAR(N)` / `NUMERIC(p,s)` keys mismatch.

**Identity columns.** A `GENERATED ... AS IDENTITY` column replays like any other
column, but PostgreSQL rejects a non-`DEFAULT` assignment to a `GENERATED ALWAYS`
column. The INSERT passes therefore append `OVERRIDING SYSTEM VALUE` (a no-op for
plain and `BY DEFAULT` tables) so the sequence-assigned value the branch stored is
written verbatim; the UPDATE passes drop every `ATTRIBUTE_IDENTITY_ALWAYS` column
from their SET list (the `upd_colnames` alias excludes them — `BY DEFAULT` and plain
columns are unaffected), since such a column can never change under a branch
UPDATE. The sequence is advanced on the branch's own INSERT at write-redirect time,
so apply never consumes it.

### 1.4 Catalog tables

`pg_branch`: `branch_id` (sequence-backed), `branch_name` (unique), `owner`
(drives ACL), `created_at`, `mode` (`live`/`snapshot`), `state`
(`active`/`applying`/`applied`/`discarding`/`discarded`), plus the drift/identity
columns `schema_hash`, `creation_snapshot_xmin`, `tablespace_list`,
`col_signature`. `pg_branch_delta`: `branch_id`, `relid`, `key` (PK values as
JSON), `op` ∈ `I`/`U`/`D`, `old_version` (conflict token), `tuple_data` (row JSON,
`NULL` for DELETE), PK `(branch_id, relid, key)`.

The registry schema fingerprint is written **lazily** at the first
`use_branch`/`apply_branch`, so `create_branch → CREATE TABLE → use_branch` keeps
working and the snapshot is taken at entry time. The populate INSERT is
`ON CONFLICT (branch_id, relid) DO NOTHING` so two sessions entering a fresh
branch at once cannot collide on `pg_branch_registry_pkey`; in `apply_branch` the
drift-check/populate runs **under** the branch advisory lock (§3.3).

### 1.5 The PK as row identity

The PK is the durable row identity within a branch: the delta key is the JSON
array of its key-column values, unique with `(branch_id, relid)`. The typed
comparator (`overlay_typed_pk_cmp`) declares two keys equal only when **every**
column matches — an early return on the first equal column would alias distinct
rows and mask a real PK mutation. UPDATE/DELETE derive the key from the MAIN row
fetched by ctid; BranchScan Pass 1 serializes each MAIN PK and `bsearch`es the
delta; INSERT probes delta and MAIN independently for UPSERT promotion;
`old_version` derives from `ctid + xmin`. No-PK tables are rejected by default;
`overlay_branch.keyless_tables=on` falls back to a best-effort ctid anchor after
a one-shot WARNING (§4).

**The identity text is canonical.** The key renders each PK value through its
type output function and `escape_json`, so two `=`-equal PK values must render to
the same text — otherwise the delta PK holds two rows for one logical row, every
text-key probe (R21 delta pre-check, the UPSERT Phase I probe, the O(1) delta
lookup) misses the shadowing row, and an `=`-equal branch INSERT silently
succeeds instead of raising `23505` (or duplicates under `DO NOTHING`). The
write-path slot serializer and the const-literal serializer apply the identical
normalization byte-for-byte.

Types whose output is not a pure function of an `=`-equality class are folded
before rendering; the fold is always **element-wise** for array / range /
multirange / jsonb containers, and a DOMAIN is peeled with `getBaseType()` (then
`get_element_type()`) first, so an array of a domain and a domain over an array
both resolve to the element type.

| Type / trait | Fold | Why (equal values that print differently) |
|---|---|---|
| NUMERIC | scale-trim trailing zeros | `1.0` / `1.00` |
| BPCHAR | r-trim | blank-padded comparison |
| FLOAT4 / FLOAT8 | `-0.0` → `+0.0` | `-0` / `0` |
| INTERVAL | re-express as one span | `1 mon` = `30 days`, `1 day` = `24:00:00` |
| range / multirange | fold each finite bound (and each element range) through the subtype's fold | `'[1.0,2.0)'` / `'[1,2)'` |
| jsonb | re-parse and trim every numeric at any depth | `'{"a":1.0}'` = `'{"a":1.00}'` |
| array / container | rebuild element-wise, preserving shape and lower bounds | `array_eq` is element-wise, `array_out` prints elements |

**Containers fold structurally.** Each container descends into its subtype and
re-serializes preserving structure — same shape and lower bounds (array), bound
inclusivity/infinities (range), sorted non-overlapping elements (multirange);
discrete ranges (`int4range`, …) are already canonical on input. Flattening an
array (`unnest`) would collapse two genuinely distinct keys (a different
shape/bound is a *different* `array_eq` value) and invent a false `23505`.

**Refused on a PK column (G01, §1.8).** A non-deterministic (ICU) collation
(category 8) and `citext` (category 9) each collapse distinct byte strings into
one equality class while still printing them differently (`'foo' = 'FOO'`), so no
stable text key exists: the delta key would split one logical row, let an
`=`-equal INSERT bypass `23505`, and fail `apply_branch` on a duplicate. `citext`
is caught by a recursive fixpoint walking both the domain (`typbasetype`) and
array (`typelem`, `typlen = -1`) edges, so a domain chain, `citext[]`, or an array
of a domain over `citext` is refused too. Both refusals test only the PK's **key**
columns; the same type on a non-PK column is not an identity column and stays
legal.

**Only the PK's key columns are the identity — an INCLUDE column is not.** A
`PRIMARY KEY (a) INCLUDE (b)` index reports `indnatts = 2` but `indnkeyatts = 1`.
Every identity / uniqueness computation must read the key prefix (`indnkeyatts`,
`i.indkey[0:indnkeyatts-1]`, `ii_NumIndexKeyAttrs`), never the full attribute
count: reading `indnatts` widens the identity with a payload column, so an
in-branch UPDATE of `b` looks like a PK mutation (0A000) although native allows
it, and the eager UNIQUE probe folds the INCLUDE column into the conflict key.

**GUC-dependent output is pinned.** TimeZone / DateStyle (date-time family),
IntervalStyle (`interval`), extra_float_digits (`float4` / `float8`),
bytea_output (`bytea`) and lc_monetary (`money`) all read the session. Both
serializers — the identity key and the delta payload `tuple_data` — render inside
a `GUC_ACTION_SAVE` nest pinned to `UTC`, `ISO, MDY`, `postgres`, `1`, `hex`, `C`
(unwound on any error), so the same instant cannot render to two identity texts.
The payload pin covers the types whose text is not self-describing (`timestamp`,
`timestamptz`, `date`, `interval`, `float4`, `float8`, `money`); `timestamptz`
because `DateStyle` still reorders its fields; `timetz` (no date) and `bytea` (two
spellings) round-trip and skip it. A range / multirange over a pinned subtype
inherits the pin, as does an array of one; GUC-insensitive types (int, text,
uuid, …) skip it.

**json / jsonb payloads bypass the reader's input function.**
`jsonb_populate_record()` splices a JSON value straight into the column instead
of calling its input function, so `ob_serialize_tuple()` emits a `json` / `jsonb`
column verbatim (no escaping) and the reader copies it back; a JSON-string value
would otherwise corrupt every BranchScan read, delta probe and apply write-back.
Arrays (`jsonb[]`) are unaffected (the reader calls `array_in()` on element
strings). A jsonb JSON-`null` folds to SQL `NULL` on the way back (documented
limitation).

**`money` is pinned in both directions.** `cash_out` and `cash_in` both read
`lc_monetary`, and `cash_in` accepts only the reading session's own symbol and
separators, so the pin must also cover the read-side re-parse sites.
Container/domain-aware predicates (`ob_type_needs_lc_monetary_pin` /
`ob_relation_needs_lc_monetary_pin`) gate four extra sites beyond the two
serializers: BranchScan read-back, the PK/UNIQUE delta conflict probe, the UPSERT
Phase I arbiter, and both apply replays. Each wraps pin/unpin in
`PG_TRY`/`PG_FINALLY` so an error mid-parse never leaves the session on
`lc_monetary = C`; the gate is false for a money-free relation.

**The conflict probes render under the same pin.** The write-side duplicate-key
probes (PK/UNIQUE delta probe `ob_unique_target_conflict`, UPSERT arbiters, R21
MAIN pre-check) render a *live candidate* column and bind it back as
`col = $n::text::<type>`, so the render must round-trip. Every GUC-sensitive type
is self-consistent under the session's own GUC except `float4` / `float8`, whose
output under a *lowered* `extra_float_digits` is lossy (`0.1 + 0.2` prints `0.3`),
so the probe matched nothing and silently accepted a duplicate MAIN rejects with
`23505`. The probes funnel the render through `ob_canonical_output()` (pins
`extra_float_digits`; gated by `ob_type_needs_extra_float_digits_pin`, a
domain/container recursion matching only `FLOAT4OID` / `FLOAT8OID`; a no-op for
every other type).

### 1.6 Incremental write path

Entry is the `ExecutorRun` intercept. Core invariant: the MAIN heap is never
written; every change is appended/overwritten into the delta by
`overlay_delta_insert`, idempotent on `(branch_id, relid, key)`.

**Rebirth collapse.** The delta key is `(branch_id, relid, key)`, so a DELETE
followed by a re-INSERT of the same PK overwrites the tombstone. Storing a plain
INSERT (`op='I'`, `old_version NULL`) would lose the MAIN baseline and make apply
Pass 3 raise a spurious "MAIN row already present". So the R21 pre-check permits
the rebirth while a tombstone is present, and `overlay_delta_insert` rewrites a
`D → I` overwrite carrying a MAIN baseline (`d.op='D'` with `d.old_version IS NOT
NULL`, incoming `op='I'` with `old_version NULL`) to `op='U'`, keeping the deleted
row's token — the net effect "replace the MAIN row" is exactly what the apply
UPDATE pass replays. A pure-delta tombstone (no MAIN baseline) still collapses to
a plain INSERT.

**Locating the `ModifyTableState`.** The planner places `ModifyTable` at the plan
root for every supported top-level DML, so the intercept takes
`mt = queryDesc->planstate` directly; a defensive DFS (stopping at scan nodes)
covers a hypothetical wrapping node. The found node is held in a **local** only:
`queryDesc->planstate` names the whole tree for `ExecEndPlan`, so overwriting it
would leak the wrappers above.

**UPDATE / DELETE**, per junk subplan row: read the ctid from the junk slot;
re-fetch a clean row by ctid (under the overlay-helper recursion guard so the
planner hook does not re-inject BranchScan into its SPI SELECT); compute
`old_version`; for UPDATE merge the SET columns into the clean row (PK may not
change; `SET col = NULL` is stored as JSON `null`); serialize PK/tuple; write the
delta row.

**INSERT + UPSERT** does a 2-phase conflict check (delta, then MAIN) and
dispatches on `(main_hit, pure_hit, oc_action)`. The delta is the latest visible
version — it shadows MAIN — so a delta hit always wins: both the `WHERE`
predicate and the `SET` post-image are evaluated against the delta row when one
exists, never the stale MAIN row.

| main_hit | pure_hit | oc_action | promo | Meaning |
|---|---|---|---|---|
| false | false | NONE/DO_UPD/DO_NOTHING | 1 | no conflict → plain INSERT |
| any | any | DO_NOTHING | 0 | skip |
| true | false | DO_UPD + WHERE ok | 2 | UPDATE MAIN row (first touch) |
| false | true | DO_UPD + WHERE ok | 3 | UPDATE pure-delta row |
| true | true | DO_UPD + WHERE ok | 3 | delta shadows MAIN |

The Phase II MAIN probe engages for **any** keyed table, single- or composite-PK
alike (and for a keyless table with a resolved UNIQUE arbiter): one
`col = $n::text::<type>` conjunct per key column, the same text round-trip as R21
so BPCHAR / NUMERIC / TIMESTAMPTZ compare as typed values. A NULL key column
leaves the probe unmatched (NULL never conflicts) → plain INSERT. Gating on the
single-column fast path alone would skip a composite PK and misclassify every
`ON CONFLICT` as fresh.

**Delta tombstone shadows MAIN.** Phase I records the delta's latest op for the
key, including `op='D'` tombstones. A tombstone means the branch deleted the row,
so `INSERT ... ON CONFLICT` after a branch-local DELETE must rebirth it: the Phase
II MAIN probe is suppressed and the dispatch falls through to `promo=1`, where the
rebirth collapse rewrites the overwrite into `op='U'` ("Rebirth collapse"). Else
Phase I saw no hit, Phase II re-found the MAIN row, and the row silently vanished
from the branch for `DO NOTHING` / `DO UPDATE ... WHERE <false>`.

**Delta-first shadow on the arbiter / targetless probes.** The PK path's Phase I
reads the delta by `key` and sees a tombstone directly; the **arbiter** path
matches the stored *image*, which a tombstone lacks and an `op='U'` rewrites —
so after a branch DELETE, or an UPDATE that moved the arbiter value, Phase I
finds nothing and Phase II re-finds the stale MAIN row (resurrecting a removed
row, or `DO UPDATE`-ing one the branch already changed). The MAIN probe (and its
per-index sibling `ob_unique_target_conflict` on the targetless `DO NOTHING`
path) therefore excludes any shadowed MAIN row via a `NOT EXISTS` over the delta
matched on `d.old_version = <the row's "<blk>:<off>-x<xmin>" token>`. An UPDATE
that leaves the arbiter value unchanged still hits Phase I by its stored image.

**Same-statement duplicate arbiter keys.** The command counter does not advance
between the rows of one command, so the probes cannot see a delta row written by
an earlier row of the *same* command. The INSERT loop keeps a per-statement hash
set of the arbitration keys already claimed, keyed by **typed** column values (so
`=`-equal rows with different text forms still collide, composite keys included).
The claim columns are the PK columns, or the resolved non-PK UNIQUE arbiter
columns; the set is built for any PK table and for a keyless table whose arbiter
resolves to a single non-partial plain-column UNIQUE index. A row claims its key
when written (`promo=1/2/3`), not on a skip; a `DO UPDATE` that moves a non-PK
UNIQUE arbiter column also claims the **post-image** key. A later candidate whose
key is claimed reproduces native behavior: plain INSERT → `23505`, `DO UPDATE` →
`21000` (`cardinality_violation`), `DO NOTHING` → skip (first row wins). A keyless
table with no resolved arbiter builds no set, as upstream. Three boundaries
refine the claim set:

- **A claim is scoped to one index.** The hashed key carries the claim's UNIQUE
  index OID, so two *different* indexes over the same column type never collide:
  a value satisfying index `u` must not be mistaken for a claim taken by index
  `w` (else a table with `u int UNIQUE, w int UNIQUE` raises a spurious
  cross-index `23505`).
- **A NON-primary arbiter also claims the real PK** (under a distinct scope),
  and the `promo=1` INSERT pass probes it first. The two conflict phases plus R21
  probe only the *proposed* PK, so without this a command whose two NEW rows share
  the PK — yet differ in the arbiter column — would silently insert both; native
  enforces the PK index on every inserted row and hard-errors `23505` (under
  `DO UPDATE` and `DO NOTHING` alike).
- **A TARGETLESS `DO NOTHING` consults every UNIQUE index, the same-statement set
  included.** A later row of one command that duplicates a non-PK UNIQUE value an
  earlier row wrote is therefore **skipped** (native parity), never a spurious
  `23505`.

**Same-command rewritten-MAIN shadow.** A `DO UPDATE` that rewrites a MAIN row
(`promo=2`) leaves that row's heap image physically in place, still carrying its
old arbiter value — only the *delta* records the new image, and that delta is
invisible to the sibling rows of the *same* command (the command counter has not
advanced). A later row proposing the **freed** old arbiter value would therefore
re-match the stale MAIN image and be mis-dispatched (a false `21000`, "cannot
affect row a second time"). The INSERT loop keeps a per-statement list of the
MAIN ctids this command has rewritten; the Phase II MAIN arbiter probe discards a
hit whose ctid is on that list, and the per-index
`ob_unique_target_conflict` / `ob_other_unique_conflict` probe excludes them with
a `m.ctid NOT IN (...)`. The freed candidate then proceeds to `promo=1` and
INSERTs — native parity. This is the same-command counterpart of the
committed-delta "Delta-first shadow" above: that `NOT EXISTS` covers delta rows
committed by an *earlier* command, this list covers rows rewritten by the
*current* one. A row that proposes the **moved-to** value instead still collides
with the claimed post-image key and raises `21000`.

**Eager NOT NULL / CHECK validation.** The write-redirect short-circuits
`standard_ExecutorRun()`, so the executor's `ExecConstraints()` never runs and an
invalid post-image would land in the delta to be rejected only at apply. The path
therefore calls `ExecConstraints()` on the post-image BEFORE
`overlay_delta_insert`, so a branch-local UPDATE/INSERT/UPSERT fails eagerly with
the native SQLSTATE (`23502` NOT NULL / `23514` CHECK) and detail. For
`INSERT ... ON CONFLICT` the check runs on the **candidate** row before conflict
resolution (mirroring `ExecInsert()`) and again on the merged row for a
`DO UPDATE` (mirroring `ExecUpdate()`), so an invalid candidate is rejected even
when `DO UPDATE` / `DO NOTHING` would discard it.

**Eager RLS `WITH CHECK` replay.** The **`USING`** half is injected by the
planner as a filter, so the branch scan and read sources inherit it. The
**`WITH CHECK`** half runs via `ExecWithCheckOptions()`, which the short-circuit
skips, so the helper replays it with the **same `WCOKind` native uses**:
`WCO_RLS_INSERT_CHECK` on the INSERT candidate (before conflict resolution);
`WCO_RLS_UPDATE_CHECK` on a plain UPDATE *and* on the new image of an
`ON CONFLICT DO UPDATE`; `WCO_RLS_CONFLICT_CHECK` on the *pre-image* the conflict
matched (the two are not interchangeable: `CONFLICT_CHECK` carries `USING`,
`UPDATE_CHECK` carries `WITH CHECK`). All run before `overlay_delta_insert`; a
no-op without RLS policy.

**INSERT uniqueness pre-check (R21).** Before a promoted INSERT row is written,
the redirect probes the delta and then MAIN for the same identity, so a
branch-local INSERT duplicating an existing key fails eagerly with `23505` before
any delta write (else it would surface only at `apply_branch`). It covers single-
and multi-column PKs: the delta probe binds the full serialized PK identity (the
composite JSON key *is* the delta `key`), and the MAIN probe folds a per-PK-column
`col = $n::text::<type>` `WHERE`. A delta tombstone (`op='D'`) makes the MAIN row
invisible, so the MAIN probe is skipped and the rebirth is permitted ("Rebirth
collapse").

**Resolvable non-PK UNIQUE enforcement.** A branch-local plain INSERT or UPSERT
fall-through that would duplicate a non-primary `UNIQUE` value is rejected
eagerly with `23505`, matching native, instead of surfacing only at apply. The
probe binds the indexed columns as text against the delta (live `I`/`U` rows) and
the shadow-aware MAIN side, plus the per-statement claimed set (the command
counter does not advance between rows of one command). Only plain-column,
non-partial indexes are probed; an expression or partial index is not resolvable
and surfaces at apply.

**Eager UPDATE uniqueness.** `CMD_UPDATE` probes every resolvable non-PK `UNIQUE`
index for each merged post-image, **excluding the row being rewritten** by its
MAIN anchor ctid and its delta key — without that exclusion the row's own anchor
(old values) or pre-image delta row would raise a spurious `23505`. An UPSERT
`DO UPDATE` post-image is enforced identically.

**DEFERRABLE INITIALLY DEFERRED** indexes are checked by native only at COMMIT,
so the redirect's eager `23505` probes are suppressed for them and a transient
duplicate is left to MAIN's real constraint at apply. The skip reads the runtime
mode from `pg_constraint.condeferred` (not `pg_index.indimmediate`, which is
`false` for both DEFERRED and IMMEDIATE); `DEFERRABLE INITIALLY IMMEDIATE` and
`NOT DEFERRABLE` stay eager.

**A not-ready index is not eagerly enforced.** Native skips any index with
`ii_ReadyForInserts = false`; the redirect's probes apply the same gate, else
they would raise a spurious `23505` for a write native accepts (classic case: a
`UNIQUE` left not-ready by an aborted `CREATE INDEX CONCURRENTLY`).

**Arbiter selection and the eager residual check.** `ON CONFLICT (target)`
resolves to exactly one arbiter index. A **PK arbiter** keeps the fast
`d.key` / PK-ctid probe; a **non-primary UNIQUE arbiter** rebinds both phases to
the arbiter columns and writes the delta under the *conflicted* row's real
identity. An arbiter that does **not** resolve to exactly one non-partial UNIQUE
index over plain columns (expression, partial, or several inferred) is **refused
(0A000)** for both keyed and keyless tables. A **targetless** `DO NOTHING`
scans the PK and every other resolvable plain-column, non-partial unique index.
When the arbiter does not match, the PK is re-checked through the R21 path and
every remaining resolvable unique index through a delta+MAIN probe, so a native
`23505` is raised before any delta write.

**Pure-delta target rows (synthetic ctid).** A row existing only in the delta
(op `I`/`U`, no MAIN baseline) has no physical ctid, so the DML-target BranchScan
stamps it with a **synthetic ctid** (block `OB_SYNTH_CTID_BLOCK`, offset = the
1-based index of the row's delta key in the scan's key list). The redirect loop
sees "no ctid" from `slot_get_ctid_cstr()`, calls
`overlay_dml_target_pure_delta_key()` to resolve the key, reconstructs the
pre-image from the delta payload, and processes the row **inline** like a
MAIN-anchored one (same SET-merge / post-image / eager-constraint path, then
`overlay_delta_insert` with `op='U'`/`'D'` and the stored key). The executor has
already applied the statement's join/qual filtering, so every row reaching the
redirect is one the DML targets — no separate qual pass, no whole-table special
case. The DML target is bounded to `OB_SYNTH_MAX_IDX` such rows per statement.

**RETURNING** captures the affected rows into `es_query_cxt` slots and replays
them through the plan's `DestReceiver`. Since the write path short-circuits
`standard_ExecutorRun()`, the replay must itself bracket `receiveSlot()` with
`rStartup` / `rShutdown` as `standard_ExecutorRun()` does for a `sendTuples`
plan. This is load-bearing for a receiver that allocates in `rStartup` — SPI's
`DestSPI` creates its `SPITupleTable` there, so omitting it aborts
`spi_printtup()` with "improper call to spi_printtup" (plpgsql
`DML ... RETURNING ... INTO`) and breaks the zero-row tuple-count check. The
bracket runs whenever the plan `hasReturning`, including zero rows.

**EXPLAIN ANALYZE root-node instrumentation.** The same short-circuit means the
ModifyTable node's `ExecProcNode` never runs, so its `Instrumentation` is never
started and EXPLAIN ANALYZE prints the root as `(never executed)`. The replay
brackets itself with one `InstrStartNode` / `InstrStopNode(rows)` pair (rows =
RETURNING cardinality, 0 without RETURNING). On the UPSERT path it also
reproduces the two `nodeModifyTable.c` counters by hand: `InstrCountTuples2` per
proposed row that found a conflict, `InstrCountFiltered1` per conflict removed by
`DO UPDATE ... WHERE`, so `Tuples Inserted`, `Conflicting Tuples` and
`Rows Removed by Conflict Filter` match stock. No-ops without instrumentation.

A UPSERT whose `DO UPDATE SET` targetlist touches a PK column is refused
(`0A000`, promo 2/3) before any delta write: the delta row is keyed by the
conflict identity (pre-image PK), so a mutated post-image PK would desync
the delta key from the payload, exactly as on the plain UPDATE path.

**Slot aliasing: `WHERE` evaluation and the promo SET-merge.** The
`DO UPDATE ... WHERE` predicate and the promo 2/3 `SET` projection run with the
ModifyTable per-tuple `ExprContext` bound to slots the write path does not own:
`ecxt_scantuple` is the caller's live pre-image, `ecxt_innertuple` the plan's
EXCLUDED slot (the subplan's current-row slot, refilled by `ExecProcNode` for the
*next* row on a multi-row UPSERT). The evaluation must therefore save and restore
the incoming `ecxt_*` pointers rather than `ExecClearTuple` them: clearing makes
`TupIsNull()` misreport a populated row (the `WHERE` case), and on the next row
releases the tuple behind the freshly fetched EXCLUDED values, so a varlena
`EXCLUDED.*` read faults on freed memory (the multi-row `SET` case). Any slot
handed to an `ExprContext` and read afterwards follows this discipline.

### 1.7 Incremental read path

A streaming iterator over MAIN and the delta:

- **Pass 1**: scan MAIN row by row, serialize the PK and `bsearch` the sorted
  delta — no match emits the MAIN row, a DELETE match drops it, an I/U match
  emits the delta override.
- **Pass 2**: emit deltas not consumed by Pass 1 (pure INSERT / UPDATE orphans).

Rows are emitted on demand (one per `next()`), so `LIMIT`/cursors stop early.
Cost is O(M log M + N log M) (sort the delta once, then `bsearch` per MAIN row);
the delta PK guarantees key uniqueness, so no executor-level dedup is needed. A
**P0 PK-equality fast path** handles `WHERE pk = const` with one delta and one
MAIN row, and comparison is typed (native btree operators, not `strcmp`) so
BPCHAR / NUMERIC / TIMESTAMPTZ stay correct (§2).

### 1.8 Scope & gating + ACL double-defense

Unsupported objects are rejected at `create_branch` time (0A000/55000). The G01
support matrix has **eleven categories**, checked "most user-harmful first" so
the first hit is reported:

1. Foreign keys.
2. User triggers.
3. Partitioned tables (`relkind` `p`/`I` or `relispartition`).
4. Inherited tables (`pg_inherits`).
5. UNLOGGED tables.
6. `GENERATED STORED` columns.
7. Any `relkind` other than ordinary table (`r`) / sequence (`S`) / btree index
   (`i`) — foreign tables, views, matviews, …
8. A non-deterministic (ICU) collation on a PRIMARY KEY column.
9. A `citext` PRIMARY KEY column, reached through any chain of domain
   (`typbasetype`) and array (`typelem`, `typlen = -1`) wrappers — e.g. `citext[]`,
   a domain over `citext`, a domain over `citext[]`, an array of such a domain.
10. A PRIMARY KEY declared `DEFERRABLE INITIALLY DEFERRED`.
11. An EXCLUDE constraint.

Temporary relations are deliberately **out of scope**: a session-local temp
table lives in `pg_temp_<n>` and its TOAST table in `pg_toast_temp_<n>`
(`relkind` `t`). Neither is overlay-managed (a temp relation is private to one
backend and can never be part of the shared MAIN a different session applies
into), so every category skips schemas matching `^pg_(toast_)?temp_`. Without
this exclusion category 7 would flag the temp TOAST table and refuse
`create_branch` for the whole database merely because the calling session had
created a temp table with a varlena column.

Categories 8 and 9 are refused because their equality classes cannot be
represented by a canonical text delta key (§1.5); both probes test only the PK's
**key** columns (`i.indkey[0:i.indnkeyatts-1]`), so an INCLUDE (non-key) column
stays legal. Category 10 is refused because the delta identity key **is** the
serialized PK, so the delta — keyed on `(branch_id, relid, key)` — cannot hold
the transient duplicate PK that native tolerates by deferring the check to COMMIT
(an `INITIALLY IMMEDIATE` PK is checked at end of statement and stays supported).
Category 11 is refused because native enforces it immediately (23P01) but the
redirect's eager probe only rebinds plain-column UNIQUE indexes to a text check
and cannot model an arbitrary exclusion operator, so a violating write would land
silently in the delta and surface only at `apply_branch`.

The per-DML executor guard validates only the statement's DML **target**
relations (the `ModifyTable` result relations) and checks cheapest-first
(relkind, `relispartition`, user triggers, foreign keys, then no-PK). A
range-table entry that is merely read — the FROM/USING side of `INSERT ...
SELECT` / `UPDATE ... FROM` / `DELETE ... USING`, or a subquery read source — is
not a target and is served by the ordinary overlay path (BranchScan injects for
every read RTE, §2.5), so a managed read source sees this branch's writes; a
no-PK read source is skipped by BranchScan's own no-PK test and reads MAIN. At
the very top of the executor intercept `COPY FROM`, `MERGE` and data-modifying
CTEs raise 0A000; a managed write that reaches `standard_ExecutorRun` without the
redirect raises 55000 (write-through choke).

**DDL gate (A7, deny-list).** While a branch is active the utility hook rejects
user DDL that would mutate MAIN out of band with 0A000
(`feature_not_supported`): `ALTER TABLE`, `DROP` / `TRUNCATE` /
`RENAME`, `CREATE INDEX`, `REINDEX`, `CLUSTER`, `VACUUM`/`ANALYZE`, `CREATE
RULE`, `CREATE`/`ALTER POLICY`, `CREATE`/`ALTER TYPE`, `CREATE`/`ALTER
DOMAIN`, `CREATE`/`ALTER SEQUENCE`, `CREATE`/`ALTER STATISTICS`, `CREATE`/`ALTER
COLLATION`, `DROP SCHEMA`, `DROP OWNED` / `REASSIGN OWNED`, `ALTER ... SET
SCHEMA` and `ALTER ... OWNER`.
The gate is a **deny-list**: every non-matched statement is allowed, so any
statement that leaves a *new persistent MAIN object the branch model forbids*
must be listed explicitly — otherwise the object survives `discard_branch` and
the next `create_branch` aborts in its G01 scan (or the object silently drifts
MAIN). The materialising and object-creating statements therefore join the list:

- `CREATE TABLE AS` / `SELECT ... INTO` / `CREATE MATERIALIZED VIEW`
  (`T_CreateTableAsStmt`): the query runs against the branch overlay, so the new
  MAIN relation is populated with branch-private delta rows — a direct isolation
  leak that survives discard (and its matview then poisons the next G01 scan);
- `CREATE VIEW` (`T_ViewStmt`) and `CREATE FOREIGN TABLE`
  (`T_CreateForeignTableStmt`): leave a `relkind` `v` / `f` relation in MAIN
  that G01 category 7 rejects on the next `create_branch`;
- `CREATE TRIGGER` (`T_CreateTrigStmt`): G01 category 2 rejects user triggers,
  and a trigger installed on a managed table would not fire for the redirected
  branch writes anyway;
- `CREATE TYPE` in every form — composite (`T_CompositeTypeStmt`), enum
  (`T_CreateEnumStmt`), range (`T_CreateRangeStmt`) and shell / base
  (`T_DefineStmt` with `kind == OBJECT_TYPE`, the same node used by `CREATE
  OPERATOR` / `AGGREGATE` / `COLLATION`, hence the `kind` test), plus `ALTER
  TYPE ... ADD/RENAME VALUE` (`T_AlterEnumStmt`) and `DROP TYPE`
  (`T_DropStmt` / `OBJECT_TYPE`): a composite type is a `relkind` `c` `pg_class`
  entry that G01 category 7 rejects on the next `create_branch`; every other
  form leaves or mutates a persistent `pg_type` object that survives discard.
  (`ALTER TYPE ... ADD/DROP ATTRIBUTE` already routes through `T_AlterTableStmt`
  and `ALTER TYPE ... SET SCHEMA` through `T_AlterObjectSchemaStmt`, both
  already in the deny-list.);
- `CREATE SEQUENCE` (`T_CreateSeqStmt`) and `ALTER SEQUENCE`
  (`T_AlterSeqStmt`): leave / mutate a `relkind` `S` relation in MAIN whose
  global `nextval` state and options survive `discard_branch` (a `DROP
  SEQUENCE` is already intercepted as a MAIN-object drop, so the asymmetry was
  a gap);
- `CREATE DOMAIN` (`T_CreateDomainStmt`), `ALTER DOMAIN`
  (`T_AlterDomainStmt`) and `DROP DOMAIN` (`T_DropStmt` / `OBJECT_DOMAIN`): a
  domain is a persistent `pg_type` object of the same family as enum / range,
  so creating or mutating it drifts MAIN and survives `discard_branch`, and
  `DROP DOMAIN` would remove a MAIN type out from under an active branch (the
  `DROP` walk normalises the `TypeName` object that `DROP TYPE` / `DROP DOMAIN`
  carry, and both `OBJECT_TYPE` and `OBJECT_DOMAIN` are listed);
- `CREATE STATISTICS` (`T_CreateStatsStmt`), `ALTER STATISTICS`
  (`T_AlterStatsStmt`) and `DROP STATISTICS` (`T_DropStmt` /
  `OBJECT_STATISTIC_EXT`): an extended-statistics object is a persistent
  `pg_statistic_ext` catalog entry with no `pg_class` row — so G01 does not see
  it and only the deny-list protects it. `CREATE` leaves a new MAIN object that
  survives `discard_branch`, `ALTER` retunes a MAIN object in place, and `DROP`
  would remove a MAIN object out from under an active branch. (`ALTER
  STATISTICS ... RENAME` / `SET SCHEMA` route through the rename / schema
  nodes, both already in the deny-list.);
- `CREATE COLLATION` (`T_DefineStmt` with `kind == OBJECT_COLLATION`), `ALTER
  COLLATION ... REFRESH VERSION` (`T_AlterCollationStmt`) and `DROP COLLATION`
  (`T_DropStmt` / `OBJECT_COLLATION`): a collation is a persistent
  `pg_collation` object that a managed-table column can reference, and the
  column collation participates in the PK identity the branch stores (G01
  category 8 rejects a non-deterministic PK collation). `CREATE` leaves a new
  MAIN object that survives `discard_branch`; `ALTER ... REFRESH VERSION`
  retunes a MAIN object in place; and `DROP COLLATION ... CASCADE` is the worst
  of the three — measured live, it cascaded into a managed table and **dropped
  the PK column** out from under the running branch. (All three share
  `T_DefineStmt`'s non-`OBJECT_TYPE` kinds with `CREATE OPERATOR` / `AGGREGATE`
  / `TEXT SEARCH`, which are code objects the gate deliberately still allows —
  only the `OBJECT_COLLATION` kind is rejected. `ALTER COLLATION ... RENAME` /
  `OWNER` / `SET SCHEMA` route through the rename / owner / schema nodes, all
  already in the deny-list.);
- `DROP OWNED BY <role>` (`T_DropOwnedStmt`) and `REASSIGN OWNED BY <role> TO
  <role>` (`T_ReassignOwnedStmt`): unlike every other statement here these name
  a *role*, not an object, so their targets cannot be classified (there is no
  `RangeVar` to resolve and no schema to test); the gate therefore keeps them
  restricted for the whole time a branch is active. `DROP OWNED` drops every
  object owned by the role in the current database — measured live, it dropped a
  managed table out from under the running branch — and `REASSIGN OWNED`
  rewrites `pg_class.relowner` in place (the same MAIN catalog mutation that
  `ALTER ... OWNER TO` is already rejected for). Both survive `discard_branch`
  and both are exactly the schema/data drift the A7 gate exists to stop.
- `DROP SCHEMA <name> [CASCADE]` (`T_DropStmt` / `OBJECT_SCHEMA`): unlike the
  other `DROP` classes the target is a namespace, not a relation, so the
  `RangeVar` probe the other drops use resolves nothing and the class fell
  through to the deny-list's `default` (measured live: `DROP SCHEMA ... CASCADE`
  removed a managed table out from under the running branch). A schema name is
  therefore classified directly — an in-scope schema is rejected as a class, and
  an out-of-scope one (`pg_catalog`, the extension's own schema, …) is still let
  through by `ob_utility_targets_out_of_scope`. `CREATE SCHEMA` stays allowed:
  an empty new namespace drifts no managed table and pollutes nothing (an inline
  `CREATE SCHEMA ... <elements>` is rewritten by the parser into separate,
  individually gated statements).

Each is blocked only when its target is **in scope**; the session-private TEMP
variants (`CREATE TEMP TABLE AS`, `CREATE TEMP TABLE`, `CREATE TEMP SEQUENCE`,
…) stay allowed through `ob_utility_targets_out_of_scope` (§6.2 "Temp-table
whitelist").

**`CREATE TABLE` relaxation.** A plain, permanent-heap `CREATE TABLE`
(`relkind 'r'`, `relpersistence 'p'`, no special shape) is **allowed** inside an
active branch. Such a relation is not yet in the schema-epoch registry, and the
registry is populated incrementally — the branch records the new relation on
first touch — so it never drifts an already-registered managed table; it is then
written through the delta and merged on apply like any pre-existing table. This
lets a session do ordinary exploratory DDL (create a scratch table, fill it,
`apply_branch`) without leaving branch mode. What stays rejected is any
`CREATE TABLE` shape the branch model cannot manage, each caught **at
`CREATE TABLE` time** with a `§A7` 0A000 whose text names the offending clause
and is mapped onto the G01 category the next `create_branch` would also trip
(`ob_create_table_is_branch_manageable`):

- a **`FOREIGN KEY`** (column or table level) — G01 category 1. The derived
  `AlterTableStmt` `FkConstraint` subcommand is re-dispatched by
  `transformCreateStmt`, so without this check it would abort as a misleading
  "cannot ALTER TABLE";
- a **`GENERATED ALWAYS AS (...) STORED`** column — G01 category 6 (in the raw
  parse tree this is a column-level `CONSTR_GENERATED` node). The branch write
  path stores every column value and apply would re-insert the generated column
  directly, so the relation would break `apply_branch`;
- a **`serial` / `bigserial` / `smallserial`** column (also spelled
  `serial2` / `serial4` / `serial8`) or a **`GENERATED ... AS IDENTITY`** column
  (a column-level `CONSTR_IDENTITY` node) — such a column needs a `MAIN`
  sequence. `transformCreateStmt` only rewrites `serial` *after* this gate has
  run, emitting a derived `CreateSeqStmt` (+ `AlterSeqStmt`) subcommand; that
  sequence is a `MAIN` `relkind 'S'` object the branch model does not admit
  (exactly as an explicit `CREATE SEQUENCE` stays rejected), so without this
  check the statement would abort as a misleading "cannot CREATE SEQUENCE".
  The gate sees the pseudo-type name verbatim in `ColumnDef.typeName` (the same
  single-name test `transformColumnDefinition` uses), and `CONSTR_IDENTITY`
  verbatim in the column's constraint list;
- an **`EXCLUDE`** constraint — G01 category 11;
- a **`PRIMARY KEY ... DEFERRABLE INITIALLY DEFERRED`** — G01 category 10 (a
  table-level PK carries `initdeferred` directly; a column-level one arrives as
  *separate* `CONSTR_ATTR_DEFERRABLE` / `CONSTR_ATTR_DEFERRED` nodes that the
  check folds back onto the PK node without mutating the tree);
- a **`PRIMARY KEY`** column whose type is `citext` (or a domain/array over
  `citext`), or which carries a **non-deterministic collation** — G01
  categories 9 / 8 (the delta identity stores the PK as text, which cannot
  represent the coarser equality class);
- an **`UNLOGGED`** table — G01 category 5;
- a **`PARTITION BY`** / **`PARTITION OF`** table — G01 category 3 (and 4 for
  the child's `pg_inherits` link);
- an **`INHERITS`** table — G01 category 4.

A user-issued **`CREATE INDEX`** also stays rejected. Two *derived*
`transformCreateStmt` subcommands of an admitted `CREATE TABLE` are let
through, and nothing else:

- the **PK / UNIQUE `IndexStmt`** — it arrives as a `PROCESS_UTILITY_SUBCOMMAND`
  and belongs to the brand-new relation, so the gate admits `is_subcommand &&
  T_IndexStmt`;
- a **CHECK-only `AlterTableStmt`** — `CREATE TABLE ... (LIKE src [INCLUDING
  CONSTRAINTS | INCLUDING ALL])` copies each source CHECK constraint as an
  `AT_AddConstraint` / `CONSTR_CHECK` subcommand on the just-created relation.
  The parent `CreateStmt` was already vetted and the derived ALTER only targets
  that new relation, so it can never drift a pre-existing managed table; the
  gate admits it via `ob_derived_alter_is_check_only()` (every cmd must be an
  `AT_AddConstraint` over a `CONSTR_CHECK`). Without this the blanket
  `T_AlterTableStmt` rejection mis-rejected a perfectly manageable
  `CREATE TABLE (LIKE ...)` with a misleading "cannot ALTER TABLE". A LIKE that
  copies a **`GENERATED`** column instead arrives as an `AT_AddColumn`
  subcommand and stays rejected, and a real `ALTER TABLE` (a user statement,
  not a subcommand) is never admitted.

Non-`IndexStmt` / non-CHECK-only subcommands such as a `CREATE VIEW` nested in
`CREATE SCHEMA` are still checked. The whole check honours
`ob_utility_targets_out_of_scope` first, so a `CREATE TEMP TABLE` of any shape
keeps flowing through the TEMP whitelist.

A `DROP` of a **code object** must never reach that rel probe either. `DROP
CAST` / `DROP TRANSFORM` (`OBJECT_CAST` / `OBJECT_TRANSFORM`) pack their target
as a `List` of two `TypeName` nodes (CAST) or a `TypeName` plus a language
`String` (TRANSFORM) — not the name-list (`List` of `String`) the walk assumes.
Feeding that element to `makeRangeVarFromNameList()` read a `TypeName` through
`strVal()` and tripped its assertion; measured live, the backend **aborted**
(signal 6) on both. They are `pg_cast` / `pg_transform` code objects that never
name a managed relation, so both the probe and the gate classify them explicitly
out of the rel probe and let them fall through to the deny-list `default` —
allowed, like the rest of the code-object family (`DROP FUNCTION` / `OPERATOR` /
`CONVERSION`).

**Row-locking clause gate.** A `SELECT ... FOR UPDATE/SHARE` over a
branch-managed relation raises 0A000: the planner emits a `PlanRowMark`
(`LCS_FORUPDATE` / `LCS_FORSHARE` / `LCS_FORNOKEYUPDATE`) and the `LockRows` node
calls `heap_lock_tuple()` on the ctid of every returned row, but BranchScan emits
overlay rows through a virtual slot with no physical MAIN ctid (a pure-delta row
has no MAIN heap row at all), so that call trips `ItemPointerIsValid` and aborts
the backend. Refusing is also semantically right — branch writes land in the
delta, so a MAIN tuple lock is meaningless. The guard lives in
`ob_branchscan_begin`, inspects `EState.es_plannedstmt->rowMarks`, and fires only
for a real locking clause (`strength != LCS_NONE`); the `ROW_MARK_REFERENCE`
marks the planner adds for the read side of `UPDATE` / `DELETE` / `MERGE` carry
`LCS_NONE` and pass through, so in-branch DML keeps working.

**System-column gate.** Only `ctid` (a row's MAIN anchor) and `tableoid` are
meaningful on a branch scan slot; the other system columns (`xmin` / `xmax` /
`cmin` / `cmax`) describe a physical storage tuple no branch row owns, so reading
them is either a generic `tts_virtual_getsysattr` error (plain SELECT) or a
silent `0` off a heap-backed DML-target slot — the latter made `DELETE ... WHERE
xmin = 0` delete **every** row. `ob_branchscan_begin` therefore walks the scan's
targetlist and qual for a negative-attno `Var` of the scan relid (excluding
`ctid` / `tableoid`) and raises `0A000` at plan-unpack time.

**ACL double-defense.** Branch administration is privileged. The SQL layer
grants DML on `pg_branch` / `pg_branch_delta` only to
`overlay_branch_administrators` (delta revoked from PUBLIC — R22 business-data
no-leak); the C layer runs `ob_acl_check_lifecycle()` as the first line of every
SQL-callable wrapper, raising a uniform 42501 on denial. The `public.*` synonyms
are `SECURITY INVOKER` with a fixed `search_path` and are not the enforcement
point. Effective identities: superuser, or a member of the reserved NOLOGIN role
`overlay_branch_administrators`. CREATE/USE/APPLY/DISCARD all require it (the
branch catalogs they touch are DML-able only by it); exiting to Main is open to
everyone. `pg_branch.owner` is provenance metadata, not an authority grant.
apply/discard are idempotent, and a discarded row is kept as `state='discarded'`
for audit.

---

## 2. BranchScan implementation

Branch reads are served by a `CustomScan` (`overlay_branch_branchscan`) injected
through `set_rel_pathlist_hook`, so a plain `SELECT` transparently returns the
MAIN ⊕ Delta overlay; it shares one streaming iterator with the
`overlay_main_plus_delta` SRF.

### 2.1 Injection mechanism

The hook runs the previous hook first, then applies a **strict pre-check order** —
reordering it causes recursive re-entry or a wrong-branch read:

| Step | Check | Why here |
|------|-------|----------|
| B0 | schema skip (`pg_catalog` / `information_schema` / `pg_toast*` / `overlay_branch`) | cheapest; must precede `is_active()` |
| B1 | recursion guard (`ob_in_apply_operation` / `ob_in_write_redirect` / `ob_in_overlay_helper` / `ob_in_invalidation_check` / `ob_in_planner_hook`) | internal SPI must not be re-wrapped |
| R16 | `hasModifyingCTE` → ERROR 0A000 | reject before building a path |
| B2 | inject for every READ RTE: `CMD_SELECT`, the ACC-1 UPDATE/DELETE target, and the DML read sources; skip only the `INSERT` target (§2.5) | never wrap the insert target |
| — | `overlay_branch_is_active()` | **after B0/B1**: it runs SPI that re-enters this hook |

It then skips non-relation / non-`RELKIND_RELATION` / no-PK RTEs, builds a
`CustomPath` (relid in `custom_private`), `lappend`s it onto `rel->pathlist`
(bypassing `add_path` dominance) and prunes non-`CustomPath` entries to force
selection (guarded by a non-empty list, so a dummy-`Result` baserel keeps its
pathlist).

### 2.2 The 2-pass overlay algorithm and the streaming iterator

- **Pass 1**: walk MAIN row by row; serialize the PK, `bsearch` the sorted delta —
  no match emits the MAIN row, `op='D'` skips (tombstone), `op='I'`/`'U'` emits the
  delta override and marks the entry consumed.
- **Pass 2**: emit every delta `I`/`U` entry not consumed by Pass 1, only after
  Pass 1 is exhausted.

Latest-wins holds because the delta PK guarantees one row per key. Rows are
emitted on demand, so `LIMIT`/cursors stop early; order is "Pass 1 in MAIN order,
Pass 2 in delta append order". Cost O(M log M + N log M).

**Emitted slot system columns.** An overlay row is synthesised (a virtual tuple
on a plain SELECT, a heap tuple on a DML target) and so carries no storage
identity of its own. The scan sets `tts_tableOid` to the relation OID and
`tts_tid` to the row's MAIN anchor **after** the slot is stored (a virtual
`clear()` resets both): a MAIN-origin or merged row inherits its MAIN `ctid`,
while a pure-delta orphan keeps an invalid `ctid` so `WHERE ctid = ...` is a
safe no-op. Leaving them unset made a plain `tableoid` read `0` and a
`DELETE ... WHERE ctid IN (SELECT ctid FROM t)` match nothing; the other system
columns are gate-rejected (§1.8).

### 2.3 P0 PK-equality fast path (`WHERE pk = const`)

Two-layer O(1): L1 pushes `WHERE pkcol = <val>` into the MAIN baseline read (PK
uniqueness bounds it to ≤1 row, keeping the index scan); L2 uses an O(1) exact
delta lookup instead of the O(M) full load. The predicate is decompiled over the
whole `OpExpr(Var(pk), Const)` so the `Const`'s type drives its literal; any
ERROR / NULL / oversize deparse disables the fast path. The literal is serialized
through the same canonical identity text the write path stores (§1.5), so a
differently-spelled but `=`-equal key (e.g. `1.00` vs `1.0`, or the same instant
under two `TimeZone`s) still finds the delta row. L1 only filters — `scan.plan.qual` re-checks every row, so a
mis-pushed predicate can pull extra MAIN rows but never a wrong result.

### 2.4 Predicate pushdown for `IN` / range / `OR`

L1 widens from `pk = const` to any btree comparison built solely from the PK
column: `OpExpr` with the PK `Var` and a `Const` (`eq/lt/le/gt/ge`),
`ScalarArrayOpExpr` with `useOr` and all-`Const` elements (`IN` / `= ANY`), and
`BoolExpr(AND/OR)` with recursively pushable args. All matching clauses are
AND-joined and deparsed into one `pk_where_sql` fragment for the MAIN read.
Strategy — **L1 relaxed, L2 degraded**: L1 accepts the whole text; L2 stays O(1)
only for a single point equality, otherwise falling back to the full-list delta
path. Clauses with an outer `Var` / `PARAM_EXEC` are removed before deparse and
re-filtered by `scan.plan.qual`. Correctness rests on `scan.plan.qual` always
re-checking and on the Pass 2 orphan rule restoring rows moved into range by a
branch UPDATE.

**Volatile clauses are never pushed down — nor used to pre-filter.** A
`contain_volatile_functions()` guard keeps a volatile clause out of both the
hidden SPI MAIN query and the Pass-1 MAIN prefilter. Either site would evaluate
the clause twice — once there and again by the row-by-row `scan.plan.qual` (the
post-merge `ExecQual` for the prefilter) — so the two evaluations can disagree
(silently dropping MAIN rows) and a side effect (`nextval()`, …) fires twice.
Stable/immutable clauses are safe: same statement, same snapshot, same value. The
prefilter exists only on the full-table path (`has_pk_pred == false`); a PK
clause takes the P0 point-row fast path (§2.3). The two volatile paths
(PK-clause pushdown vs full-table prefilter) are pinned by PD.6 and PD.7 in
`test/regress/sql/overlay_branch_pushdown.sql`.

### 2.5 DML-target BranchScan (ACC-1) and read sources

The hook injects for `CMD_SELECT` and for every RTE of a DML that is **read**.
The UPDATE/DELETE DML *target* baserel (`root->parse->resultRelation`) is
injected too and flagged in `custom_private`: without it the subplan scans MAIN
rather than the overlay, so consecutive in-branch writes break (`SET v =
v||'+1'` then `SET v = v||'+2'` lands on the MAIN value). It makes `ctid`
reachable so WR can anchor `old_version`; the emitted slot is a real heap tuple
allocated in `es_query_cxt` (**not** the scan context, which is deleted before
`ExecResetTupleTable`). WR's pre-image becomes "MAIN row for anchoring, overlay
row for values".

A DML-target scan must also let WR act on a **pure-delta** target row (a row the
branch itself inserted, existing only in the delta with no MAIN ctid): the scan
records the delta key of each Pass 2 orphan it emits and stamps the row with a
synthetic ctid (`OB_SYNTH_CTID_BLOCK` + a 1-based key index), which
`overlay_dml_target_pure_delta_key()` resolves back so WR processes the row
inline (§1.6). The synthetic block sits above any real heap block, and a plain
SELECT never stamps it.

Every other RTE of a DML is a read source — the FROM/USING side of
`UPDATE ... FROM` / `DELETE ... USING` and the source of `INSERT ... SELECT` —
and is injected the same way, so it sees this branch's writes like a standalone
`SELECT`. The one RTE deliberately **not** wrapped is the `INSERT` target: it is
not read (its conflict detection runs through WR's own SPI probe). A no-PK read
source is skipped by the injection's own no-PK test (§1.8) and reads MAIN.

### 2.6 Executor unpacking protocol

`custom_private` is a fixed 8-element list (relid placeholder, PK flag +
predicate, PK key, general-WHERE flag + predicate, the plan-time branch id, the
DML-target flag), unpacked with a safe per-element fallback. The **branch-id
stamp** is the plan-cache fallback assertion: a mismatch against the branch bound
to the statement raises ERROR 0A000 (PostgreSQL forbids replanning inside
`ExecutorStart`), turning a silent wrong-branch read into a loud error.

### 2.7 ReScan semantics

ReScan discards the iterator and reopens from scratch (re-reading the delta and
restarting the MAIN scan); the path omits mark/restore support, so the planner
inserts a `Materialize` when needed. ReScan is what makes nested-loop joins and
correlated subplans correct.

### 2.8 MemoryContext lifetime hard constraint

A one-shot SPI helper's `SPI_connect()` re-hangs `CurrentMemoryContext` on the
short-lived SPI context, and `SPI_finish()` deletes it. Any value that must
outlive `SPI_finish()` (delta key, `old_version`, `tuple_data` and every string
crossing the boundary) must be copied into `TopMemoryContext` **before** the
finish; error-path message copies instead go to the caller's context (the error
path never returns, so a `TopMemoryContext` copy would leak on every failure).
The iterator's per-row slot and its copies live in a child context reset on every
`next()`, otherwise memory grows linearly with the scan (§5.2, MF-1).

**`PG_TRY`/`PG_CATCH` locals must be `volatile`.** A local written inside a
`PG_TRY` block and read inside its `PG_CATCH` is *indeterminate* after the
`longjmp` (C99 7.13.2.1) unless `volatile`; the catch can then read the
initializer and skip a cleanup (`SPI_finish()`, `PopActiveSnapshot()`) it must
run. Every such flag — `overlay_delta_count()`'s `did_connect`,
`ob_delta_size_warn_check()`'s `snap_pushed`, the PK point-lookup block's
`pushed_snap_`/`pop_done_`, `ob_check_publication()`'s `spi_connected` — is
`volatile`; the missed cleanup otherwise surfaces as a `transaction left
non-empty SPI stack` / `still active` WARNING at COMMIT.
`overlay_branch._debug_delta_count_error` (bool, `PGC_SUSET`, default off) makes
the internal delta-count statement raise right after `SPI_connect()`, driving
this path in `test/regress/sql/overlay_branch_deltastats.sql` (Section F).

---

## 3. Concurrency control

### 3.1 The four-layer concurrency defense tower

```
Layer 4  semantic correctness     SNAPSHOT mode MAIN freeze / LIVE mode delta visible
Layer 3  write-path protection    delta write takes the branch ShareLock first; then
                                  state in {applying, applied, discarded} rejects it
Layer 2  xact-level exclusion     branch advisory lock: writers ShareLock, apply/discard
                                  non-blocking ExclusiveLock
Layer 1  invalidation awareness   NOTIFY + threshold SPI fallback recheck
```

Correctness does not hinge on any single layer. Layer 1's NOTIFY is an
optimization. The cross-session freeze of `applying` hinges on Layer 2 (the
writer's `ShareLock`), because Layer 3's state check alone is MVCC-blind to the
apply transaction's **uncommitted** `applying` version (§3.4).

**Isolation-level requirement.** The freeze rests on an advisory lock plus a
*fresh* state re-read after any lock wait. Neither mechanism can see past a
transaction-snapshot snapshot, so the feature requires **READ COMMITTED**. Under
`REPEATABLE READ` / `SERIALIZABLE` (`IsolationUsesXactSnapshot()`) every read is
served from the fixed transaction snapshot, a concurrent apply/discard commit
stays invisible, and a late delta write could slip past the freeze to append an
orphan row. `use_branch` and the delta-write path therefore reject those
isolation levels with `0A000` rather than corrupt silently (§3.3, §3.4).

### 3.2 Layer 1 - cross-session state invalidation

**Broadcast.** Publishers send `<bid>:<new_state>` on the notification channel
unconditionally at the apply tail, after discard, and at the CAS win (a guard
that skips a broadcast is forbidden). Backends do not `LISTEN`; every throttled
invalidation call drains the sinval bus, which also carries async-notify
delivery.

**Throttle — three-source OR.** The heavy SPI recheck fires when a call counter
crosses `overlay_branch.invalidation_check_threshold` (default 32), a wall clock
(`overlay_branch.invalidation_check_interval_ms`, default 100 ms) elapses, or on
the first call; the sinval drain runs every call but is not a trigger.

**Kickout — DQL vs DML.** When `state != active`, the idempotent cleanup runs
first (unregister snapshot, clear ctx, reset GUC), then DQL emits a NOTICE and
returns false (statement completes against MAIN), while DML raises ERROR 55000
and aborts so all delta writes roll back.

**Observer suppression.** Destructive side effects run only for the two opted-in
call sites (the write-redirect `ExecutorRun` entry and
`force_invalidation_check()`); every other caller returns a boolean without
changing state. The opt-in may be set only for DML command types and
non-catalog-only statements — pure SELECT, `DECLARE CURSOR` and utility
statements stay observer-only, else a kickout could let the next DML write MAIN
silently.

**Transaction-end GUC restore (LAYER-1b).** The `overlay_branch.current` assign
hook re-enters or leaves a branch as a *side effect*, so it must stay safe on
every path PostgreSQL calls it. `AtEOXact_GUC()` / `AtEOSubXact_GUC()` replay a
transaction's GUC changes on COMMIT **and on ABORT** (`ROLLBACK`, `ROLLBACK TO
SAVEPOINT`, a PL/pgSQL `EXCEPTION` block); on the abort path
`AbortTransaction()` / `AbortSubTransaction()` have already set the state to
`TRANS_ABORT`, so `IsTransactionState()` is **false**. Any SPI / relation access
there (the mode-preserve lookup, `use_internal()`) reaches
`RelationIdGetRelation()`, whose `Assert(IsTransactionState())` fires and
`SIGABRT`s the backend. A `!IsTransactionState()` guard therefore short-circuits
the hook before any SPI: if the context already names `newval`, do nothing;
otherwise it points at a branch entered inside the aborted (sub)transaction and
the hook drops to the safe no-branch state with a WARNING (the GUC value was
already restored by PostgreSQL and cannot be undone from an assign hook, so
re-entering the old branch is deliberately not attempted — invariant 4).

**Abort-restore guard (LAYER-1).** An `EXCEPTION` block or (sub)transaction
abort replays GUC changes with the context possibly already inactive (a kickout
ran `exit_cleanup`). Re-entering would run SPI inside an abort unwind, so the
guard returns early — but **only when there is no live transaction**
(`!IsTransactionState()`). A plain user `SET overlay_branch.current = '<branch>'`
also runs with an inactive context (e.g. right after `use_branch(NULL)`) yet with
a live transaction; that is not a restore and must enter the branch. Gating on
`!IsTransactionState()` keeps the abort path SPI-free while letting the user SET
through.

**`current_branch()` reflects the context, not the GUC.** The SQL function
returns the branch the writer is actually on — `overlay_branch_get_current_name()`
over the live `BranchContext` — never the raw `overlay_branch.current` string. The
two diverge on the ROLLBACK corner case above: the GUC is restored to the
pre-transaction name while the context has been dropped to no-branch, and
reporting the GUC would claim a branch the session is not writing to (§6.2).

### 3.3 Layer 2 - branch-level advisory lock

The advisory key is a magic high-16-bit namespace OR'd with the low 32-bit
`branch_id`, mapped onto PG's `pg_advisory_xact_lock(int8)` locktag. Two lock
modes are used on the *same* key, both transaction-scoped (auto-released on
COMMIT / ABORT):

- **`ShareLock` — delta writers.** `overlay_delta_insert` takes it **blocking**
  at the top of every delta write and holds it for the rest of the transaction.
  Re-acquiring it in the same xact is a no-op, so a bulk write pays one acquire.
  The state re-read that follows (§3.4) runs only on a *newly* acquired lock:
  `LOCKACQUIRE_OK` (first Share this xact) and `LOCKACQUIRE_NOT_AVAIL` (blocked
  behind an in-flight apply/discard) both re-read; `LOCKACQUIRE_ALREADY_HELD` is
  skipped, because the held lock pins the state until the transaction ends.
- **`ExclusiveLock` — the apply/discard CAS winner**, taken **non-blocking**
  (`dontWait`). A failed acquire raises ERROR 55000 immediately, before the CAS.

| | writer Share | apply X (dontWait) | discard X (dontWait) |
|---|---|---|---|
| writer Share | compatible | conflict | conflict |
| apply X | conflict | conflict | conflict |
| discard X | conflict | conflict | conflict |

`use_branch` takes **no** advisory lock (it only reads state). apply/discard
resolve the bid, then acquire the lock before the state check and before the
first user-table `RowExclusiveLock` or catalog UPDATE. Strict order: advisory →
user-table `RowExclusiveLock` (inside the 3-pass) → catalog locks. The §A7
schema-drift check/populate also runs **after** the acquire in `apply_branch`
(it can INSERT registry rows, so doing it first would let a concurrent delta
writer stall apply instead of the dontWait fast fail; `discard_branch` only
*touches* the registry after the acquire too). `use_branch` is lock-free by
design, so its populate is idempotent instead (`ON CONFLICT ... DO NOTHING`,
§1.4).

**Isolation requirement.** `use_branch` and every delta write reject
`IsolationUsesXactSnapshot()` (REPEATABLE READ / SERIALIZABLE) with `0A000`: the
lock-then-re-read freeze is meaningless when reads cannot advance past the
transaction snapshot (§3.1). Leaving branch mode (`use_branch(NULL)`) stays
allowed — it only cleans up session state.

**Why `dontWait` (and no upgrade edge).** Making apply/discard block on
`ExclusiveLock` would reintroduce the historical 40P01: a session that wrote
delta (holding `ShareLock`) and then applies/discards the *same* branch requests
a `ShareLock → ExclusiveLock` upgrade, PostgreSQL's classic unbreakable upgrade,
and two such sessions deadlock. With a non-blocking acquire the wait-for graph
has a single direction — **only writers wait (behind an in-flight apply/discard);
apply and discard never wait** — so it cannot cycle. The trade-off: apply/discard
fail fast with ERROR 55000 when a writer (or another apply/discard) holds the
lock, and the user retries once that transaction ends.

### 3.4 Layer 3 - `applying` transient state + delta-write guard

| # | Transition | Legal |
|---|---|---|
| T1 | `active` → `applying` (apply CAS UPDATE) | the only legal way in |
| T2 | `applying` → `applied` (apply success) | yes |
| T3 | `applying` → `active` (xact ABORT) | yes |
| T4 | `active` → `discarded` (discard UPDATE) | yes |
| T5 | `applying` → `discarded` | forbidden |
| T6 | `applied`/`discarded` → any | forbidden (terminal) |

**Atomic CAS.** Apply step 1.5 is a single `UPDATE ... SET state='applying' WHERE
branch_id=$1 AND state='active'`; row count 1 proceeds, row count 0 raises ERROR
55000. A conditional UPDATE (rather than SELECT-then-UPDATE) means two concurrent
applies cannot both observe `active`; the final UPDATE predicate is
`state='applying'`.

**Rollback auto-restore.** No code writes `state='active'` manually: the
`applying` UPDATE is a heap version stamped with the current `xmin`, so any ABORT
makes readers see the pre-UPDATE tuple (`active`). A catch-block restore would
fight MVCC and could wipe a genuine terminal state.

**delta-insert barrier (lock + state).** At the top of `overlay_delta_insert`,
before any SPI, the writer (1) takes the blocking xact-scoped `ShareLock` (§3.3)
and (2) runs a state SELECT that rejects `state != 'active'` with ERROR 55000.
Every delta write funnels through this one function.

The state SELECT **must not** run on the statement's active snapshot. A long
statement (e.g. `INSERT ... SELECT pg_sleep(...)`) can take its snapshot before a
concurrent apply commits and reach the delta write afterwards, when its statement
snapshot still reads the pre-apply `active` while the branch is already terminal
— appending an orphan delta row. The check reads a **fresh** snapshot
(`read_only = false` → `GetTransactionSnapshot()`, recomputed per call under READ
COMMITTED). It is skipped on the `LOCKACQUIRE_ALREADY_HELD` fast path (§3.3): a
Share taken earlier in the transaction already verified `active` and pins the
state to the transaction end.

The lock is what actually freezes `applying` **across sessions**. `applying`
exists only as the apply transaction's **uncommitted** heap version, invisible to
every other session's MVCC snapshot — a plain state SELECT cannot see it, so
`state='applying'` alone is *not* a cross-session signal. An advisory lock,
being transaction-scoped rather than MVCC-scoped, is. A writer arriving mid-apply
blocks on the apply's `ExclusiveLock`, resumes after it ends, then reads the
committed `applied` and is rejected; a writer that got there first makes the
apply fail fast (its `dontWait` `ExclusiveLock` is refused). Either way, no delta
row is written while an apply is in progress and no in-flight delta is merged.

### 3.5 Layer 4 - SNAPSHOT vs LIVE mode

In SNAPSHOT mode MAIN reads are frozen at entry while the delta stays latest. A
global hash table keyed by `branch_id` owns the unique frozen capture; the branch
context holds only a reference pin (first capture copies the snapshot into
`TopMemoryContext` and pins it, re-entry reuses the same pointer, local exit
unpins, terminal cleanup frees). The pseudo-registration count keeps the pinned
snapshot from being freed underneath the branch. Snapshot allocation:

| Phase | Snapshot |
|---|---|
| Pass 1 MAIN read | the frozen `branch_main_snapshot` (live: active snapshot) |
| Pass 2 delta read | latest |
| WR `old_version` ctid lookup | latest (must be the physically current tuple) |
| planner hook | none (no heap read) |

Push/pop are balanced on TRY and CATCH paths (an imbalance would drift the
active-snapshot stack and PANIC). Snapshot mode freezes new MAIN writes but never
the delta (delta reads use the latest snapshot).
`overlay_branch.snapshot_max_hold_minutes` (default 10 min) forcibly exits branch
mode on timeout.

The forced exit is a *local* kickout (no SPI round-trip), so its diagnostic names
the TTL reason (hint `snapshot_max_hold_minutes (R19 TTL)`) rather than the
generic "invalidated by another session" text, and clears the guard flag before
the `ereport`. The TTL is a **local, self-incurred** reason, so it is the one
kickout that does **not** require the DML opt-in (`ob_throttled_allow_kickout`,
§3.8 item 5): a read-only session whose snapshot has expired reverts to MAIN on
its next scan/rescan (`overlay_branch_is_active()`), not only on its next write.
The DML opt-in still gates every *cross-session* observer suppression, so the
rule "never widen the throttle kickout opt-in beyond DML CmdTypes" holds. (Under
the planner hook the kickout is deferred to the executor phase by the
`ob_in_planner_hook` suppression gate.) The kickout unpins the frozen snapshot,
which — through §3.9 — releases the session's horizon pin.
`snapshot_max_hold_minutes` is `PGC_POSTMASTER` with a one-minute
floor, so `overlay_branch._debug_snapshot_ttl_seconds` (`int`, `PGC_SUSET`,
default -1, seconds) overrides the cap at second granularity to make the kickout
reachable in a regression test (-1 honours the production cap). Both are
exercised by `test/regress/sql/overlay_branch_rentry.sql`.

### 3.6 FR6 BranchScan ReScan freshness

The older path reused the result set materialized at Begin, so a delta committed
by another session (or by a `WITH HOLD` cursor across transactions) stayed
invisible. ReScan now runs the throttled invalidation check, closes the iterator,
resets the scan context, and the next `ExecCustomScan` lazily reopens, rerunning
Pass 1 + Pass 2. Planner-decided static fields are preserved; generic PlanState
fields are left to the upper `nodeCustom.c` `ExecReScan`. An EXPLAIN-without-
ANALYZE ReScan is a no-op; a `WITH HOLD` re-open sees newly committed delta rows;
reverse `SCROLL CURSOR` movement is borne by the upper-layer tuplestore spool. A
fresh ReScan costs O(|MAIN| + |DELTA|).

### 3.7 Apply/discard idempotency and the D→U→I replay

The apply/discard `ExclusiveLock` acquire is non-blocking (§3.3): a concurrent
apply/discard, or an apply while a delta writer is in flight, fails fast with
ERROR 55000. Once the lock is held, the step 1.5 CAS row count is the inner
winner gate; a second apply (or discarding an applied/discarded branch)
also errors immediately. The delta is replayed as **D → U → I** (delete
conflicting keys first, then update, then insert) to avoid unique-constraint
conflicts on insert; conflict detection uses the `ctid:xmin` token re-fetched
`FOR UPDATE` plus the HOT base-image check. A branch-local (`old_version IS
NULL`) UPDATE whose MAIN row never existed is replayed as an INSERT in the
MAIN-miss branch instead of a false conflict. On success apply moves
`applying → applied` and deletes the bid's delta; discard moves `active →
discarded` and bulk-deletes it; both broadcast the new state and drop the
snapshot cache entry. A mid-way failure ABORTs back to `applying → active` with
the delta untouched, so the user can retry.

### 3.8 Mandatory engineering conventions

1. Planner pre-check order fixed `B0 → B1 → R16 → B2 → is_active` (§2.1).
2. Depth-1 recursion guard as the first line of the throttled check.
3. Write-redirect dual DML pre-guard: compute the command split and skip
   catalog-only DML before calling the throttled check.
4. Utility whitelist (SET/SHOW, LISTEN/NOTIFY, transaction/discard statements,
   locks, prepared-statement commands, publication/subscription, ...) skips
   `is_active()`; only user DDL runs the guard.
5. Opt-in destructive side effects, saved/restored around the two write/force
   entries; observers never mutate state.
6. SPI probe pattern: a nested `SPI_connect()` uses a "did-connect" flag and only
   finishes when it connected (finishing unconditionally double-frees).
7. GUC check/assign split: the check hook is side-effect-free read-only
   validation; the assign hook acts and never raises ERROR.
8. Single idempotent cleanup path; recursion guards balanced under `PG_TRY`/
   `PG_FINALLY`; C90 top-declaration is a hard build requirement. The nine
   bypass-stack flags (`ob_in_*` / the opt-in bools) are saved and restored as a
   block on the same subxact save/restore as the executor-context stack, so an
   error that longjmps past a matching `overlay_*_exit()` cannot leave a flag
   stuck true for the rest of the session (a stuck flag silently disables the
   overlay and reads fall back to MAIN). Two guard-adjacent changes are
   **defensive and carry no dedicated regression test**: the planner-hook
   `PG_TRY`/`PG_FINALLY` wrap and the `SPI_connect`-failure error-prefix
   correction (neither trigger is reachable from SQL).
9. Two-step plan-cache invalidation on branch switch —
   `CacheInvalidateRelcacheAll()` **then** `CommandEndInvalidationMessages()`.

**API compatibility.** `use_branch` ships the original one-argument form (still
resolves for a legacy `unknown` literal) and the extended
`use_branch(branch_name name, mode text)`;
`mode` ∈ `{'live', 'snapshot'}` (the two-argument form has no SQL `DEFAULT`, so
the one-argument call resolves uniquely), and a `NULL`/empty branch name exits
branch mode.

### 3.9 SNAPSHOT horizon pinning (replication-slot backed)

A frozen snapshot reads MAIN through its captured `xmin`. For the frozen view to
stay correct the cluster MVCC horizon (`OldestXmin` = `data_oldest_nonremovable`
from `ComputeXidHorizons`) must not advance past that `xmin`; otherwise a
concurrent `VACUUM` reclaims the very row versions the view must still see —
and, worse, marks the page `PD_ALL_VISIBLE`, so the heap scan's all-visible
shortcut (`PageIsAllVisible(page) && !snapshot->takenDuringRecovery`) skips the
`xmin` visibility check and returns the **new** MAIN tuple. A locally held
`Snapshot` cannot prevent this: its pseudo-registration never enters
`RegisteredSnapshots`, so `MyProc->xmin` — the only per-backend value
`ComputeXidHorizons` aggregates — is cleared at every transaction end and is
ignored while the session is idle. The only extension-reachable cluster-wide
lever is the **replication-slot xmin**: `ReplicationSlotsComputeRequiredXmin()`
aggregates each in-use slot's `effective_xmin` into
`procArray->replication_slot_xmin`, which `ComputeXidHorizons` folds into the
horizon (`TransactionIdOlder`).

Design:

- **Slot.** One physical replication slot per backend, named `ob_snap_<pid>`,
  `RS_PERSISTENT`, created/updated by `src/snapshot_pin.c`. Physical
  (`db_specific=false`) slots are never horizon-invalidated (`slot.c`:
  `RS_INVAL_HORIZON` skips non-logical slots) and need no WAL reservation
  (`restart_lsn` stays invalid, so `max_slot_wal_keep_size` cannot invalidate
  them). Persistent — not temporary — is required because a top-level `ERROR`
  runs `ReplicationSlotRelease()` + a temporary-only `ReplicationSlotCleanup()`;
  a *released persistent* slot keeps its `effective_xmin`
  (`ReplicationSlotRelease` clears it only when `data.xmin` is invalid), so the
  pin survives ordinary errors.
- **Pin value.** `effective_xmin = data.xmin` = the minimum `xmin` across the
  session's snapshot-cache entries whose `refcnt > 0` (i.e. actively in branch
  mode). It is written while the slot is acquired and then released;
  `ReplicationSlotsComputeRequiredXmin(false)` republishes the horizon. Tying the
  pin to `refcnt` (not to cache-entry lifetime) means an exited/idle session
  releases it, so the horizon is held only while a snapshot is actively read.
- **Failure mode.** `CheckSlotRequirements()` needs `max_replication_slots > 0`
  and `wal_level >= replica`. If the slot cannot be created the session degrades
  to best-effort (unpinned) reads with a one-shot WARNING — `use_branch` never
  errors because of pinning.
- **Release.** Dropped when the pin set empties (local exit / TTL kickout /
  apply / discard) and unconditionally by a `before_shmem_exit` callback, so a
  cleanly-exiting backend leaves no slot. A crashed backend can strand an
  `ob_snap_<pid>` slot past restart; the next snapshot-mode entry reaps any
  `ob_snap_*` slot whose encoded pid is not a live backend, and a same-pid
  leftover is dropped and recreated. (PID reuse is the only residual orphan case.)
- **GUC.** `overlay_branch.snapshot_horizon_pin` (`bool`, default `on`,
  `PGC_SUSET`) disables the mechanism, restoring the unpinned best-effort
  behaviour (and the §1.2 caveat) for deployments that cannot afford a slot.
- **Cost.** While pinned, `VACUUM` cannot advance `OldestXmin` past the frozen
  `xmin`, so dead tuples on **every** table accumulate cluster-wide — the price of
  a session-level MVCC freeze, bounded by the TTL (§3.5).

---

## 4. Keyless ctid identity (experimental)

Implemented in the identity helpers (delta store), the read path (BranchScan),
the write path (write-redirect) and apply positioning (lifecycle); regression
`test/regress/sql/overlay_branch_keyless.sql`.

### 4.1 Goals & non-goals

Goal: allow a branch on a **no-PK table** behind a GUC, switching row identity to
a physical anchor (`ctid` + `xmin`) — the hard PK prerequisite is a heavy
out-of-the-box blocker. Non-goals: PK tables are **byte-for-byte unchanged** (PK
always wins), no ambition to match the PK path's robustness (ctid identity is
fragile under concurrent MAIN writes, §4.5), and **off by default**.

### 4.2 GUC semantics

`overlay_branch.keyless_tables`: `bool`, default `false`, `PGC_SUSET`.

| GUC | Table | Behavior |
|---|---|---|
| `off` | Has PK / No PK | status quo: PK path / no-PK guard raises 0A000 |
| `on` | Has PK | PK path (unchanged) |
| `on` | No PK | one-line WARNING, then ctid path |

The WARNING fires **once per `(session, relid)`** on first branch entry
(write-redirect or first scan after `use_branch`), never in the planner hook:
identity is the physical `(ctid, xmin)`, concurrent UPDATE/DELETE may move a
row's ctid and cause a silent delta miss (caught at apply time), and a PRIMARY
KEY is recommended.

### 4.3 Anchor identity encoding

`pg_branch_delta.key` is unchanged; the tag prefix never collides with a PK key
(a JSON array starting with `[`):

| Row origin | key encoding | Notes |
|---|---|---|
| Present in MAIN (anchored) | `A:<blk>:<off>` | from the slot's `ctid` |
| Not in MAIN (synthetic INSERT) | `S:<seq>` | monotonic per `(branch_id, relid)`; `seq = 1 + max(durable MAX(S: seq), per-backend high-water)` |

`old_version` stays a `blk:off-x<xmin>` token.

### 4.4 Write / read / apply path mapping

**Write** uses one unified identity serializer: PK relation → PK serialization
(status quo); non-PK INSERT with no MAIN origin → `S:<nextseq>`; otherwise
`A:<ctid>`. The `S:` allocator cannot rely on a durable `MAX()` probe alone: the
command counter does not advance between rows of one command, so earlier
same-command rows are invisible, every row would mint the same key, and the
delta PK `(branch_id, relid, key)` would keep only the last (silent row loss).
It therefore keeps a per-backend high-water mark per `(branch_id, relid)` and
takes `1 + max(durable MAX, high-water)`; the mark advances only within a
command, so a rollback leaves a gap at most, never a duplicate. **Read** keeps
its 2-pass structure; only identity extraction/comparison change — Pass 1 uses
the MAIN slot's ctid as `A:<blk>:<off>` with an empty typed key (comparator
falls back to `strcmp`), Pass 2 appends leftover `op='I'` plus unanchored `A:*`
orphans; the planner hook injects only under the GUC and **skips** the P0 PK
fast path. Pure-delta identity must reuse the original `key` carried with each
delta row (a rebuilt keyless slot has no usable ctid), else repeated UPSERTs
mint new keys and duplicate on read. **Apply** rebuilds the WHERE from the key:
`A:` → `ctid = '(<blk>,<off>)'::tid`; `S:` → no positioning (pure INSERT); PK
JSON → status quo; conflict validation reuses the ctid/xmin/`_base` chain,
decoupled from the PK; the set-based replay joins keyless deltas on that ctid
anchor.

### 4.5 Anchor-invalidation triggers

An anchor is valid iff its ctid still points to the same physical version of the
same logical row; other sessions can break it:

| Trigger | Read side | apply side |
|---|---|---|
| Concurrent UPDATE of an anchored row | version chain followed → delta **re-anchored** to the current version | no visible row → 0A000 |
| Concurrent DELETE | delta unmatched → **silent drop** | no visible row → 0A000 |
| ctid reuse (new INSERT after VACUUM takes the slot) | ctid match hits the new row; the `xmin` check deems it stale → dropped (**no misread**) | `old_version` `xmin` mismatch → 0A000 |
| Whole-table rewrite (`VACUUM FULL`/`CLUSTER`/`REINDEX`/`TRUNCATE` refill) | all anchors mismatch → **silent drop** | 0A000 row by row |

The read side's `xmin` check: after a ctid equality match, Pass 1 compares the
`-x<xmin>` suffix of `old_version` against the MAIN tuple's raw `xmin`; on
mismatch the row falls into the Pass 2 orphan rule (unmatched `A:*` orphans are
not revived), so ctid reuse degrades to a silent drop rather than a misread.

**Version-chain resolution (read side).** When a concurrent UPDATE moves an
anchored row, at scan setup the reader follows each keyless `A:` anchor along the
`t_ctid` chain with `heap_get_latest_tid` (under the scan snapshot) and
re-registers the delta under the current ctid so Pass 1 still matches it. It is
guarded (the line pointer must still hold the same logical version — its raw
`xmin` equals the `old_version` suffix, so a recycled pointer is never
re-anchored) and read-only (the persisted key is untouched, so apply still
reports the moved row as 0A000). `DELETE`d rows and whole-table rewrites have no
`t_ctid` successor and keep the silent-drop behavior.

Rewrite-type DDL is blocked while a branch is active, but during the inactive
window (after exit, before apply) it cannot be, so the apply-side `old_version`
is the only fallback (0A000).

Plain VACUUM / autovacuum does not itself invalidate anchors (it only reclaims
dead line pointers, enabling later ctid reuse); the root cause is concurrent DML
by other sessions. Levers by cost-effectiveness: add a PRIMARY KEY (eliminates
it); shorten the branch lifetime (linear window reduction); serialize writers
while active (removes the root cause); disable autovacuum on the table (cuts only
the ctid-reuse path, **does not** help silent delta loss). There is no general
"turn off autovacuum to protect anchors" solution.

### 4.6 Persistence & retention

An anchor survives the branch lifetime only if the old version stays resolvable
along the version chain and the old tuple is not reclaimed (global `OldestXmin`
pinned).

- **Approach A — best-effort, no retention (implemented).** Accept the §4.5
  fragility; a broken anchor is reported at apply time as 0A000 while the read
  side may silently drop the delta. Lifetimes are short, blast radius is
  `lifetime × table write rate`, and there is no cluster-level side effect.
- **Approach B — persistent replication slot (not used for keyless anchors).** A
  slot holding the branch-creation horizon would pin old tuples into `OldestXmin`
  at the cost of cluster-wide VACUUM suppression (bloat) and HOT invalidation.
  This is **deliberately not wired to keyless anchors** — no keyless switch, no
  keyless code path (`overlay_branch.keyless_tables` does not affect retention).
  The same primitive *is* used, under an independent GUC with a max-hold TTL
  auto-release (`overlay_branch.snapshot_horizon_pin` +
  `snapshot_max_hold_minutes`), for **snapshot-mode horizon pinning only** — see
  §3.9.

### 4.7 Scope

**Implemented:** SELECT / INSERT / UPDATE / DELETE on no-PK tables (best-effort
Approach A); the identity serializer, the read-side anchor `xmin` check and
version-chain resolution, apply positioning and conflict validation, the
per-`(session, relid)` WARNING, and `INSERT ... ON CONFLICT` (see below).

**Keyless UPSERT.** A no-PK table arbitrates on the UNIQUE constraint the
statement names, not on the ctid identity that keys the delta; the redirect
reuses the PK path's two-phase detector with probes rebound to the arbiter
columns, so downstream promotion and apply behaviour is unchanged:

- the arbiter must resolve to exactly one UNIQUE index (multi-column allowed);
  several candidates or an expression index keep the 0A000 guard;
- phase one matches a delta row whose stored image carries the proposed arbiter
  values, restricted to live I/U states (a tombstone stores no image, so it is
  never matched here);
- phase two matches a MAIN row carrying the same arbiter values;
- a NULL arbiter follows the index's null handling: NULLS DISTINCT (default)
  matches nothing → plain INSERT; NULLS NOT DISTINCT matches an existing NULL
  row. The probe picks `=` / `IS NOT DISTINCT FROM` per `ii_NullsNotDistinct`
  and always binds a real SQL NULL (a bogus datum once crashed SPI);
- a MAIN hit re-anchors the delta to that row's ctid + version token; a delta hit
  reuses the existing delta key/version; no hit takes a synthetic key as a plain
  insert;
- a branch-local DELETE frees the arbiter value: the tombstone has no image so
  phase one misses it, but the phase-two MAIN probe drops any row the delta
  shadows (token equals a delta `old_version`), so a later UPSERT rebirths it
  under a fresh synthetic key — like the keyed path ("Delta-first shadow", §1.6).

**Unsupported (existing 0A000 style):** keyless + partitioned / foreign-key /
`MERGE` / `COPY FROM` / DML-CTE, and a keyless UPSERT whose arbiter does not
resolve to exactly one UNIQUE index; consistency under concurrent `DELETE` /
whole-table rewrites (read side silent drop, apply error as fallback). Concurrent
branch-only INSERTs from **different sessions** are likewise unsafe: the `S:`
high-water mark is per-backend, so two sessions can mint the same `S:<seq>` and
the delta upsert silently keeps one row. Within one command the mark is exact
(the common case); cross-session collisions need serialized writers or a PRIMARY
KEY, like the anchor fragility above.

---

## 5. Performance

### 5.1 Performance model & notation

`N` = MAIN rows; `M` = delta rows; `A` = user columns; `S` = average bytes/row.
The delta PK is `(branch_id, relid, key)` and every write lands in the
`ON CONFLICT ... DO UPDATE` of `overlay_delta_insert`, so **`M` = distinct rows
touched, independent of operation count** (the write-side upsert performs the
latest-wins collapse — including the DELETE→re-INSERT `D→U` rewrite of §1.6 — so
the read path never sees two delta rows for one key). A delta row is far heavier than a
heap tuple — key is the PK JSON, the tuple is the whole row JSON, and
UPDATE/DELETE also store the previous image as `_base` — so a U/D row is roughly
2× the row.

| Path | Form | Complexity |
|---|---|---|
| Read: delta load | PK prefix `(branch_id, relid)`; P0 hit = point lookup | O(M) / O(1) |
| Read: delta sort | `qsort`, operators rebuilt per comparison | O(M log M) |
| Read: Pass 1 match | `bsearch` + typed key per MAIN row | O(N log M) |
| Read: Pass 2 | delta scan per miss | O(M) |
| Read: materialization | streaming, early stop | O(N + M) memory |
| Write: per DML row | state query + fetch + token + UPSERT | 2-4 SPI |
| Apply: per delta row | validation + batched DML per `(relid, op)` | O(1)/op |

### 5.2 Identified bottlenecks / first-round measurement conclusions

Environment: PG 17.11, `max_parallel_workers_per_gather=0` (**required**),
`N=200000, M=20000`, serial (metrics M1..M10 in §5.8). **The read bottleneck is
not delta size but a per-row constant overhead plus a session memory leak** — an
empty branch (`M=0`) is already ~440× a native scan.

- **MF-1 | session memory leak (highest priority) — fixed.** A full overlay grew
  backend memory ~350 MB, not reclaimed by discard: per-row string copies on the
  delta path were never freed. Fixed with a per-scan child context reset per row,
  dropping the redundant copies (also on the write and error paths); verified by
  `overlay_branch_memgrow`.
- **MF-2 | parallel path bypassed the overlay (silent misread) — fixed.** The hook
  cleared `rel->pathlist` but not `rel->partial_pathlist`, so a parallel seq scan
  ignored the delta. Fixed by clearing the partial pathlist and disabling
  parallelism for the relation (`overlay_branch_parallel`).
- **MF-3 | hard error on parallel queries — disappears with MF-2.** A worker
  restoring the branch GUC needed an SPI snapshot and failed.
- **MF-4 | per-row constant ~10 us (holds at M=0) — fixed.** Root cause was the
  per-MAIN-row PK serialization SPI; skipping all key work when the delta is
  empty cut the `M=0` full scan ~15×.
- **MF-5 | non-PK pushdown 2-4× slower — fixed.** Pushdown shrank Pass 1's hit
  set, so covering deltas fell into the Pass 2 orphan path; removing the
  redundant O(M²) folds eliminated it (~30×).

### 5.3 Read-path optimizations

- **sort + bsearch (O(M log M + N log M))**: sort the delta once, then binary
  search each MAIN row, avoiding an N×M full scan.
- **P0 PK-equality fast path**: one delta row and one MAIN row for
  `WHERE pk = const`; recognition relaxed to the PK's five btree operators plus
  `IN` / `= ANY` and `AND`/`OR` merged into one deparsed fragment; the delta side
  stays O(1) only for a single-point equality.
- **Typed PK comparison**: native btree operators via memoized comparison
  functions per type, keeping BPCHAR / NUMERIC / TIMESTAMPTZ correct.
- **Streaming early stop**: `LIMIT`/cursors truncate instead of materializing.
- **De-SPI MAIN baseline**: read the heap directly (with executor restriction
  info as prefilter); no key work when the delta is empty, typed-key construction
  when possible, per-row fallback on failure.
- **Supporting changes**: one shared tuple descriptor per pass, per-relation PK
  metadata memoized by relid, and key uniqueness collapsing the two O(M²) dedups
  to one O(M) pass — small gains that are the prerequisite for the typed path.

### 5.4 Write-path optimization WR-1 and redundant index

**WR-1** cuts the per-row SPI/planning cost of DML redirection. Statements were
rebuilt inline with literals, so `SPI_execute` fully re-parsed+planned every
time; WR-1 switches to `$1..$n` parameters cached with `SPI_prepare` +
`SPI_keepplan` and reused via `SPI_execute_plan`, backed by a `TopMemoryContext`
hash cache keyed by SQL text. Invalidation delegates to the regular plan cache;
`tuple_data` moves from a text literal to a `bytea` datum.

**Redundant index drop.** A relation-index on `(branch_id, relid)` is a strict
prefix of the delta PK; the internal table is rarely ANALYZEd, so the planner
picked the narrower index and degraded the key lookup to a filter, making the
plain-INSERT existence probe O(delta) and ~20× slower. Dropping it made INSERT
~20× faster, on par with UPDATE/DELETE; all delta accesses use only the
`(branch_id, relid)` prefix, which the PK index covers.

### 5.5 Apply batching (AP-1)

The pre-batching chain used up to 8 SPI per delta row (key→WHERE, fetch MAIN
row, version token, `_base` probe, `_base` compare, DML) with two pure wastes:
the fetch materialized the whole row while only ctid + xmin were needed, and the
token re-queried the heap for those two values.

- **Stage A (per-row merge).** Compress key→WHERE to one SPI (WHERE built in C),
  merge fetch + version into one `SELECT ctid, xmin ... FOR UPDATE LIMIT 1`, scan
  the raw tuple bytes in C for `_base`, and memoize per-relation metadata. A
  combined probe+compare SQL was a net loss (per-row literals defeat the plan
  cache) — measure **planning** time, not SPI count.
- **Stage B (set-based batching; `overlay_branch.apply_batch`, default `on`).** Per
  `(relid, op)`: a validation SELECT (first conflicting row by `ORDER BY key
  LIMIT 1`) plus batched DML (`jsonb_populate_record` + a PK join). Key uniqueness
  makes op key sets mutually exclusive, preserving D→U→I error precedence; the
  DML's own row locks replace per-row `FOR UPDATE`, and any conflict rolls back all
  batched DML. Keyless relations batch via a ctid-anchor join (`m.ctid = ...`)
  instead of a PK join. Falls back per-row for GUC off / any delta row with
  `_base`. A 20000-row apply drops from ~1261 ms to ~166 ms (~7×).

Invariants preserved: D→U→I order; per-row optimistic conflict semantics
(missing MAIN / `old_version` mismatch / HOT base-image divergence → 55000);
pure-delta cases; keyless identity; lock order advisory → catalog → user
`RowExclusiveLock`; the CAS state machine with the xact-scoped exclusive advisory
lock. Error messages stay byte-for-byte aligned with the baselines.

### 5.6 Delta size: observability

`M` is independent of operation count, so "the delta grows without bound" does
not hold; the real risk is a branch touching near the whole table, plus the
per-row weight doubled by `_base`. Two read-only products expose this:

| Metric | Definition |
|---|---|
| `delta_rows` | `count(*)` on `(branch_id, relid)` |
| `delta_insert` / `delta_update` / `delta_delete` | per-`op` row counts |
| `delta_payload_bytes` | `sum` of key + old_version + tuple_data octet lengths |
| `main_bytes` | `pg_total_relation_size(relid)` |
| `amplification` | `delta_payload_bytes / main_bytes` (includes the `_base` doubling) |

**Query interface — `branch_delta_stats(branch_name)`.** A read-only SQL
function returning one row per `(branch, relation)`, plus a `public` synonym.
It exposes counts and byte sizes only — never delta row content. Access mirrors
`list_branches()`: it reads the delta catalog, which is administrator-only per
R22, so SECURITY INVOKER is retained.

**Throttled WARNING.** `overlay_branch.delta_size_warn_rows` (int, default 0 =
disabled, PGC_USERSET). When > 0, the single delta-write choke point
(`overlay_delta_insert`) counts the current branch's delta rows once every
`overlay_branch.delta_size_check_interval` (int, default 1024) writes and emits
one WARNING per session when the count first exceeds the threshold, naming the
branch and pointing at `branch_delta_stats()`. The count is amortized over the
interval, the counter is session-local and never persisted, and the check runs
inside `PG_TRY` fail-open so a catalog/SPI problem can never break user DML.
Both GUCs are no-ops when the threshold is 0, so the default write path is
unchanged.

Reference queries remain in `test/bench/perf_baseline.sql`.

### 5.7 Measurement pitfalls

- Use **`LC_ALL=C.utf8`** (multibyte column widths otherwise cause a false diff).
- **Disable parallelism** (`max_parallel_workers_per_gather=0`) for a stable
  serial comparison.
- **Measure memory between steps**; the "object outliving `SPI_finish` in
  `TopMemoryContext`" family is easy to reintroduce.
- Do not reuse a `PREPARE` across a branch enter/leave (plan cache invalidated).
- **autovacuum noise**: clear/vacuum the delta table before comparing
  `pg_total_relation_size`.
- Do not compare pgbench tps directly with these baselines (different mix).
- **For the per-row SPI path, look at planning time, not SPI count**: set
  `pg_stat_statements.track_planning=on` and A/B within one session.

### 5.8 Baseline methodology

Harness: `test/bench/perf_baseline.sql` + `test/bench/run_perf_baseline.sh`
(`run_perf_baseline.sh 200000 20000`). It is psql-driven (`\timing` + `EXPLAIN
(ANALYZE, BUFFERS)`) and collects M1 (MAIN `count(*)`), M2/M3 (branch `count(*)`),
M4 (P0 PK equality), M5 (non-PK pushdown), M6 (EXPLAIN confirming the BranchScan),
M7 (delta size, §5.6), M8 (`apply_branch()`), M9 (MAIN after apply) and M10
(build-delta split into UPDATE/DELETE/INSERT, per-row microseconds). The delta is
built with set-based DML so `M` stays controllable. Output goes to
`perf_baseline_<N>_<M>.log`; compare the **same** `N/M` on the **same** machine,
**interleaving** A/B within one session and rotating order across rounds
(Latin-square) so drift/warm-up do not bias a configuration.

---

## 6. Key invariants and corner cases

### 6.1 Invariants

1. **The MAIN heap is never written inside a branch** — all changes go into
   `pg_branch_delta`.
2. **No-PK tables are rejected by default**; `overlay_branch.keyless_tables=on`
   switches them to best-effort ctid anchor identity (§4).
3. **The planner hook pre-check order is fixed** — B0 → B1 → R16 → B2 →
   `is_active` (§2.1).
4. **The GUC check hook is side-effect free**; only the assign hook acts, and it
   never raises ERROR and never runs SPI / relation access when
   `IsTransactionState()` is false (the abort-path GUC restore, §3.2).
5. **Recursion guards are balanced under `PG_TRY`/`PG_FINALLY`**, including the
   abort path.
6. **Cross-SPI memory lives in `TopMemoryContext`**, copied out before
   `SPI_finish()`; error-path copies use the caller's context (§2.8).
7. **Writers hold `ShareLock`, apply/discard a non-blocking `ExclusiveLock`** on
   the branch advisory key; `use_branch` takes none — only writers ever wait, so
   there is no upgrade edge and no cycle (§3.3).
8. **Observers never run destructive cleanup** — kickout runs only on the DML
   path (§3.2).
9. **Branch identity is bound once per statement** — `bid`/`mode`/`stmt_snap` from
   `BranchExecContext`, bound before `standard_ExecutorStart` (§1.1).
10. **One codec for the conflict token** — `<blk>:<off>-x<xmin>` formatting/parsing
    goes only through the shared helpers (§1.3).
11. **The MAIN row is verified before overwrite** — fetch by `_base_ctid`, assert
    `xmin == _base_xmin` (mismatch → 55000), plus the HOT base-image check
    (§1.3, §3.7).
12. **Latest-wins delta, no double apply** — the delta PK guarantees one row per
    key; the D→U→I replay NOPs on an empty net change (§3.7, §5.5).
13. **Branch operations require READ COMMITTED** — `use_branch` and the delta
    write reject `IsolationUsesXactSnapshot()` (REPEATABLE READ / SERIALIZABLE)
    with `0A000`; the freeze cannot observe a concurrent commit past a
    transaction snapshot (§3.1, §3.3).
14. **The delta-write state check reads a fresh snapshot** — never the statement's
    active snapshot, which may predate a concurrent apply commit; it re-runs only
    on a newly acquired `ShareLock` (§3.4).
15. **`PG_TRY`/`PG_CATCH` cleanup flags are `volatile`** — a local written in the
    `PG_TRY` and read in the `PG_CATCH` is indeterminate after the `longjmp`
    (C99 7.13.2.1); the abort path must still `SPI_finish()` / pop snapshots
    (§2.8).
16. **Volatile clauses are never pushed into the hidden SPI MAIN query** — only
    stable/immutable clauses, so double evaluation cannot drop rows or fire a
    side effect twice (§2.4).
17. **Only `ctid` and `tableoid` are served on a branch scan slot**; a negative
    `Var` for `xmin` / `xmax` / `cmin` / `cmax` raises `0A000` at plan-unpack
    time, because no branch row owns a storage tuple (§1.8).
18. **The emitted slot's `tts_tableOid` / `tts_tid` are set after the store** —
    `tableoid` names the relation, `ctid` the row's MAIN anchor (invalid for a
    pure-delta orphan), so system-column reads and a ctid-subquery DELETE work
    (§2.2).
19. **`current_branch()` reports the live branch context, never the raw GUC
    string** — the two diverge after a cross-branch ROLLBACK, where the GUC keeps
    the pre-transaction name while the context is dropped to no-branch (§3.2,
    §6.2).

### 6.2 Corner cases

- **Junk attribute mapping.** The UPDATE/DELETE subplan slot carries junk
  attributes (ctid, tableoid, ...), so slot positions do not match the relation
  descriptor; a helper maps a real attno to its slot position (§1.6).
- **Deferred registry fingerprint.** The schema fingerprint is written lazily at
  the first `use_branch`/`apply_branch`, so `create_branch → CREATE TABLE →
  use_branch` keeps working (§1.4). The populate is `ON CONFLICT (branch_id,
  relid) DO NOTHING` (idempotent under two sessions entering a fresh branch at
  once); `apply_branch` runs the drift-check/populate only after it holds the
  branch exclusive lock, so it never stalls behind a concurrent writer's
  first-use populate (§3.3).
- **Self apply/discard returns to Main.** A session that applies/discards its own
  branch cleans up immediately (exit branch, clear GUC, invalidate plan cache),
  with a NOTICE for discard.
- **Mode cache.** A session-local `bid → mode` hash table replaces the old catalog
  UPDATE of `pg_branch.mode`, removing the row-lock interlock of concurrent use;
  a one-argument GUC SET reuses the cached mode so snapshot mode survives
  leave→re-enter.
- **Temp-table whitelist.** Session-private TEMP relations (`pg_temp_<n>`, plus
  the `pg_toast_temp_<n>` behind them) and the other out-of-scope namespaces
  (`pg_catalog`, `information_schema`, `pg_toast*`, `overlay_branch`) are exempt
  at **every** runtime entry point, not just the `create_branch` G01 pre-flight
  (§1.8). The single decision point is `ob_schema_out_of_scope()` in
  `include/overlay_branch.h`, applied by: the write redirect
  (`overlay_should_redirect`, so a temp write is never captured into the delta),
  the BranchScan planner hook B0 (so a temp read is never overlaid), the
  write-through choke, and the utility-hook DDL gate
  (`ob_utility_targets_out_of_scope`, so `CREATE`/`ALTER`/`DROP`/`TRUNCATE`/
  `REINDEX`/`CLUSTER`/`VACUUM` aimed at a temp object pass instead of raising
  0A000).
- **Publication leak (G06).** PG 17 has no table-level `publish=false` for plain
  heaps, so a throttled one-shot WARNING is emitted at the lifecycle entry points
  when a publication covering the delta would break isolation, failing open under
  `PG_TRY` (§1.8).
- **ROLLBACK after an in-transaction `use_branch`.** A `use_branch()` inside a
  transaction that then aborts makes `AtEOXact_GUC()` / `AtEOSubXact_GUC()`
  restore the pre-transaction GUC value, re-firing the assign hook after
  `AbortTransaction()` has set the state to `TRANS_ABORT`. The LAYER-1b guard
  keeps the hook SPI-free: on the same branch it is a no-op, on a changed branch
  it warns and drops to no-branch (the GUC value itself was already restored by
  PostgreSQL and cannot be undone) (§3.2). After such a rollback the session
  sits outside any branch even though `overlay_branch.current` still names the
  pre-transaction branch: `current_branch()` reports no branch and writes go to
  MAIN (invariant 19).
- **`SET overlay_branch.current` after an explicit exit.** Right after
  `use_branch(NULL)` the context is inactive but the session still has a live
  transaction, so a plain `SET overlay_branch.current = '<branch>'` re-enters the
  branch — the LAYER-1 abort-restore guard is gated on `!IsTransactionState()`
  and must not swallow it (§3.2).
