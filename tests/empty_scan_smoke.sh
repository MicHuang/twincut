#!/usr/bin/env bash
# tests/empty_scan_smoke.sh — runs whose scan finds NO media candidates.
#
# A hash index that holds only its "# meta:" header is a valid, empty cache,
# and a run's own hash list can be an empty file. bin/twincut.sh read both
# with `grep -v '^#'`, which then selects nothing and therefore exits 1 — and
# `set -euo pipefail` turned that into an abort.
# The run emitted run_start, then exited 1 with no SUMMARY and no run_end, so
# the Web UI's SSE consumer held a run that never closed. Exit 1 also collides
# with --exit-code-on-dupes, where it means "duplicates were processed".
#
# Every other suite scans at least one media file on each side, which is why
# this survived. The cases below reach each place that reads a header-only
# index: the source-side filter (self-check), the backup-internal dupe scan
# and the count-only backup-dupe summary (cross-check, backup self-check),
# and the post-run cache prune, which only non-dry runs reach.
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TW="$ROOT/bin/twincut.sh"
PASS=0; FAIL=0
assert(){
  local what="$1" cond="$2"
  if eval "$cond"; then echo "  ok   $what"; PASS=$((PASS+1));
  else echo "  FAIL $what (cond: $cond)"; FAIL=$((FAIL+1)); fi
}

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# twincut indexes media extensions only, so .txt/.md files make a directory
# that is non-empty yet yields zero candidates. photo() makes a side
# non-empty where a case needs one; its content is unique per call site.
nomedia(){ mkdir -p "$1"; printf 'a\n' > "$1/notes.txt"; printf 'b\n' > "$1/readme.md"; }
photo(){ mkdir -p "$1"; printf '%s' "$2" > "$1/${3:-photo.jpg}"; }

# check_case <label> <twincut args...>
# Runs from inside the case's own directory, so a cwd-relative default such
# as ./_QUARANTINE can never land in the repository.
check_case(){
  local label="$1"; shift
  local out="$TMP/$label.out" err="$TMP/$label.err" rc=0 ends
  ( cd "$TMP/$label" && "$TW" "$@" --json-events ) </dev/null \
    >"$out" 2>"$err" || rc=$?
  ends=$(grep -c '"type":"run_end"' "$out" || true)
  assert "$label: exits 0" "[ '$rc' = '0' ]"
  assert "$label: emits exactly one run_end" "[ '$ends' = '1' ]"
  assert "$label: run_end status=succeeded" \
    "grep -q '\"type\":\"run_end\".*\"status\":\"succeeded\"' '$out'"
  assert "$label: prints the SUMMARY" "grep -q '^===== SUMMARY =====' '$err'"
}

# --- recommended self-check --------------------------------------------------
# The source-side filter reads the source index when one is in use (a dry run
# creates it; here it holds only its header) and otherwise the run's own hash
# list (here an empty file). Both inputs select no rows.
L=self-check-dry; nomedia "$TMP/$L/scan"
check_case "$L" --self-check "$TMP/$L/scan" --dry-run
L=self-check-real; nomedia "$TMP/$L/scan"
check_case "$L" --self-check "$TMP/$L/scan"

# Preview, then run: the documented flow. Only a dry run creates the source
# index, so only a real run that follows one reaches the post-run prune of it.
L=self-check-preview-then-run; nomedia "$TMP/$L/scan"
( cd "$TMP/$L" && "$TW" --self-check "$TMP/$L/scan" --dry-run ) </dev/null \
  >/dev/null 2>&1 || true
IDX="$TMP/$L/scan/.source_hashindex.txt"
# Guard: without a header-only index on disk this case would test nothing.
assert "$L: preview left a header-only source index" \
  "[ -f '$IDX' ] && ! grep -qv '^#' '$IDX'"
check_case "$L" --self-check "$TMP/$L/scan"

# --- legacy source self-check: the same filter, reached through its own flags -
L=report-source-dupes; nomedia "$TMP/$L/src"; photo "$TMP/$L/bk" "$L"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --report-source-dupes --quarantine "$TMP/$L/quar"

# --- cross-check (the default mode) against a backup with no media -----------
# The backup-internal dupe scan reads the header-only backup index and the
# count-only summary reads it again; the non-dry run adds the backup prune.
L=cross-check-dry; photo "$TMP/$L/src" "$L"; nomedia "$TMP/$L/bk"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --dry-run --quarantine "$TMP/$L/quar"
L=cross-check-real; nomedia "$TMP/$L/src"; nomedia "$TMP/$L/bk"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --quarantine "$TMP/$L/quar"

# An empty FIRST backup must not cost the match against a later one: the scan
# runs per backup, and the first pass sees only header lines.
L=cross-check-first-backup-empty
photo "$TMP/$L/src" "dup-$L" a.jpg; nomedia "$TMP/$L/bk1"
photo "$TMP/$L/bk2" "dup-$L" b.jpg
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk1" \
  --backup "$TMP/$L/bk2" --dry-run --quarantine "$TMP/$L/quar"
assert "$L: still matches the source file against the second backup" \
  "grep '\"type\":\"dup_group\"' '$TMP/$L.out' | grep -q 'bk2/b.jpg'"

# --- legacy backup self-check: report path, and the non-dry fix path ---------
L=report-backup-dupes; photo "$TMP/$L/src" "$L"; nomedia "$TMP/$L/bk"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --report-backup-dupes --quarantine "$TMP/$L/quar"
L=fix-backup-dupes; photo "$TMP/$L/src" "$L"; nomedia "$TMP/$L/bk"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --fix-backup-dupes --quarantine "$TMP/$L/quar"

echo
echo "=========================================="
echo "PASS=$PASS FAIL=$FAIL"
exit $(( FAIL > 0 ? 1 : 0 ))
