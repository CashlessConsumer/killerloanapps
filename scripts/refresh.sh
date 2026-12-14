#!/usr/bin/env bash
# killerloanapps refresh — the whole cycle in one command.
#
#   scripts/refresh.sh [LABEL]        # LABEL defaults to today (YYYY-MM-DD)
#
# Steps: harvest live jurisdictions -> rebuild warehouse -> availability recheck ->
# rescore -> rebuild site -> commit + push (GH Pages workflow deploys).
# Historical corpora are frozen; they are never re-harvested, only re-linked.
set -euo pipefail
cd "$(dirname "$0")/.."

LABEL="${1:-$(date +%F)}"
LIVE_CC="${LIVE_CC-in lk}"
SKIP_HARVEST="${SKIP_HARVEST:-0}"
LOG="data/refresh-${LABEL}.log"

# PYTHON defaults to python3, but PATH's python3 can be a brew build without
# requests/duckdb (2026-12-14 run died on ModuleNotFoundError: requests).
# Probe candidates and use the first that can import every pipeline dep.
if [ -z "${PYTHON:-}" ]; then
  for cand in python3 /usr/local/bin/python3 /usr/bin/python3; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import requests, duckdb, yaml' >/dev/null 2>&1; then
      PYTHON="$cand"; break
    fi
  done
  if [ -z "${PYTHON:-}" ]; then
    echo "=== FAILED: no python3 with requests+duckdb+yaml on PATH ==="
    exit 1
  fi
fi
echo "python: $PYTHON ($("$PYTHON" -c 'import sys; print(sys.version.split()[0])'))"
LOCK="data/.refresh.lock"
mkdir -p data

# issue #3: single writer + fail-loud. A 2026-09-28 run died at the availability
# recheck leaving a dirty tree and a truncated log with no failure marker.
if [ -e "$LOCK" ] && kill -0 "$(cat "$LOCK")" 2>/dev/null; then
  echo "refresh already running (pid $(cat "$LOCK")); refusing to race" && exit 1
fi
echo $$ > "$LOCK"
trap 'rm -f "$LOCK"' EXIT
if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "=== FAILED: dirty working tree (commit or clean before refreshing) ===" | tee -a "$LOG"
  exit 1
fi

step() { # step <name> <cmd...> — runs, and on failure writes an explicit marker then aborts
  local name="$1"; shift
  echo "--- $name ---"
  if ! "$@"; then
    echo "=== FAILED at step: $name ===" | tee -a "$LOG"
    exit 1
  fi
}

{
  echo "=== killerloanapps refresh $LABEL · $(date -u +%FT%TZ) ==="
  if [ "$SKIP_HARVEST" = "1" ]; then
    echo "--- harvest skipped (SKIP_HARVEST=1) ---"
  else
    for cc in $LIVE_CC; do
      # seeded harvest + staging host: corpus verification needs ~2 req/app, past prod limits
      step "harvest $cc" env GPLAY_BASE="${GPLAY_BASE:-https://gplayapidev.fly.dev}" \
        "$PYTHON" scripts/harvest.py --country "$cc" --label "$LABEL" --seed
    done
  fi
  step "warehouse" "$PYTHON" scripts/build_warehouse.py
  step "availability recheck" "$PYTHON" scripts/check_deletions.py
  step "score" "$PYTHON" scripts/score.py
  step "site" "$PYTHON" scripts/build_site.py
  for cc in $LIVE_CC; do
    prefix="$(printf '%s' "$cc" | tr '[:lower:]' '[:upper:]')"
    mapfile -t snapshots < <(printf '%s\n' data/harvests/${prefix}_20??-??-??.db | sort -r)
    if [ "${#snapshots[@]}" -gt 2 ]; then
      for snapshot in "${snapshots[@]:2}"; do
        [ -f "$snapshot" ] || continue
        rm -f -- "$snapshot" "$snapshot-journal" "$snapshot-wal" "$snapshot-shm"
        echo "pruned $snapshot"
      done
    fi
  done
  echo "--- publish ---"
  git add -A
  if git diff --cached --quiet; then
    echo "no changes to publish"
  else
    VERDICTS="$(duckdb data/killerloanapps.duckdb -noheader -list -c "SELECT jurisdiction || ':' || status || '=' || COUNT(*) FROM availability GROUP BY jurisdiction, status ORDER BY jurisdiction, status" | paste -sd' ' -)"
    git -c user.name="CashlessConsumer" -c user.email="cashlessconsumerin@gmail.com" \
      commit -q -m "refresh $LABEL: harvest live corpora + availability + scores" \
      -m "availability: $VERDICTS"
    git push -q origin main
    echo "pushed $(git rev-parse --short HEAD)"
  fi
  echo "=== done ==="
} 2>&1 | tee -a "$LOG"
# tee appends the final marker lines after the commit above; sweep them into a
# follow-up commit so the next run's clean-tree guard never trips (issue since
# 2026-11-02: 533a6df, 6ec7d73).
if ! git diff --quiet; then
  git add "$LOG"
  git -c user.name="CashlessConsumer" -c user.email="cashlessconsumerin@gmail.com" \
    commit -q -m "log: trailing lines from $LABEL run written post-commit"
  git push -q origin main
fi
