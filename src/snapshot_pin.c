/*-------------------------------------------------------------------------
 *
 * snapshot_pin.c
 *	  Overlay Branch SNAPSHOT-mode MVCC horizon pin (replication-slot backed).
 *
 *	  A frozen snapshot in SNAPSHOT mode reads MAIN through its captured
 *	  xmin.  A locally held Snapshot cannot keep the cluster horizon from
 *	  advancing: its pseudo-registration never enters RegisteredSnapshots,
 *	  so MyProc->xmin is cleared at every transaction end and is ignored
 *	  while the session is idle.  A concurrent VACUUM could then reclaim the
 *	  row versions the frozen view still needs -- and even mark the page
 *	  PD_ALL_VISIBLE, so the heap scan's all-visible shortcut bypasses the
 *	  xmin visibility check and returns the NEW MAIN tuple.
 *
 *	  The only extension-reachable cluster-wide lever is the replication-slot
 *	  xmin: ReplicationSlotsComputeRequiredXmin() aggregates each in-use
 *	  slot's effective_xmin into procArray->replication_slot_xmin, which
 *	  ComputeXidHorizons() folds into the horizon (OldestXmin) that VACUUM
 *	  uses.  This module maintains ONE physical persistent slot per backend
 *	  (name "ob_snap_<pid>"), pinning the minimum xmin across the session's
 *	  actively-read frozen snapshots.  See doc/internals.md section 3.9.
 *
 *-------------------------------------------------------------------------
 */
#include "postgres.h"

#include "overlay_branch.h"
#include "snapshot_pin.h"

#include "access/xlog.h"
#include "miscadmin.h"
#include "replication/slot.h"
#include "storage/ipc.h"
#include "storage/lwlock.h"
#include "storage/procarray.h"

/* GUC: overlay_branch.snapshot_horizon_pin */
bool		ob_snapshot_horizon_pin = true;

#define OB_SNAP_SLOT_PREFIX		"ob_snap_"
#define OB_SNAP_SLOT_PREFIX_LEN	8

/* Warn-once latch for the best-effort degradation path. */
static bool ob_snapshot_pin_warned = false;

/* before_shmem_exit registration latch (per backend). */
static bool ob_snapshot_pin_exit_registered = false;

static void
ob_snapshot_pin_exit(int code, Datum arg);

static void
ob_snapshot_pin_slotname(char *out, Size outlen)
{
	snprintf(out, outlen, "%s%d", OB_SNAP_SLOT_PREFIX, (int) MyProcPid);
}

/* Recognize "ob_snap_<digits>" and return the encoded pid. */
static bool
ob_snapshot_pin_parse_pid(const char *name, int *pid_out)
{
	const char *p = name + OB_SNAP_SLOT_PREFIX_LEN;
	int			val = 0;

	if (strncmp(name, OB_SNAP_SLOT_PREFIX, OB_SNAP_SLOT_PREFIX_LEN) != 0)
		return false;
	if (*p == '\0')
		return false;
	for (; *p != '\0'; p++)
	{
		if (*p < '0' || *p > '9')
			return false;
		val = val * 10 + (*p - '0');
		if (val > 0x7FFFFFFF)
			return false;
	}
	*pid_out = val;
	return true;
}

/* One-shot WARNING; used only when the pin cannot be established. */
static void
ob_snapshot_pin_warn_once(const char *detail)
{
	if (ob_snapshot_pin_warned)
		return;
	ob_snapshot_pin_warned = true;
	ereport(WARNING,
			(errmsg("overlay_branch: SNAPSHOT-mode MVCC horizon pin is unavailable; "
					"a concurrent VACUUM may disturb frozen snapshots"),
			 errdetail("%s", detail),
			 errhint("Set wal_level >= replica and max_replication_slots > 0, or "
					 "disable overlay_branch.snapshot_horizon_pin to silence this "
					 "warning.")));
}

/*
 * Whether the server can host our physical slot at all.  Mirrors
 * CheckSlotRequirements() but reports (and warns) instead of raising, so
 * pinning never breaks use_branch().
 */
static bool
ob_snapshot_pin_available(void)
{
	if (RecoveryInProgress())
	{
		ob_snapshot_pin_warn_once("the server is in recovery");
		return false;
	}
	if (max_replication_slots == 0)
	{
		ob_snapshot_pin_warn_once("max_replication_slots is 0");
		return false;
	}
	if (wal_level < WAL_LEVEL_REPLICA)
	{
		ob_snapshot_pin_warn_once("wal_level is lower than replica");
		return false;
	}
	return true;
}

/*
 * Drop any ob_snap_* slot whose encoded pid is not a live backend, plus a
 * same-pid leftover from a prior (crashed / restarted) session.  Slots
 * currently held by another backend are left alone.  Best-effort: drops are
 * wrapped so a concurrent race cannot abort the caller.
 */
