#!/usr/bin/env bash
# Headless test runner for the baseline UI modules.
#
#   tests/run.sh            # run every spec
#   tests/run.sh theme      # run specs matching a substring
#
# Each spec boots the REAL config (init.lua, plugins, startup layout) in a
# headless nvim sized 220x50 -- the 80x24 headless default genuinely cannot
# fit the layout, so panels would start collapsed and the specs would test the
# wrong thing. Specs write PASS/FAIL/INFO lines to $BASELINE_TEST_OUT via
# tests/helpers.lua; this script prints them and exits non-zero on any FAIL.

set -u
cd "$(dirname "$0")/.."

filter="${1:-}"
out="$(mktemp)"
trap 'rm -f "$out"' EXIT
fails=0
ran=0

run_spec() {
  local spec="$1"
  shift
  if [ -n "$filter" ] && [[ "$spec" != *"$filter"* ]]; then
    return
  fi
  ran=$((ran + 1))
  : > "$out"
  BASELINE_TEST_OUT="$out" nvim --headless --cmd 'set lines=50 columns=220' \
    -c "luafile tests/$spec" "$@" > /dev/null 2>&1
  echo "== $spec"
  if [ -s "$out" ]; then
    cat "$out"
  else
    echo "FAIL (no results written -- spec crashed or timed out?)"
  fi
  fails=$((fails + $(grep -c '^FAIL' "$out" || true)))
  [ -s "$out" ] || fails=$((fails + 1))
  echo
}

run_spec layout_spec.lua
run_spec sidebar_spec.lua
run_spec fallback_spec.lua notes.md # the `nvim <file>` side-panel path
run_spec theme_spec.lua
run_spec overlay_spec.lua
run_spec kitty_spec.lua

if [ "$ran" -eq 0 ]; then
  echo "no specs matched '$filter'"
  exit 1
fi
if [ "$fails" -eq 0 ]; then
  echo "ALL PASS ($ran spec files)"
else
  echo "$fails FAILURE(S)"
  exit 1
fi
