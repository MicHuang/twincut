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
# and the post-run cache prune, which only non-dry runs reach. The last cases
# pin the other half of the contract: an index that cannot be read still
# fails the run, before it moves anything, visibly, and without the
# "duplicates processed" exit code; one that does not exist yet reads as empty.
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

# --exit-code-on-dupes reserves 1 for "duplicates were processed"; a scan that
# finds nothing must still exit 0 under it, which is what the abort broke.
L=self-check-dry-exit-code; nomedia "$TMP/$L/scan"
check_case "$L" --self-check "$TMP/$L/scan" --dry-run --exit-code-on-dupes
L=cross-check-real-exit-code; nomedia "$TMP/$L/src"; nomedia "$TMP/$L/bk"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --exit-code-on-dupes --quarantine "$TMP/$L/quar"

# An empty FIRST backup must not cost the match against a later one: the scan
# runs per backup, and the first pass sees only header lines.
L=cross-check-first-backup-empty
photo "$TMP/$L/src" "dup-$L" a.jpg; nomedia "$TMP/$L/bk1"
photo "$TMP/$L/bk2" "dup-$L" b.jpg
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk1" \
  --backup "$TMP/$L/bk2" --dry-run --quarantine "$TMP/$L/quar"
assert "$L: still matches the source file against the second backup" \
  "grep '\"type\":\"dup_group\"' '$TMP/$L.out' | grep -q 'bk2/b.jpg'"

# The worst shape before the fix: a real run that moves a duplicate and only
# then reaches the post-run prune of an empty backup's cache. The move must
# stand and the run must still close, reporting it.
L=cross-check-real-moves-then-prune
photo "$TMP/$L/src" "dup-$L" a.jpg; photo "$TMP/$L/bk1" "dup-$L" a-copy.jpg
nomedia "$TMP/$L/bk2"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk1" \
  --backup "$TMP/$L/bk2" --quarantine "$TMP/$L/quar"
assert "$L: moved the duplicate out of the source" "[ ! -e '$TMP/$L/src/a.jpg' ]"
assert "$L: run_end reports the move" \
  "grep '\"type\":\"run_end\"' '$TMP/$L.out' | grep -q '\"moved\":1'"

# --- legacy backup self-check: report path, and the non-dry fix path ---------
L=report-backup-dupes; photo "$TMP/$L/src" "$L"; nomedia "$TMP/$L/bk"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --report-backup-dupes --quarantine "$TMP/$L/quar"
L=fix-backup-dupes; photo "$TMP/$L/src" "$L"; nomedia "$TMP/$L/bk"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
  --fix-backup-dupes --quarantine "$TMP/$L/quar"

# --- the other half of the contract: an unreadable index still fails --------
# Only grep's "no lines selected" is tolerated. An index that exists but cannot
# be read must still end the run: not with 0, and not with 1, which
# --exit-code-on-dupes reserves for "duplicates were processed" — and the
# reader's error must reach stderr. Mode 200 (write-only) or 000 is the
# portable way to make one; root can read either anyway, so these cases cannot
# run as root.
#
# unreadable_case <label> <index> <mode> <twincut args...>
# Previews once so <index> exists and keeps a copy of it, then gives it <mode>
# for one run with --exit-code-on-dupes and restores it. The run must leave the
# index as it was: the same bytes, and not written at all, even with the same
# bytes. For that the index is backdated and its copy stamped a minute later:
# any write moves the index's mtime to now, past the copy's, whatever the
# timestamp resolution (chmod does not touch mtime; twincut never reads an
# index's). The stderr check keys on "<file>: ", the shape of a read error,
# because the run's own "Using cache: <path>" line names the same file.
unreadable_case(){
  local label="$1" idx="$2" mode="$3" rc=0; shift 3
  ( cd "$TMP/$label" && "$TW" "$@" --dry-run ) </dev/null >/dev/null 2>&1 || true
  assert "$label: preview left the index" "[ -f '$idx' ]"
  [ -f "$idx" ] || return 0   # nothing to test; the cases after still run
  cp "$idx" "$TMP/$label.idx"
  touch -t 200001010000 "$idx"; touch -t 200001010001 "$TMP/$label.idx"
  chmod "$mode" "$idx"
  ( cd "$TMP/$label" && "$TW" "$@" --exit-code-on-dupes --json-events ) \
    </dev/null >"$TMP/$label.out" 2>"$TMP/$label.err" || rc=$?
  chmod 600 "$idx"
  assert "$label: the run fails" "[ '$rc' != '0' ]"
  assert "$label: not with the duplicates-processed code" "[ '$rc' != '1' ]"
  assert "$label: the read error reaches stderr" \
    "grep -qF -- '${idx##*/}: ' '$TMP/$label.err'"
  assert "$label: left the index's bytes as they were" \
    "cmp -s '$TMP/$label.idx' '$idx'"
  assert "$label: did not write the index" \
    "[ -z \"\$(find '$idx' -newer '$TMP/$label.idx')\" ]"
}

# A missing index is not an unreadable one. --force-use-cache keeps the source
# index "in use" on a first dry run, before any exists; that run reads it as
# empty, as it always has.
L=force-use-cache-first-run
photo "$TMP/$L/src" "src-$L"; photo "$TMP/$L/bk" "bk-$L"
check_case "$L" --source "$TMP/$L/src" --backup "$TMP/$L/bk" --dry-run \
  --force-use-cache --quarantine "$TMP/$L/quar"

if [ "$(id -u)" = 0 ]; then
  echo "  skip unreadable-index cases (running as root)"
