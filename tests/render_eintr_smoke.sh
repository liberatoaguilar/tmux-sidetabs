#!/usr/bin/env bash
# Regression: a USR1 that interrupts a blocked frame write must not poison the
# render loop.
#
# The bug: refresh.sh USR1s every render process, and bash 3.2 installs trap
# handlers without SA_RESTART. A USR1 landing while draw_lines' printf was
# blocked on a full pty made the write fail with EINTR, and the error message
# about it was itself interrupted on its way out. bash 3.2 keeps that unsent
# message in the long-lived shell's stdio state, so EVERY later builtin $(...)
# child (function calls, $(echo), …) re-printed the same stale
# "line N: printf: write error: Interrupted system call" into the sidebar —
# ~20 lines per 0.5s tick, forever, until a respawn.
#
# How we make the write block WITHOUT freezing the server: XOFF (C-s) sent to
# the sidebar pane makes the pty line discipline (IXON) stop output, while the
# tmux server keeps running — so render.sh keeps ticking (its build phase needs
# tmux every tick) until a printf blocks on the full output queue. Stopping the
# server instead (kill -STOP) would hang render in a tmux client call long
# before any printf, and this test would pass on broken code.
#
# FOUR signals, not "a few": on the unfixed loop each USR1 advances a blocked
# write by one step (a short write, then EINTR on the frame, then EINTR on the
# error message about it), and the poison only survives if the LAST signal
# lands on the error message — an error message that does get out flushes the
# stale ones with it. Four lands there whether the first blocked write had
# already copied some bytes (3 steps per poison) or not (2 steps per poison).
#
# Detection reads the pane's raw output stream (pipe-pane), not just the
# screen: each redraw wipes whatever error lines are still on screen below the
# frame, so only the ones that happened to scroll into history would survive
# to a capture-pane.
#
# Uses -f /dev/null so ~/.tmux.conf can't autoload other copies of the plugin.
set -euo pipefail

SOCKET="sidetab_test_$$"
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
RAW="${TMPDIR:-/tmp}/sidetab_eintr_raw_$$"

cleanup() {
    tmux -L "$SOCKET" kill-server 2>/dev/null || true
    rm -f "$RAW"
}
trap cleanup EXIT

fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }

raw_size()   { wc -c < "$RAW" | tr -d ' '; }
raw_errors() { LC_ALL=C grep -a -c 'write error' "$RAW" || true; }

# --- Setup: detached server, plugin, several windows (bigger frames) ---------
# Zero clients on the server => the ACTIVE window's sidebar counts as visible
# and ticks on the fast 0.5s loop (is_visible), which is the one we stall.
tmux -f /dev/null -L "$SOCKET" new-session -d -s main -n win0 -x 200 -y 50
tmux -L "$SOCKET" run-shell "$PLUGIN_DIR/sidetabs.tmux"
sleep 0.5
for i in 1 2 3 4 5 6 7; do
    tmux -L "$SOCKET" new-window -t main -n "win$i"
done
sleep 1

win="$(tmux -L "$SOCKET" display-message -p -t main '#{window_id}')"
sb="$(tmux -L "$SOCKET" list-panes -t "$win" -F '#{pane_id} #{@is_sidetab}' \
        | awk '$2 == "1" { print $1; exit }')"
[ -n "$sb" ] || fail "setup: no sidetab in the active window"
rp="$(tmux -L "$SOCKET" show-option -p -t "$sb" -qv '@sidetabs_render_pid')"
[ -n "$rp" ] && kill -0 "$rp" 2>/dev/null || fail "setup: render pid '$rp' not alive"
tty="$(tmux -L "$SOCKET" display-message -p -t "$sb" '#{pane_tty}')"
[ -n "$tty" ] || fail "setup: no pane tty for $sb"

# XOFF only stops output if the pane's tty has IXON. tmux's default termios
# has it; make sure rather than silently testing nothing.
if ! stty -a < "$tty" 2>/dev/null | tr ' ' '\n' | grep -qx 'ixon'; then
    stty ixon < "$tty" || fail "setup: could not enable ixon on $tty"
fi

: > "$RAW"
tmux -L "$SOCKET" pipe-pane -t "$sb" "cat >> '$RAW'"
sleep 1
[ "$(raw_size)" -gt 0 ] || fail "setup: pipe-pane captured nothing from a ticking sidebar"
pass "setup: sidebar $sb, render pid $rp, tty $tty (ixon on), output piped"

# --- Stall the sidebar's output, then signal render while its write blocks ---
tmux -L "$SOCKET" send-keys -t "$sb" C-s      # XOFF: pty stops draining output
sleep 1
s1="$(raw_size)"
sleep 2                                       # >= 6 ticks in all: queue fills, printf blocks
s2="$(raw_size)"
[ "$s1" = "$s2" ] || fail "setup: XOFF did not stall the pane ($s1 -> $s2 bytes); nothing would block"
pass "XOFF stalled the sidebar's output"

for i in 1 2 3 4; do
    kill -USR1 "$rp" 2>/dev/null || true      # what refresh.sh does on every hook
    sleep 0.3
done
tmux -L "$SOCKET" send-keys -t "$sb" C-q      # XON: output resumes
sleep 3                                       # several ticks after the stall

# --- Assertions --------------------------------------------------------------
kill -0 "$rp" 2>/dev/null || fail "render process $rp died after the stalled write"
pass "render process $rp survived the stalled write + USR1"

# Poison check on its own: errors still ARRIVING after the stall is over.
mark="$(raw_size)"
sleep 2
late="$(tail -c +"$((mark + 1))" "$RAW" | LC_ALL=C grep -a -c 'write error' || true)"
[ "$late" = "0" ] \
    || fail "render loop is poisoned: $late 'write error' line(s) in the 2s after the stall"
pass "no 'write error' still arriving after the stall"

n="$(raw_errors)"
if [ "$n" != "0" ]; then
    LC_ALL=C grep -a -o '[^[:cntrl:]]*write error[^[:cntrl:]]*' "$RAW" | head -3
    fail "sidebar received $n 'write error' line(s) from the interrupted write"
fi
pass "no 'write error' anywhere in the sidebar's output stream"

# -S - includes history; -J rejoins error lines the 20-column pane wrapped.
hist="$(tmux -L "$SOCKET" capture-pane -p -J -S - -t "$sb")"
if printf '%s\n' "$hist" | grep -q 'write error'; then
    fail "sidebar screen/history shows 'write error'"
fi
pass "no 'write error' on the sidebar's screen or in its history"

# A window created now must show up: proves the loop still draws fresh frames,
# not that an old frame merely survived on screen. -d keeps the watched window
# active (and its sidebar on the fast tick).
tmux -L "$SOCKET" new-window -d -t main -n FRESHWIN
sleep 1.5
screen="$(tmux -L "$SOCKET" capture-pane -p -t "$sb")"
printf '%s\n' "$screen" | grep -q 'main' || fail "no session header in the sidebar after the stall"
printf '%s\n' "$screen" | grep -q 'FRESHWIN' \
    || fail "sidebar did not draw a fresh frame after the stall (FRESHWIN missing)"
pass "sidebar draws fresh frames after the stall (header + FRESHWIN present)"

echo "ALL RENDER EINTR SMOKE TESTS PASSED"
