#!/usr/bin/env bash
# Regression: a USR1 that interrupts a blocked frame write must not poison the
# render loop.
#
# The bug: refresh.sh USR1s every render process, and bash 3.2 installs trap
# handlers without SA_RESTART. A USR1 landing while draw_lines' printf was
# blocked on a full pty made the write fail with EINTR, and the error message
# about it was itself interrupted on its way out. bash 3.2 keeps that unsent
# message in the long-lived shell's stdio state, so every later forked child
# that exits as bash rather than exec'ing something — a function call or
# builtin in $(...), a pipeline, a process substitution — re-printed the same
# stale "line N: printf: write error: Interrupted system call" into the
# sidebar: several lines per 0.5s tick, more as further stale messages stacked
# up, forever, until a respawn.
#
# How we make the write block WITHOUT freezing the server: XOFF (C-s) sent to
# the sidebar pane makes the pty line discipline (IXON) stop output, while the
# tmux server keeps running — so render.sh keeps ticking (its build phase needs
# tmux every tick) until a printf blocks on the full output queue. Stopping the
# server instead (kill -STOP) would hang render in a tmux client call long
# before any printf, and this test would pass on broken code.
#
# FOUR signals, not "a few": on the unfixed loop each USR1 advances the blocked
# write by one step, in cycles of three — a short write, then EINTR on the
# frame write, then EINTR on the error message about it, which is what leaves
# a stale message behind. The poison then survives UNLESS a later error
# message gets out: one that does flushes the stale ones out with it and the
# loop recovers. Measured here, 3, 4, 6 and 7 signals leave it poisoned and 2,
# 5 and 8 don't. Four still poisons if a cycle ever skips the short write (two
# steps per cycle), so it doesn't hinge on how full the queue was.
#
# Detection reads the pane's raw output stream (pipe-pane), not just the
# screen: each redraw wipes whatever error lines are still on screen below the
# frame, so only the ones that happened to scroll into history would survive
# to a capture-pane.
#
# Uses -f /dev/null so ~/.tmux.conf can't autoload other copies of the plugin.
set -euo pipefail

# This test needs the sidebar writing a frame every tick to fill the pty
# queue; render.sh normally skips unchanged frames. The test server inherits
# this from our environment.
export SIDETABS_REPAINT_ALWAYS=1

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

now_ms() {
    if command -v perl >/dev/null 2>&1; then
        perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000'
    else
        echo $(( $(date +%s) * 1000 ))
    fi
}

# "pid command" of every child of $1, sampled for $2 seconds, deduplicated.
children_over() {
    local ppid="$1" secs="$2" end
    end=$(( $(now_ms) + secs * 1000 ))
    while [ "$(now_ms)" -lt "$end" ]; do
        ps -ax -o pid=,ppid=,command= 2>/dev/null \
            | awk -v p="$ppid" '$2 == p { $2 = ""; print }'
    done | sort -u
}

# Parked in a blocked frame write: across a whole second render has at most
# ONE child and no sleep. The unfixed loop blocks in printf itself (no
# children); the fixed one waits on its draw subshell (that one child). A loop
# still ticking spawns a sleep plus tmux / $(...) children every tick — and if
# the USR1s below landed there instead, in `wait`, they would only cut a sleep
# short and the test would pass on broken code.
parked_in_write() {
    local kids n
    kids="$(children_over "$1" 1)"
    n="$(printf '%s' "$kids" | grep -c . || true)"
    [ "$n" -le 1 ] || return 1
    ! printf '%s\n' "$kids" | grep -Eq '^ *[0-9]+ +sleep( |$)'
}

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
sleep 0.5                                     # let output already read by tmux land
s1="$(raw_size)"
parked=0
for i in 1 2 3 4 5 6 7 8; do                  # a few ticks fill the queue, then printf blocks
    if parked_in_write "$rp"; then parked=1; break; fi
done
s2="$(raw_size)"
[ "$s1" = "$s2" ] || fail "setup: XOFF did not stall the pane ($s1 -> $s2 bytes); nothing would block"
[ "$parked" = "1" ] \
    || fail "setup: render never parked in a blocked write (still ticking under XOFF); the USR1s would land in wait"
pass "XOFF stalled the sidebar and render is parked in a blocked write (no new children for 1s)"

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
