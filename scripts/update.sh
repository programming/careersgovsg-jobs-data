#!/usr/bin/env bash
#
# Update the warehouse safely, from any machine.
#
#   scripts/update.sh
#
# Unlike scripts/sync-and-ingest.sh (which is the VPS's nightly job: it also
# fetches the Workable side channel, pushes, and takes a flock), this is the
# read-only update path: pull both remotes, append new revisions to the DB,
# verify the result. No flock (macOS has none), no Deno, no push, no credentials.
#
# Exit 0 = the DB now reflects every revision in git. Non-zero = it does not,
# and the last lines say why. Safe to re-run at any time; the ingester is
# idempotent, so "0 new revisions" is a normal result.

set -uo pipefail

REPO="${JOBS_REPO:-$HOME/careersgovsg-jobs-data}"
cd "$REPO" 2>/dev/null || { echo "FAIL: no repo at $REPO (set JOBS_REPO=)"; exit 2; }

say() { printf '  %s\n' "$*"; }
fail() { echo; echo "FAIL: $*"; exit 1; }

echo "=== updating $REPO"

# 1. A dirty tree is the one thing that must stop us before anything else: a
#    conflicted or half-merged tree would be ingested, silently corrupting state.
if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
  git status --short --untracked-files=no | sed 's/^/    /'
  fail "tracked files are modified. Commit, stash, or discard them, then re-run.
      If a merge was left half-done, run: git merge --abort"
fi
say "working tree clean"

# 2. Fetch both remotes. A failed fetch is not fatal — the local history is still
#    ingestable and the checks at the end will show whether we fell behind.
if git fetch --all --prune --quiet 2>/dev/null; then
  say "fetched origin + upstream"
  fetched=1
else
  say "WARNING: fetch failed (offline?) - continuing with local history"
  fetched=0
fi
git rev-parse --verify -q upstream/main >/dev/null || \
  say "note: no upstream remote; origin alone lags upstream by up to ~30 min"

# 3. Merge each remote that is ahead, aborting loudly on conflict.
for remote in origin upstream; do
  git rev-parse --verify -q "$remote/main" >/dev/null || { say "skip: no $remote/main"; continue; }
  behind=$(git rev-list --count "HEAD..$remote/main")
  [ "$behind" -eq 0 ] && { say "$remote/main: nothing new"; continue; }
  say "$remote/main: merging $behind commit(s)"
  if ! git merge --no-ff --no-edit "$remote/main" >/dev/null; then
    git merge --abort 2>/dev/null
    fail "merge conflict with $remote/main - resolve by hand (git merge $remote/main), do NOT ingest a conflicted tree"
  fi
done

# 4. Append new revisions to the database.
python3 sqlite/ingest.py || fail "ingest.py refused (see message above; if it names an old schema, rebuild: rm sqlite/jobs.db* && python3 sqlite/ingest.py)"

# 5. Prove it. Snapshot count must equal the revisions on disk, and the anchor
#    must equal the newest data commit - otherwise revisions were not ingested.
python3 - <<'PY'
import sqlite3, subprocess, datetime as dt, sys
c = sqlite3.connect('sqlite/jobs.db')
snaps = c.execute('select count(*) from snapshots').fetchone()[0]
anchor = c.execute('select max(observed_at) from snapshots').fetchone()[0]
live = c.execute('select count(*) from current_jobs').fetchone()[0]
healthy = c.execute('pragma quick_check').fetchone()[0]
run = lambda *a: subprocess.run(a, capture_output=True, text=True).stdout
revs = len([l for l in run('git','log','--format=%H','--','data/job-listings.json').splitlines() if l])
newest = run('git','log','-1','--format=%cI','--','data/job-listings.json').strip()
ok = True
print(f"\n  snapshots {snaps} vs revisions on disk {revs}  ->", "OK" if snaps==revs else "STALE")
print(f"  anchor {anchor} vs newest data commit {newest}  ->", "OK" if anchor==newest else "STALE")
print(f"  live postings {live} | integrity {healthy}")
if snaps != revs or anchor != newest or healthy != 'ok':
    ok = False
# Freshness against the world, not just against git: the source publishes twice
# per weekday, so a newest commit older than ~3 days means the upstream pipeline
# (not your copy) has stopped.
age = (dt.datetime.now(dt.timezone.utc) - dt.datetime.fromisoformat(newest.replace('Z','+00:00'))).days
print(f"  newest data commit is {age} day(s) old", "" if age <= 3 else "  <-- check upstream: its pipeline may have stopped")
sys.exit(0 if ok else 1)
PY
status=$?

echo
[ "$status" -eq 0 ] && echo "UPDATE OK - the DB reflects every revision in git" || echo "UPDATE INCOMPLETE - see the STALE line above"
exit "$status"
