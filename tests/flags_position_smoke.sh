#!/usr/bin/env bash
# @sidetabs-flags-position: where the window flags (* current, - last,
# Z zoomed) are drawn.
#
#   name (default)  after the name: " 0 › name *", and a long name truncates
#                   the flags away
#   index           after the number, before the separator: " 0* › name",
#                   never truncated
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

THIN=$'\xee\x82\xb1'   # the separator between number and name

row() {   # row <window_index>: that window's row in the active window's sidebar
    local sb
    sb="$(T list-panes -t main -F '#{pane_id} #{@is_sidetab}' | awk '$2 == "1" { print $1; exit }')"
    T capture-pane -p -t "$sb" | grep -E "^ $1[^0-9]" | head -1
}

for pos in name index; do
    T -f /dev/null new-session -d -s main -n short -x 160 -y 40
    T set -g @sidetabs-icons off
    T set -g @sidetabs-flags-position "$pos"
    T run-shell "$PLUGIN_DIR/sidetabs.tmux"
    T new-window -t main -n a-rather-long-window-name
    T select-window -t main:0      # 0 current (*), 1 last (-)
    sleep 2

    r0="$(row 0)"; r1="$(row 1)"
    [ -n "$r0" ] && [ -n "$r1" ] || fail "$pos: rows not found"

    if [ "$pos" = "name" ]; then
        case "$r0" in " 0 $THIN short *"*) ;; *) fail "name: current row is '$r0'" ;; esac
        case "$r1" in *" -"*) fail "name: expected the long name to cut off the ' -' flag, got '$r1'" ;; esac
        pass "name: flags follow the name, and a long name cuts them off"
    else
        case "$r0" in " 0* $THIN short"*) ;; *) fail "index: current row is '$r0'" ;; esac
        case "$r0" in *"short *"*) fail "index: flag still drawn after the name: '$r0'" ;; esac
        case "$r1" in " 1- $THIN a-rather"*) ;; *) fail "index: last-window row is '$r1'" ;; esac
        pass "index: flags follow the number and survive a long name"
    fi

    T kill-server
    sleep 0.5
done

echo "ALL FLAGS POSITION SMOKE TESTS PASSED"
