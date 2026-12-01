# HANDOVER — careersgovsg job-listings warehouse

Written 2026-12-01 for an AI assistant (or a person) picking this up on a new
machine. **The only job here is: keep the warehouse current, so the history stays
analysable.** Everything else in this repo (a nightly sync on a VPS, some board
coverage work) is optional plumbing around that.

If you read one other file, read `deploy/RUNBOOK.md`. If you read two, add
`sqlite/README.md` (the data model).

---

## 1. What this is

A historical record of every job posting on Careers@Gov, Singapore's public-sector
job site. A fork of `opengovsg/careersgovsg-jobs-data` fetches the public feeds
twice each weekday and commits the raw JSON, so **git history is the archive**.
`sqlite/jobs.db` is a *derived* SQLite index over that history — one row per
posting per revision — which makes lifecycle questions answerable:

- when a posting first appeared, and when it stopped appearing
- how its closing date moved (deadline extensions = the requisition is hard to fill)
- whether it was re-advertised (start date reset)
- whether its description text was edited while open (content versions by hash)
- whether it migrated between boards (a posting can hold more than one `natural_key`)

**The purpose is future analysis.** Nobody needs this to be a website, and nothing
here needs to be fast. Correctness of history is the whole value.

## 2. Where everything lives

| what | where |
|---|---|
| the archive (every revision of the raw feeds) | git history in `programming/careersgovsg-jobs-data`, mirrored on `opengovsg/careersgovsg-jobs-data` |
| tooling | same repo: `sqlite/`, `scripts/`, `deploy/` |
| the derived DB (`sqlite/jobs.db`, ~1 GB) | **not** in git (`.gitignore`); published as release asset `sqlite-warehouse → jobs.db`, rebuilt daily by CI |
| the nightly sync that keeps the fork's data current | a systemd timer on a VPS, **already running** — you do not need to reproduce it |

## 3. Routine: get current (the whole job)

```bash
cd <repo>
scripts/update.sh
```

That is the supported path: pull both remotes, append new revisions to the DB,
then prove the result. Exit 0 means *the DB reflects every revision in git*. It is
idempotent — "0 new revisions" is a normal, successful outcome.

Manual equivalent, if you prefer to see each step:

```bash
git status --porcelain --untracked-files=no   # must print nothing; if not, stop
git fetch --all --prune                       # a failure here just means offline
git pull --no-ff origin main
git rev-list --count HEAD..upstream/main      # if > 0: git merge --no-ff upstream/main
python3 sqlite/ingest.py
```

`ingest.py` needs only Python 3 and the repo — no network, no Deno, no credentials.

### Fresh machine, first time

```bash
gh repo clone programming/careersgovsg-jobs-data -- --quiet     # FULL clone; see rule 1
cd careersgovsg-jobs-data
gh release download sqlite-warehouse -p jobs.db -D sqlite \
  -R programming/careersgovsg-jobs-data                         # -R is required, see §6
python3 sqlite/ingest.py                                        # catches up anything newer than that build
```

If `sqlite/jobs.db` is missing and you cannot download it, rebuild from history:
`python3 sqlite/ingest.py` — a full backfill measured **374 s / 398 revisions**
(same again for ~420), producing a ~1 GB DB.

## 4. Hard rules (breaking these loses history — the one thing that matters)

1. **Never clone shallow** (`--depth 1`, `--single-branch`). `ingest.py` replays
   git history; a truncated clone produces a truncated database *with no error*.
2. **Never run `ingest.py` with `--max-revisions` or `--since`** on the real DB.
   Those exist only for throwaway previews; they permanently drop older revisions,
   which destroys first-seen dates, deadline changes, content versions and board
   migrations. Full history only.
3. **Never treat the DB as the record.** It is 100% derived: free to delete,
   rebuild, move or re-download. The git history (`data/job-listings.json`, twice
   each weekday since 2026-02-09, plus `data/workable-job-listings.json`) cannot be
   re-collected from anywhere — the sources only ever serve *current* listings.
   So: back up / preserve git, never bother backing up the DB.
4. **A failed fetch is not an error; a conflicted tree is.** Never ingest while a
   merge is half-done (`git merge --abort` first).
5. **"Removed" ≠ closed.** A posting leaving the tracked feeds means it left those
   boards, not that the job is gone. Agencies hosting on their own ATS are
   invisible to this data entirely.

## 5. Timing (all times Asia/Singapore, weekdays only — nothing at weekends)

