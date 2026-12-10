#!/usr/bin/env bash
# Resizing the WINDOW must not change the sidebar width; dragging the sidebar
# border still must.
#
# tmux spreads a window resize across the window's panes, so a shrink can take
# the sidebar to 1 column and a grow can hand it a share of the new columns.
# sync_width.sh used to save whatever width it saw and push it to every
# window. It now tells a window resize (window_width changed) from a border
# drag (window_width unchanged) and puts the sidebar back after the former,
# without saving the width a too-narrow window clamps that restore to.
#
# Uses -f /dev/null so ~/.tmux.conf can't autoload other copies of the plugin.

set -euo pipefail

SOCKET="sidetab_test_$$"
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
T() { tmux -L "$SOCKET" "$@"; }

cleanup() { T kill-server 2>/dev/null || true; }
trap cleanup EXIT

fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }

sidebar() { T list-panes -t "$1" -F '#{pane_id} #{@is_sidetab}' | awk '$2 == "1" { print $1; exit }'; }
width()   { T display-message -p -t "$1" '#{pane_width}'; }
saved()   { T show-option -t main -qv '@sidetabs_width'; }
settle()  { sleep 1.5; }   # layout-changed hooks run in the background

T -f /dev/null new-session -d -s main -x 120 -y 30
T run-shell "$PLUGIN_DIR/sidetabs.tmux"
T new-window -t main
T select-window -t main:0
sleep 2

sb0="$(sidebar main:0)"; sb1="$(sidebar main:1)"
[ -n "$sb0" ] && [ -n "$sb1" ] || fail "setup: missing sidebars"
[ "$(width "$sb0")" = 20 ] || fail "setup: sidebar is $(width "$sb0") wide, expected 20"

for w in 60 200 30 160; do
    T resize-window -t main:0 -x "$w"; settle
    [ "$(width "$sb0")" = 20 ] || fail "window resized to $w: sidebar became $(width "$sb0") wide"
    [ "$(width "$sb1")" = 20 ] || fail "window resized to $w: other window's sidebar became $(width "$sb1") wide"
done
[ -z "$(saved)" ] || [ "$(saved)" = 20 ] || fail "window resizes saved width $(saved)"
pass "window resizes leave the sidebar at its width"

T resize-pane -t "$sb0" -x 30; settle
[ "$(saved)" = 30 ] || fail "border drag to 30 saved '$(saved)'"
[ "$(width "$sb1")" = 30 ] || fail "border drag did not reach the other window ($(width "$sb1"))"
pass "a border drag still saves and syncs"

T resize-window -t main:0 -x 100; settle
[ "$(width "$sb0")" = 30 ] || fail "resize after a drag: sidebar became $(width "$sb0") wide"
pass "a window resize keeps the dragged width"

T resize-window -t main:0 -x 25; settle
[ "$(saved)" = 30 ] || fail "a window too narrow for the sidebar saved its clamped width $(saved)"
[ "$(width "$sb1")" = 30 ] || fail "the clamped width reached the other window ($(width "$sb1"))"
T resize-window -t main:0 -x 120; settle
[ "$(width "$sb0")" = 30 ] || fail "widening after a clamp gave $(width "$sb0"), expected 30"
pass "a window too narrow for the sidebar doesn't save the clamped width"

T run-shell -t main:0 "$PLUGIN_DIR/scripts/toggle_collapse.sh"; settle
T resize-window -t main:0 -x 180; settle
[ "$(width "$sb0")" = "$(T show-option -gqv '@sidetabs-collapsed-width' | grep . || echo 5)" ] \
    || fail "collapsed sidebar became $(width "$sb0") wide after a window resize"
T run-shell -t main:0 "$PLUGIN_DIR/scripts/toggle_collapse.sh"; settle
[ "$(width "$sb0")" = 30 ] || fail "expanding after the resize gave $(width "$sb0"), expected 30"
pass "collapsed sidebars stay collapsed through a window resize"

work="$(T list-panes -t main:0 -F '#{pane_id} #{@is_sidetab}' | awk '$2 != "1" { print $1; exit }')"
T resize-pane -Z -t "$work"
T resize-window -t main:0 -x 90; settle
[ "$(T display-message -p -t main:0 '#{window_zoomed_flag}')" = 1 ] || fail "a window resize unzoomed the window"
T resize-pane -Z -t "$work"; settle
[ "$(width "$sb0")" = 30 ] || fail "after unzooming, sidebar is $(width "$sb0") wide"
pass "zoomed windows are left zoomed, and the sidebar is right after unzooming"

echo "ALL WINDOW RESIZE WIDTH SMOKE TESTS PASSED"
