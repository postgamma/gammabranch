#ifndef OVERLAY_BRANCH_SNAPSHOT_PIN_H
#define OVERLAY_BRANCH_SNAPSHOT_PIN_H

#include "postgres.h"

/*
 * SNAPSHOT-mode MVCC horizon pin (replication-slot backed).
 *
 * A frozen snapshot in SNAPSHOT mode reads MAIN through its captured xmin.
 * A local Snapshot cannot keep the cluster horizon from advancing (its
 * pseudo-registration never enters RegisteredSnapshots, so MyProc->xmin is
 * cleared at every transaction end), so a concurrent VACUUM could reclaim the
 * row versions the frozen view still needs.  This module maintains ONE
 * physical persistent replication slot per backend, whose effective_xmin pins
 * the cluster horizon via ReplicationSlotsComputeRequiredXmin().  See
 * doc/internals.md §3.9.
 */

/* GUC: overlay_branch.snapshot_horizon_pin (bool, default on, PGC_SUSET). */
extern bool ob_snapshot_horizon_pin;

/* Set/advance this session's horizon pin to xmin, creating the backing slot
 * on first use.  Best-effort: never raises (a failed pin degrades to unpinned
 * reads with a one-shot WARNING). */
extern void ob_snapshot_pin_set(TransactionId xmin);

/* Drop this session's horizon pin (and its backing slot).  Idempotent. */
extern void ob_snapshot_pin_clear(void);

#endif							/* OVERLAY_BRANCH_SNAPSHOT_PIN_H */
