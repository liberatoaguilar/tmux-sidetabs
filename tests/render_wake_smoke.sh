#!/usr/bin/env bash
# Regression: a wake that arrives before the render loop's sleep starts must
# not be lost.
#
# The bug: a USR1 landing mid-iteration — while the loop waits on a foreground
# child, e.g. the draw subshell — is held by bash until that child exits, so
# all it can do is leave WOKEN=1. interruptible_sleep then forked the sleep
# and killed it with a plain TERM. But the forked child briefly carries the
# parent's TERM trap until it execs `sleep`, and a TERM landing in that window
# is swallowed: the child execs and sleeps the full interval. For a HIDDEN
# sidebar that is HIDDEN_TICK_SECS (5s) of showing stale state, e.g. right
# after a window switch.
#
# Making it deterministic: XOFF (C-s) on the hidden sidebar's pane stops its
# output while the server keeps running, and a few USR1s make it redraw until
# its draw blocks on the full output queue. While it is parked there we rename
# a window and signal it again (held ⇒ WOKEN=1), then XON. The draw finishes
# with the OLD name, so the new one can only appear after the next rebuild:
# promptly if the held wake is honoured, ~5s later if it is lost.
# Repeated over several rounds, because whether the TERM is swallowed is
# itself a race.
#
# Uses -f /dev/null so ~/.tmux.conf can't autoload other copies of the plugin,
# and points the flag/note stores at temp files so the rename can't touch the
# real ones.
set -euo pipefail

# This test needs the sidebar writing a frame every tick to fill the pty
# queue; render.sh normally skips unchanged frames. The test server inherits
# this from our environment.
export SIDETABS_REPAINT_ALWAYS=1

SOCKET="sidetab_test_$$"
PLUGIN_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMPBASE="${TMPDIR:-/tmp}/sidetab_wake_$$"

cleanup() {
    tmux -L "$SOCKET" kill-server 2>/dev/null || true
    rm -rf "$TMPBASE".*
}
trap cleanup EXIT

fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }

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

# Parked in a blocked draw: across a whole second the loop has exactly ONE
# child, and it is the draw subshell (a bash running render.sh), not a sleep.
# A loop that is still ticking spawns tmux / sleep / $(...) children instead.
parked_in_draw() {
    local kids
    kids="$(children_over "$1" 1)"
    [ "$(printf '%s\n' "$kids" | grep -c .)" = "1" ] || return 1
    printf '%s\n' "$kids" | grep -q 'render\.sh'
}

# --- Setup: detached server, plugin, 8 windows; we watch a HIDDEN sidebar ----
# Zero clients => only the active window's sidebar ticks fast; win0's sidebar
# is hidden and sleeps HIDDEN_TICK_SECS between rebuilds.
tmux -f /dev/null -L "$SOCKET" new-session -d -s main -n win0 -x 200 -y 50
tmux -L "$SOCKET" run-shell "$PLUGIN_DIR/sidetabs.tmux"
tmux -L "$SOCKET" set-option -g @sidetabs-flag-store "$TMPBASE.flags.tsv"
tmux -L "$SOCKET" set-option -g @sidetabs-note-store "$TMPBASE.notes.tsv"
sleep 0.5
for i in 1 2 3 4 5 6 7; do
    tmux -L "$SOCKET" new-window -t main -n "win$i"
done
sleep 1.5

w0="$(tmux -L "$SOCKET" list-windows -t main -F '#{window_id} #{window_name}' \
        | awk '$2 == "win0" { print $1 }')"
w1="$(tmux -L "$SOCKET" list-windows -t main -F '#{window_id} #{window_name}' \
        | awk '$2 == "win1" { print $1 }')"
[ -n "$w0" ] && [ -n "$w1" ] || fail "setup: windows win0/win1 not found"
[ "$(tmux -L "$SOCKET" display-message -p -t "$w0" '#{window_active}')" = "0" ] \
    || fail "setup: win0 should be a hidden (non-active) window"
sb="$(tmux -L "$SOCKET" list-panes -t "$w0" -F '#{pane_id} #{@is_sidetab}' \
        | awk '$2 == "1" { print $1; exit }')"
[ -n "$sb" ] || fail "setup: no sidetab in win0"
rp="$(tmux -L "$SOCKET" show-option -p -t "$sb" -qv '@sidetabs_render_pid')"
[ -n "$rp" ] && kill -0 "$rp" 2>/dev/null || fail "setup: render pid '$rp' not alive"
tty="$(tmux -L "$SOCKET" display-message -p -t "$sb" '#{pane_tty}')"
if ! stty -a < "$tty" 2>/dev/null | tr ' ' '\n' | grep -qx 'ixon'; then
    stty ixon < "$tty" || fail "setup: could not enable ixon on $tty"
fi
pass "setup: hidden sidebar $sb (win0), render pid $rp"

# --- Rounds: park, change + held wake, XON, time the new name ---------------
# The lost wake is a race (does the TERM land before the forked child execs?),
# and on the unfixed loop it was lost in roughly two rounds out of three here,
# so one round could pass by luck. Any round over the limit fails.
ROUNDS=5
for r in $(seq 1 "$ROUNDS"); do
    name="WAKE$r"

    tmux -L "$SOCKET" send-keys -t "$sb" C-s  # XOFF: pty stops draining output
    parked=0
    for i in 1 2 3 4 5 6 7 8 9 10; do
        kill -USR1 "$rp" 2>/dev/null || true  # redraw -> another frame into the queue
        sleep 0.3
        if parked_in_draw "$rp"; then parked=1; break; fi
    done
    [ "$parked" = "1" ] || fail "round $r: hidden sidebar never parked in a blocked draw"

    # The change it must pick up, and the wake for it. Both land while the loop
    # is waiting on the draw, so the wake is held => WOKEN=1 when the draw
    # ends. (The rename's own refresh hook sends one too; the explicit one
    # doesn't depend on the debounce.)
    tmux -L "$SOCKET" rename-window -t "$w1" "$name"
    sleep 0.3
    kill -USR1 "$rp" 2>/dev/null || true
    sleep 0.3
    if tmux -L "$SOCKET" capture-pane -p -t "$sb" | grep -q "$name"; then
        fail "round $r: $name already on screen while the sidebar is stalled"
    fi

    t0="$(now_ms)"
    tmux -L "$SOCKET" send-keys -t "$sb" C-q  # XON: the draw completes
    seen=""
    while [ $(( $(now_ms) - t0 )) -lt 4000 ]; do
        if tmux -L "$SOCKET" capture-pane -p -t "$sb" | grep -q "$name"; then
            seen=$(( $(now_ms) - t0 )); break
        fi
        sleep 0.1
    done
    [ -n "$seen" ] \
        || fail "round $r: hidden sidebar still stale 4s after XON — the held wake was lost (it slept the full hidden tick)"
    [ "$seen" -le 1500 ] \
        || fail "round $r: hidden sidebar took ${seen}ms to show $name after XON (> 1500ms) — the held wake was lost"
    pass "round $r: held wake honoured, $name on the hidden sidebar ${seen}ms after XON (parked after $i wake(s))"
done

kill -0 "$rp" 2>/dev/null || fail "render process $rp died"
pass "render process $rp still alive"

echo "ALL RENDER WAKE SMOKE TESTS PASSED"
