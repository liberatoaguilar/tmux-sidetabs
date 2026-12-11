#!/usr/bin/env bash
# An idle, visible sidebar must not rewrite the @sidetabs_sum_* cache options.
#
# Every set-option makes tmux redraw every attached client, and a full redraw
# makes terminals such as Alacritty drop the user's mouse selection (even in a
# zoomed pane). The summary used to be written back every SUMMARY_TTL_MS (2s)
# whether or not it changed. It should be written once, then again only when
# the git line or directories change.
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

sum_writes() { T show-messages | grep -c 'set-option.*@sidetabs_sum_at' || true; }

# Zero clients on the server => the ACTIVE window's sidebar counts as visible
# and ticks on the fast 0.5s loop, rebuilding (summary included) every tick.
# Start in the plugin's repo so the summary has a git line to show.
T -f /dev/null new-session -d -s main -n win0 -x 200 -y 50 -c "$PLUGIN_DIR"
T set -g message-limit 10000
T run-shell "$PLUGIN_DIR/sidetabs.tmux"
sleep 3   # first draw + first summary write settle

win="$(T display-message -p -t main '#{window_id}')"
sb="$(T list-panes -t "$win" -F '#{pane_id} #{@is_sidetab}' | awk '$2 == "1" { print $1; exit }')"
work="$(T list-panes -t "$win" -F '#{pane_id} #{@is_sidetab}' | awk '$2 != "1" { print $1; exit }')"
[ -n "$sb" ] && [ -n "$work" ] || fail "setup: missing sidebar or work pane"
[ -n "$(T show-option -t main -qv '@sidetabs_sum_git')" ] || fail "setup: no summary git line was cached"

before="$(sum_writes)"
sleep 5   # 10 visible ticks, 2 summary TTLs
[ "$(sum_writes)" -eq "$before" ] \
    || fail "idle sidebar set @sidetabs_sum_at $(( $(sum_writes) - before )) times in 5s (expected 0)"
pass "idle sidebar does not rewrite the summary cache"

T send-keys -t "$work" 'cd /' Enter
sleep 3
[ "$(sum_writes)" -gt "$before" ] || fail "changing directory did not update the summary cache"
[ "$(T show-option -t main -qv '@sidetabs_sum_dirs')" = "/" ] \
    || fail "summary dirs are '$(T show-option -t main -qv '@sidetabs_sum_dirs')', expected '/'"
pass "a real change still updates the summary cache"

echo "ALL SUMMARY CACHE SMOKE TESTS PASSED"
