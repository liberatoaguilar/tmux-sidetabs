#!/usr/bin/env bash
# @sidetabs-search-focus: where a prefix + / pick lands.
#
#   sidebar (default)  the target window's sidebar, as before
#   pane               the content pane the window last had active, even when
#                      the window was left with its sidebar focused
#
# Drives search.sh through its SIDETABS_SEARCH_PICK test hook, so fzf is not
# needed. Uses -f /dev/null so ~/.tmux.conf can't autoload other copies of the
# plugin.

set -euo pipefail

SOCKET="sidetab_test_$$"
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
T() { tmux -L "$SOCKET" "$@"; }

cleanup() { T kill-server 2>/dev/null || true; }
trap cleanup EXIT

fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }

pick() {   # pick <window_id>: what selecting it in the search popup does
    TMUX="$(T display-message -p '#{socket_path},#{pid},0')" \
        SIDETABS_SEARCH_PICK="$1" bash "$PLUGIN_DIR/scripts/search.sh" "$(T display-message -p -t main '#{session_id}')"
}
focused() { T display-message -p -t main '#{window_id} #{pane_id}'; }

T -f /dev/null new-session -d -s main -x 160 -y 40
T run-shell "$PLUGIN_DIR/sidetabs.tmux"
T new-window -t main
sleep 2

w0="$(T display-message -p -t main:0 '#{window_id}')"
sb0="$(T list-panes -t "$w0" -F '#{pane_id} #{@is_sidetab}' | awk '$2 == "1" { print $1; exit }')"
[ -n "$sb0" ] || fail "setup: no sidebar in window 0"

# Window 0 gets two content panes; the right one was the last content pane
# active, then the sidebar took focus. So "last active" is not "leftmost".
T split-window -h -t "$w0"
sleep 1
left="$(T list-panes -t "$w0" -F '#{pane_id} #{@is_sidetab} #{pane_left}' | awk '$2 != "1"' | sort -k3 -n | awk 'NR==1 { print $1 }')"
right="$(T list-panes -t "$w0" -F '#{pane_id} #{@is_sidetab} #{pane_left}' | awk '$2 != "1"' | sort -k3 -n | awk 'NR==2 { print $1 }')"
[ -n "$left" ] && [ -n "$right" ] || fail "setup: expected two content panes in window 0"

leave_w0_from_sidebar() {
    T select-window -t "$w0"
    T select-pane -t "$right"
    T select-pane -t "$sb0"
    T select-window -t main:1
}

leave_w0_from_sidebar
pick "$w0"
[ "$(focused)" = "$w0 $sb0" ] || fail "default: pick landed on '$(focused)', expected the sidebar $sb0"
pass "default: a pick lands in the sidebar"

T set -g @sidetabs-search-focus pane
leave_w0_from_sidebar
pick "$w0"
[ "$(focused)" = "$w0 $right" ] || fail "pane: pick landed on '$(focused)', expected the last active pane $right"
pass "pane: a pick lands on the last active content pane, not the leftmost"

T select-window -t "$w0"; T select-pane -t "$left"; T select-window -t main:1
pick "$w0"
[ "$(focused)" = "$w0 $left" ] || fail "pane: pick landed on '$(focused)', expected the active pane $left"
pass "pane: a window left on a content pane keeps it"

echo "ALL SEARCH FOCUS SMOKE TESTS PASSED"
