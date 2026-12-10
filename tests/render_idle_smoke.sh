#!/usr/bin/env bash
# An idle, visible sidebar must not write to its pane, and in mouse mode must
# not rewrite its rowmap option.
#
# Rewriting identical frames every tick makes terminals such as Alacritty drop
# a mouse selection on those rows, and every set-option redraws every attached
# client, which drops it anywhere. After the first draw a sidebar with nothing
# changing should be silent; a real change (a rename) must still repaint.
# Since an unchanged frame is never repainted, keys typed into the sidebar
# must not echo either, mouse mode or not.
#
# Uses -f /dev/null so ~/.tmux.conf can't autoload other copies of the plugin.

set -euo pipefail

SOCKET="sidetab_test_$$"
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RAW="${TMPDIR:-/tmp}/sidetab_idle_raw_$$"
T() { tmux -L "$SOCKET" "$@"; }

cleanup() {
    T kill-server 2>/dev/null || true
    rm -f "$RAW"
}
trap cleanup EXIT

fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }

raw_size() { wc -c < "$RAW" | tr -d ' '; }
rowmap_writes() { T show-messages | grep -c 'set-option.*@sidetabs_rowmap' || true; }

# One round per mode. Zero clients on the server => the ACTIVE window's sidebar
# counts as visible and ticks on the fast 0.5s loop.
for mode in off on; do
    T -f /dev/null new-session -d -s main -n win0 -x 200 -y 50
    T set -g message-limit 10000
    T set -g @sidetabs-mouse "$mode"
    T run-shell "$PLUGIN_DIR/sidetabs.tmux"
    sleep 3   # first draw settles

    win="$(T display-message -p -t main '#{window_id}')"
    sb="$(T list-panes -t "$win" -F '#{pane_id} #{@is_sidetab}' | awk '$2 == "1" { print $1; exit }')"
    [ -n "$sb" ] || fail "mouse $mode: setup: no sidetab in the active window"

    : > "$RAW"
    T pipe-pane -t "$sb" "cat >> '$RAW'"
    writes_before="$(rowmap_writes)"
    sleep 4   # 8 visible ticks

    [ "$(raw_size)" -eq 0 ] || fail "mouse $mode: idle sidebar wrote $(raw_size) bytes in 4s (expected none)"
    pass "mouse $mode: idle sidebar does not repaint"

    [ "$(rowmap_writes)" -eq "$writes_before" ] \
        || fail "mouse $mode: idle sidebar set @sidetabs_rowmap $(( $(rowmap_writes) - writes_before )) times in 4s"
    pass "mouse $mode: idle sidebar does not rewrite its rowmap"

    T send-keys -t "$sb" -l 'zqzq'
    sleep 1
    ! T capture-pane -p -t "$sb" | grep -q 'zqzq' || fail "mouse $mode: keys typed into the sidebar were echoed"
    pass "mouse $mode: keys typed into the sidebar do not echo"

    T rename-window -t "$win" renamed-now
    sleep 1.5
    [ "$(raw_size)" -gt 0 ] || fail "mouse $mode: rename did not repaint the sidebar"
    T capture-pane -p -t "$sb" | grep -q 'renamed-now' || fail "mouse $mode: repainted sidebar does not show the new name"
    pass "mouse $mode: a real change still repaints"

    T kill-server
    sleep 0.5
done

echo "ALL RENDER IDLE SMOKE TESTS PASSED"