static void
ob_snapshot_pin_reap(void)
{
	int			i;
	int			mypid = (int) MyProcPid;

	if (ReplicationSlotCtl == NULL)
		return;

	for (i = 0; i < max_replication_slots; i++)
	{
		ReplicationSlot *s = &ReplicationSlotCtl->replication_slots[i];
		char		namebuf[NAMEDATALEN];
		pid_t		active_pid;
		int			slotpid;

		LWLockAcquire(ReplicationSlotControlLock, LW_SHARED);
		if (!s->in_use)
		{
			LWLockRelease(ReplicationSlotControlLock);
			continue;
		}
		strlcpy(namebuf, NameStr(s->data.name), sizeof(namebuf));
		active_pid = s->active_pid;
		LWLockRelease(ReplicationSlotControlLock);

		if (!ob_snapshot_pin_parse_pid(namebuf, &slotpid))
			continue;

		/* Another backend holds it right now -> leave it alone. */
		if (active_pid != 0 && active_pid != mypid)
			continue;
		/* A live backend (other than us) owns this pid -> leave it alone. */
		if (slotpid != mypid && BackendPidGetProc(slotpid) != NULL)
			continue;

		PG_TRY();
		{
			ReplicationSlotAcquire(namebuf, true);	/* nowait */
			ReplicationSlotDropAcquired();
		}
		PG_CATCH();
		{
			FlushErrorState();
		}
		PG_END_TRY();
	}
}

/*
 * Create this session's pin slot (leaves it acquired: MyReplicationSlot set,
 * active_pid == MyProcPid).  Best-effort: returns false on any failure.
 */
static bool
ob_snapshot_pin_create(void)
{
	char		slotname[NAMEDATALEN];
	volatile bool created = false;

	ob_snapshot_pin_slotname(slotname, sizeof(slotname));

	/* Reap orphans and any same-pid leftover before creating. */
	ob_snapshot_pin_reap();

	PG_TRY();
	{
		ReplicationSlotCreate(slotname, false, RS_PERSISTENT,
							  false, false, false);
		created = true;
	}
	PG_CATCH();
	{
		FlushErrorState();
		created = false;
	}
	PG_END_TRY();

	if (!created)
	{
		ob_snapshot_pin_warn_once("could not create the per-session replication slot");
		return false;
	}

	/*
	 * Register the exit cleanup lazily, on the backend that actually owns a
	 * slot.  _PG_init() cannot do this: under shared_preload_libraries it runs
	 * in the postmaster, and every backend calls on_exit_reset() during
	 * InitPostmasterChild(), which wipes the inherited before_shmem_exit list.
	 * Registering here (post-reset, in the owning backend) guarantees the slot
	 * is dropped on clean exit / FATAL, so it cannot outlive us and pin the
	 * cluster horizon forever.
	 */
	if (!ob_snapshot_pin_exit_registered)
	{
		before_shmem_exit(ob_snapshot_pin_exit, (Datum) 0);
		ob_snapshot_pin_exit_registered = true;
	}
	return true;
}

/*
 * Write the pin value while the slot is acquired.  Following
 * PhysicalReplicationSlotNewXmin() (walsender.c): set data.xmin and
 * effective_xmin together.  Keeping data.xmin valid is what makes the pin
 * survive ReplicationSlotRelease() -- it clears effective_xmin only when
 * data.xmin is invalid.
 */
static void
ob_snapshot_pin_write_xmin(ReplicationSlot *slot, TransactionId xmin)
{
	Assert(slot != NULL);
	Assert(slot == MyReplicationSlot);

	SpinLockAcquire(&slot->mutex);
	slot->data.xmin = xmin;
	slot->effective_xmin = xmin;
	SpinLockRelease(&slot->mutex);

	ReplicationSlotMarkDirty();
	ReplicationSlotsComputeRequiredXmin(false);
}

void
ob_snapshot_pin_set(TransactionId xmin)
{
	if (ReplicationSlotCtl == NULL)
		return;

	if (!ob_snapshot_horizon_pin)
	{
		/* GUC turned off at runtime -> make sure no stale pin survives. */
		ob_snapshot_pin_clear();
		return;
	}

	if (!TransactionIdIsNormal(xmin))
		return;

	if (!ob_snapshot_pin_available())
		return;

	if (MyReplicationSlot == NULL)
	{
		if (!ob_snapshot_pin_create())
			return;
	}

	ob_snapshot_pin_write_xmin(MyReplicationSlot, xmin);

	/*
	 * Release right away: a released persistent slot keeps effective_xmin
	 * (data.xmin stays valid), so an idle session still holds the horizon
	 * without keeping the slot "active".
	 */
	ReplicationSlotRelease();
}

void
ob_snapshot_pin_clear(void)
{
	char		slotname[NAMEDATALEN];

	if (ReplicationSlotCtl == NULL)
		return;

	/* If we happen to be holding it, release first. */
	if (MyReplicationSlot != NULL)
		ReplicationSlotRelease();

	ob_snapshot_pin_slotname(slotname, sizeof(slotname));
	if (SearchNamedReplicationSlot(slotname, true) == NULL)
		return;

	PG_TRY();
	{
		ReplicationSlotAcquire(slotname, true);	/* nowait */
		ReplicationSlotDropAcquired();
	}
	PG_CATCH();
	{
		FlushErrorState();
	}
	PG_END_TRY();
}

/* before_shmem_exit callback (registered lazily by ob_snapshot_pin_create):
 * a cleanly- or FATAL-exiting backend leaves no slot behind. */
static void
ob_snapshot_pin_exit(int code, Datum arg)
{
	(void) code;
	(void) arg;
	ob_snapshot_pin_clear();
}