| what | when |
|---|---|
| upstream data commit #1 / #2 | ~10:50 / ~15:50 |
| Workable side channel (from the fork's CI) | ~10:40 / ~15:40 |
| fork merges upstream | ~11:20 / ~16:20, plus a 21:00 catch-up |
| GitHub DB asset rebuilt | ~12:15 / ~17:15 |

So running `scripts/update.sh` **any time after ~16:30 SGT** gets the complete day.
Before ~10:50 it will simply report nothing new.

## 6. Failure modes seen in practice

| symptom | cause | fix |
|---|---|---|
| `release not found` on `gh release download` | `gh` resolved the repo from cwd and picked the *parent* (opengovsg), which publishes no releases | pass `-R programming/careersgovsg-jobs-data`, or use the raw URL: `curl -L -o sqlite/jobs.db https://github.com/programming/careersgovsg-jobs-data/releases/download/sqlite-warehouse/jobs.db` |
| `ingest.py` refuses, naming an old schema | DB built by an older revision of the script | `rm sqlite/jobs.db* && python3 sqlite/ingest.py` (rebuild, ~6 min) |
| `sync-and-ingest.sh` prints "another sync is already running" and exits 0 | that script locks with `flock`, which **macOS lacks** — the failure is inverted into a no-op | use `scripts/update.sh` (no flock) or `brew install flock` |
| update "succeeds" but data looks old | the upstream pipeline stopped, not your copy | check the newest data-commit date; `update.sh` prints its age and flags > 3 days |
| checks pass but you suspect staleness | git and DB agree on week-old data | compare the newest commit date against today, not against git |

## 7. Verify current (the only check that matters)

```bash
python3 -c "
import sqlite3, subprocess
c = sqlite3.connect('sqlite/jobs.db')
n = c.execute('select count(*) from snapshots').fetchone()[0]
a = c.execute('select max(observed_at) from snapshots').fetchone()[0]
run = lambda *x: subprocess.run(x, capture_output=True, text=True).stdout
revs = len([l for l in run('git','log','--format=%H','--','data/job-listings.json').splitlines() if l])
newest = run('git','log','-1','--format=%cI','--','data/job-listings.json').strip()
print('snapshots', n, 'vs revisions', revs, '->', 'OK' if n == revs else 'STALE')
print('anchor', a, 'vs newest commit', newest, '->', 'OK' if a == newest else 'STALE')"
```

Both lines must say OK. `scripts/update.sh` runs exactly this and exits non-zero
otherwise. Baseline at handover: **420 snapshots / 420 revisions, anchor
2026-12-01T07:56:23Z, 888,629 job rows, 29,342 content versions, 1,971 live
postings, integrity ok.**

## 8. Data model in one screen

```
snapshots      one row per ingested revision   (sha, observed_at = UTC commit time, records)
job_snapshots  one row per (snapshot, job)     light fields only + content_hash
job_content    the heavy text, deduped by content_hash (job_description, requirements, ...)
current_jobs   VIEW: the newest snapshot + its content = what is live now
watchlist      unused, and unused on purpose — do not build on it
```

- `natural_key` = `platform|jobId|postingNo`. Platforms: `hrp` (Careers@Gov feed, all
  agencies), `greenhouse` (board `govtech`), `workable` (six public-sector accounts).
- **Anchor every "now" query to `SELECT MAX(observed_at) FROM snapshots`**, never to
  wall-clock time: the data is a point-in-time copy.
- `start_date` and `closing_date` are **epoch milliseconds**; a NULL `closing_date`
  means the source publishes no deadline (treat as "no deadline", never "closed").
- `remaining_days` is upstream's "time since posting" string, *not* a closing
  countdown. Use `closing_date` for deadlines.
- Full text lives only in `job_content`; join on `(natural_key, content_hash)` to
  recover the exact text live at any past revision.

## 9. Analysis starting points

```bash
python3 sqlite/query.py stats                        # funnel/aggregate overview
python3 sqlite/query.py latest --limit 20            # live postings
python3 sqlite/query.py closing_soon --param days=7  # deadlines in the window
python3 sqlite/query.py diff_recent                  # what moved in the newest revision
python3 sqlite/query.py search --param q='cyber'
python3 sqlite/query.py lifecycle --param natural_key='workable|csa-sg|273E67D3FC'
python3 sqlite/query.py content_history --param natural_key='...'
python3 sqlite/query.py agency_history --param agency='MAS'
python3 sqlite/query.py field_trends
```

Four questions this history answers well — worth reusing rather than re-deriving:

1. **How long is a posting normally up?** Median lifespan of a *closed* posting in
   this data is **14 days** (p25 11, p75 25). So a role open 100+ days is a 7×
   outlier: the strongest single signal in the dataset.
2. **Is it hard to fill?** Relisting shows as `start_date` jumping forward while
   `content_hash` stays constant; deadline pressure shows as `closing_date` moving
   out. At handover: 1,672 postings had a deadline move, 1,395 were re-advertised,
   755 had their deadline pushed ≥ 30 days.
3. **Did the ad change?** `count(distinct content_hash)` per `natural_key` > 1 means
   the text was rewritten while open (2,450 postings at handover).
4. **Did it migrate boards?** Match on title + agency across platforms; a posting
   that moved gets a new `natural_key`, so a single-key lifecycle query understates
   its real age.

## 10. Scope discipline

The user asked only for **pull + update + keep history analysable**. Do not, unless
asked: add new job boards, build a website, clean up the data model, or "optimise"
the DB by pruning history. Coverage is deliberately a fixed set of boards, and two
further board families (RecruiterPal tenants, DesignSingapore/PageUp) were scoped
and intentionally left unbuilt.