else
  L=unreadable-source-index
  photo "$TMP/$L/scan" "dup-$L" a.jpg; photo "$TMP/$L/scan" "dup-$L" b.jpg
  unreadable_case "$L" "$TMP/$L/scan/.source_hashindex.txt" 200 \
    --self-check "$TMP/$L/scan" --dry-run

  # A real run must fail before it moves anything. Read as empty, an
  # unreadable source index makes the run re-hash the source, move the
  # duplicate, and only then fail, in the post-run prune.
  L=unreadable-source-index-real-run
  photo "$TMP/$L/src" "dup-$L" a.jpg; photo "$TMP/$L/bk" "dup-$L" a-copy.jpg
  unreadable_case "$L" "$TMP/$L/src/.source_hashindex.txt" 200 \
    --source "$TMP/$L/src" --backup "$TMP/$L/bk" --quarantine "$TMP/$L/quar"
  assert "$L: moved nothing" "[ -e '$TMP/$L/src/a.jpg' ]"

  # The backup index too: a run reads it before it scans the source.
  L=unreadable-backup-index
  photo "$TMP/$L/src" "src-$L"; photo "$TMP/$L/bk" "bk-$L"
  unreadable_case "$L" "$TMP/$L/bk/.backup_hashindex.txt" 200 \
    --source "$TMP/$L/src" --backup "$TMP/$L/bk" --dry-run \
    --quarantine "$TMP/$L/quar"

  # The fix modes act one backup at a time, and the source index is read only
  # after the last backup. Every index must be read before the first fix, or
  # an unreadable later index costs an earlier backup a file.
  L=unreadable-later-backup-fix
  photo "$TMP/$L/src" "src-$L"; photo "$TMP/$L/bk2" "bk2-$L"
  photo "$TMP/$L/bk1" "dup-$L" x.jpg; photo "$TMP/$L/bk1" "dup-$L" y.jpg
  unreadable_case "$L" "$TMP/$L/bk2/.backup_hashindex.txt" 200 \
    --source "$TMP/$L/src" --backup "$TMP/$L/bk1" --backup "$TMP/$L/bk2" \
    --fix-backup-dupes --quarantine "$TMP/$L/quar"
  assert "$L: moved nothing" \
    "[ -e '$TMP/$L/bk1/x.jpg' ] && [ -e '$TMP/$L/bk1/y.jpg' ]"

  L=unreadable-source-index-backup-fix
  photo "$TMP/$L/src" "src-$L"
  photo "$TMP/$L/bk" "dup-$L" x.jpg; photo "$TMP/$L/bk" "dup-$L" y.jpg
  unreadable_case "$L" "$TMP/$L/src/.source_hashindex.txt" 200 \
    --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
    --fix-backup-dupes --fix-source-dupes --quarantine "$TMP/$L/quar"
  assert "$L: moved nothing" \
    "[ -e '$TMP/$L/bk/x.jpg' ] && [ -e '$TMP/$L/bk/y.jpg' ]"

  # Nor may the run offer to rebuild an index it cannot read. Rewriting one
  # truncates it (mode 200), and when it cannot be written either (000), the
  # failed redirect exits 1. --rebuild-cache reaches that write without a
  # terminal; accepting the interactive "Cache exists without metadata.
  # Rebuild now?" does too.
  for mode in 200 000; do
    L=unreadable-index-rebuild-$mode
    photo "$TMP/$L/src" "src-$L"; photo "$TMP/$L/bk" "bk-$L"
    unreadable_case "$L" "$TMP/$L/bk/.backup_hashindex.txt" "$mode" \
      --source "$TMP/$L/src" --backup "$TMP/$L/bk" --dry-run --rebuild-cache \
      --quarantine "$TMP/$L/quar"
  done

  # Nor write anything else first. A scan run's first writes come before the
  # scan: the --rebuild-video-meta rebuild, then the quarantine directory. The
  # preview runs --exact, so it builds no video-meta index, and the run gets a
  # quarantine path of its own; neither may exist afterwards.
  L=unreadable-index-writes-nothing
  photo "$TMP/$L/src" "src-$L"; photo "$TMP/$L/bk" "bk-$L"
  ( cd "$TMP/$L" && "$TW" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
      --exact --dry-run --quarantine "$TMP/$L/preview-quar" ) </dev/null \
    >/dev/null 2>&1 || true
  IDX="$TMP/$L/bk/.backup_hashindex.txt"
  assert "$L: preview left the index" "[ -f '$IDX' ]"
  if [ -f "$IDX" ]; then
    chmod 200 "$IDX"
    rc=0
    ( cd "$TMP/$L" && "$TW" --source "$TMP/$L/src" --backup "$TMP/$L/bk" \
        --exact --rebuild-video-meta --quarantine "$TMP/$L/quar" \
        --exit-code-on-dupes --json-events ) </dev/null \
      >"$TMP/$L.out" 2>"$TMP/$L.err" || rc=$?
    chmod 600 "$IDX"
    assert "$L: the run fails, and not with 1" "[ '$rc' != '0' ] && [ '$rc' != '1' ]"
    assert "$L: rebuilt no video-meta index" \
      "[ ! -e '$TMP/$L/src/.video_meta_index.csv' ] && [ ! -e '$TMP/$L/bk/.video_meta_index.csv' ]"
    assert "$L: created no quarantine directory" "[ ! -e '$TMP/$L/quar' ]"
  fi
fi

echo
echo "=========================================="
echo "PASS=$PASS FAIL=$FAIL"
exit $(( FAIL > 0 ? 1 : 0 ))
