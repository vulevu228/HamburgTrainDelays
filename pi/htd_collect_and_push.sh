#!/bin/bash
# HamburgTrainDelays on the Pi: collect, then commit + push hamburg_delays.csv if it changed.
# Port of scripts/collect_and_push.ps1: always reset to origin/main BEFORE collecting and redo the whole
# cycle on a rejected push (the collector rewrites the whole CSV, so rebasing its diff never works).
# Shallow clone in ~/hamburg-delays (15 MB), push via deploy key (ssh alias github-htd, this repo only).
# NO_PUSH=1 -> collect only (test). Log: ~/hamburg-delays-collector.log
cd ~/hamburg-delays
LOG=~/hamburg-delays-collector.log
log() { echo "$(date '+%Y-%m-%d %H:%M:%S')  $*" >> "$LOG"; }
# Every shallow fetch+reset orphans the previous ~10 MB CSV blob as a loose object (~1 GB/week);
# prune them on every exit so .git stays small.
trap 'git reflog expire --expire=now --all; git gc -q --prune=now' EXIT
PY=~/venvs/collectors/bin/python
CSV=hamburg_delays.csv
SAVE=~/hamburg-delays-unpushed.csv   # rows that are not on GitHub yet; only there between a failed and the next good push
# 2026-12-12: a lock left by a power cut or kill made reset + commit fail while push said "up to date" (false success).
# systemd runs only one instance, so any lock found here is old.
find .git -name '*.lock' -type f -delete

# Adds the rows of $SAVE to the fresh CSV. Key = train_id, the later check_time wins via the collector's merge_row().
# Keeps only the differing rows in RAM (unit cap 250 MB).
merge_unpushed() {
    $PY - "$SAVE" <<'EOF'
import csv, os, sys
sys.path.insert(0, "scripts")
from hamburg_collector import CSV_PATH, FIELDS, merge_row

def rows(path, strict=False):   # strict: skip rows damaged by a power cut
    with open(path, newline="", encoding="utf-8", errors="replace") as fh:
        reader = csv.DictReader(fh)
        if "train_id" not in (reader.fieldnames or []):
            sys.exit(f"{path}: no train_id column")
        for r in reader:
            if not r["train_id"] or strict and (None in r or None in r.values() or "\0" in "".join(r.values())):
                continue
            yield {k: r.get(k) or "" for k in FIELDS}

pushed = {hash(tuple(r.values())) for r in rows(CSV_PATH)}
mine = {r["train_id"]: r for r in rows(sys.argv[1], strict=True) if hash(tuple(r.values())) not in pushed}
del pushed
n, tmp = len(mine), CSV_PATH + ".tmp"
with open(tmp, "w", newline="", encoding="utf-8") as fh:
    w = csv.DictWriter(fh, fieldnames=FIELDS, lineterminator="\n")
    w.writeheader()
    for r in rows(CSV_PATH):
        m = mine.pop(r["train_id"], None)
        if m:
            old, new = sorted((r, m), key=lambda x: x["check_time"])
            r = merge_row(old, {**new, "_in_changes": True})
        w.writerow(r)
    w.writerows(mine.values())
os.replace(tmp, CSV_PATH)
print(f"merged {n} unpushed rows ({len(mine)} new trains)")
EOF
}

for attempt in 1 2 3 4 5; do
    # 2026-12-12: the reset below drops local commits; keep their rows first (GitHub outage, rejected push)
    if [ -s $CSV ] && { [ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ] || ! git diff --quiet -- $CSV; }; then
        cp $CSV "$SAVE.tmp" && mv "$SAVE.tmp" "$SAVE" || { log "could not save unpushed rows"; exit 1; }
    fi
    if git fetch -q --depth 1 origin main && git reset -q --hard origin/main && [ -f "$SAVE" ]; then
        if out=$(merge_unpushed 2>&1); then log "$out"
        else log "merge of unpushed rows FAILED, kept as $SAVE.bad: $out"; mv "$SAVE" "$SAVE.bad"; fi
    fi
    if ! out=$($PY scripts/hamburg_collector.py 2>&1); then log "collector FAILED: $out"; exit 1; fi
    log "$(echo "$out" | tr '\n' ' ')"
    # 2026-12-12: a commit that is still waiting for its push is not "nothing to do" (retry within the same minute)
    if git diff --quiet -- hamburg_delays.csv && [ "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" ]; then log "no dataset change - nothing to commit"; exit 0; fi
    if [ -n "$NO_PUSH" ]; then log "NO_PUSH test: change not committed"; git checkout -q -- hamburg_delays.csv; exit 0; fi
    stamp=$(date -u '+%Y-%m-%d %H:%M UTC')
    git diff --quiet -- hamburg_delays.csv || git -c user.name=hamburg-delays-collector -c user.email=collector@hamburg-delays.local \
        commit -q -m "data: hamburg delays $stamp" -- hamburg_delays.csv || { log "commit FAILED"; exit 1; }
    if push=$(git push -q origin HEAD:main 2>&1); then rm -f "$SAVE"; log "committed + pushed: $stamp (attempt $attempt)"; exit 0; fi
    log "push rejected (attempt $attempt), re-syncing: $push"
done
log "could not push after 5 attempts - next run retries"; exit 1
