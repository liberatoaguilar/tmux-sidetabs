#!/usr/bin/env bash
# Long-lived render loop. Runs inside the sidetab pane.
#
# Visibility-gated: only a sidebar someone can SEE (a client is viewing its
# window — or, with zero clients on the whole server, its window is the active
# one, mirroring timer_focus.sh's detached-server rule) rebuilds on the fast
# 0.5s tick. Hidden sidebars block on a long sleep and rebuild only when
# refresh.sh signals USR1 (window switches, renames, bells, attach, …), so an
# idle server does no per-hidden-pane work. All rendered state is recomputed
# from tmux options at build time, so a sidebar waking after minutes is
# instantly correct (timers included).
#
# The draw is flicker-free: it homes the cursor and overwrites each line with a
# clear-to-EOL, then clears below — no full-screen wipe. Reprinting identical
# content is therefore invisible, which also lets us recover transparently when
# tmux repaints the pane (e.g. right after the pane is created or resized).
#
# Layout (expanded):
#   [ session-name ‹cap› ]          header pill (like status-left)
#   ────────────────────            rule
#   ` N ‹thin› name flags … ‹cap›`  one full-width pill per window
#   <summary lines>                 under the ACTIVE window only
# State colors (nord by default): bell = red, flag = user preset, active = teal, activity = yellow text, idle = grey. Precedence: bell > flag > active > activity. Only the number is bold.

# LINES below is our frame buffer, but bash 5 ships checkwinsize ON and
# rewrites LINES (element 0) with the pane height after every external command,
# so the header row became e.g. "51" on Linux. bash 3.2 has the option off by
# default; turning it off here makes both behave the same.
shopt -u checkwinsize 2>/dev/null || true

CURRENT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
source "$CURRENT_DIR/variables.sh"
source "$CURRENT_DIR/helpers.sh"
source "$CURRENT_DIR/icons.sh"

MY_PANE_ID="$TMUX_PANE"

# Determine which session's windows to list from our OWN pane. Passing the id
# as a command argument is unreliable: tmux's command parser strips quoting and
# then sh expands tokens like `$0`, corrupting it. Querying the pane is robust.
SESSION_ID="$(tmux display-message -p -t "$MY_PANE_ID" '#{session_id}' 2>/dev/null)"
[ -z "$SESSION_ID" ] && SESSION_ID="$1"

# Fully-qualified target for format reads. A bare pane target lets tmux pick
# the session context by best-match, which for a window linked into grouped
# sessions can be a DIFFERENT session than SESSION_ID — session-scoped options
# (@sidetabs_collapsed, summary cache) and #{window_active} would then come
# from the wrong session. Qualifying with session:window.pane pins the context
# to the same session everything else in this script uses.
MY_WINDOW_ID="$(tmux display-message -p -t "$MY_PANE_ID" '#{window_id}' 2>/dev/null)"
if [ -n "$MY_WINDOW_ID" ]; then
    MY_TARGET="${SESSION_ID}:${MY_WINDOW_ID}.${MY_PANE_ID}"
else
    MY_TARGET="$MY_PANE_ID"
fi

# USR1 = "state changed, redraw now". The trap marks the wake AND kills the
# in-flight sleep so a signal landing between the visibility check and `wait`
# can't be swallowed by the no-op-trap race (`wait` would block the full
# interval with the signal already consumed). The kill is KILL, not the default
# TERM: for a moment after the fork the sleep child is still a copy of this
# shell, carrying our TERM trap until it execs `sleep`, and a TERM landing in
# that moment is swallowed — the child then sleeps the full interval. KILL
# can't be caught. (bash reports a background job that dies of KILL — "Killed:
# 9" — which is one reason stderr goes to /dev/null once setup is done; TERM
# deaths it keeps quiet about.) Known microscopic hazard: between `wait`
# reaping the child and SLEEP_PID being cleared, the trap could signal a reused
# PID — and that signal is now a KILL the victim can't catch or ignore, where
# it used to be a TERM. Accepted for the same reasons as before: bash 3.2
# offers no atomic alternative (no sub-second read -t for a self-pipe), and the
# window is a single statement wide.
WOKEN=0
SLEEP_PID=""
trap 'WOKEN=1; [ -n "$SLEEP_PID" ] && kill -KILL "$SLEEP_PID" 2>/dev/null' USR1

set_pane_option "$MY_PANE_ID" "$RENDER_PID_OPTION" "$$"

# Click-to-select (self-mouse): when @sidetabs-mouse is on, THIS pane enables its
# own mouse reporting and reads its own clicks — no global tmux `mouse` needed.
# tmux forwards mouse events to the focused pane's app that requested them, so
# clicks only register while this sidebar pane is focused (the workflow: C-h into
# the sidebar, then click a row). Clicks-only modes (1000 + SGR 1006); no
# 1002/1003 motion tracking, so no motion spam.
MOUSE_ON="$(get_tmux_option '@sidetabs-mouse' "$DEFAULT_MOUSE")"
MOUSE_READER_PID=""
# Keys typed into the sidebar must never echo, mouse mode or not: an unchanged
# frame is not repainted (main loop), so stray input would stay on screen.
SAVED_STTY="$(stty -g 2>/dev/null || true)"
stty -echo 2>/dev/null || true
if [ "$MOUSE_ON" = "on" ]; then
    stty -icanon min 1 time 0 2>/dev/null || true
    # From a subshell, like every terminal write this long-lived shell makes:
    # see the frame draw in the main loop for why the parent never writes.
    ( printf '\033[?1000h\033[?1006h' ) 2>/dev/null
    # The background mouse_reader (started before the main loop) consumes clicks;
    # the main loop is free to redraw on a timer. They must be separate: bash 3.2
    # has no sub-second read -t, and a blocking read ignores USR1 — so a single
    # read-driven loop can't also redraw on the 0.5s tick / refresh events.
fi

# Hide cursor; restore cursor + mouse + tty on exit. The hide goes out from a
# subshell for the same reason as the frame draw (main loop). The cleanup
# writes stay in the parent: it is exiting, so a failed write there has no
# later command substitutions left to poison.
( printf '\033[?25l' ) 2>/dev/null
cleanup() {
    printf '\033[?25h'
    [ "$MOUSE_ON" = "on" ] && printf '\033[?1000l\033[?1006l'
    [ -n "$SAVED_STTY" ] && stty "$SAVED_STTY" 2>/dev/null
    [ -n "$MOUSE_READER_PID" ] && kill "$MOUSE_READER_PID" 2>/dev/null
    [ -n "$SLEEP_PID" ] && kill "$SLEEP_PID" 2>/dev/null
}
trap 'cleanup; exit 0' EXIT INT TERM

# --- Theme -----------------------------------------------------------------
ESC="$(printf '\033')"
ARROW="$(printf '\xee\x82\xb0')"   # U+E0B0 powerline right cap (solid)
THIN="$(printf '\xee\x82\xb1')"    # U+E0B1 powerline right separator (thin)
RULE="$(printf '\xe2\x94\x80')"    # U+2500 box-drawing horizontal
GIT_ICON="$(printf '\xee\x82\xa0')"  # U+E0A0 powerline branch
DIR_ICON="$(printf '\xef\x81\xbb')"  # U+F07B folder
TIMER_RUN_ICON="$(printf '\xef\x81\x8b')"    # U+F04B nerd-font play
TIMER_PAUSE_ICON="$(printf '\xef\x81\x8c')"  # U+F04C nerd-font pause
TIMER_HOLD_ICON="$(printf '\xef\x89\x92')"   # U+F252 nerd-font hourglass-half (auto-held)
NOTE_ICON="$(get_tmux_option '@sidetabs-note-icon' "$DEFAULT_NOTE_ICON")"  # U+F249 sticky-note
AGENT_DONE_ICON="$(printf '\xef\x80\x8c')"   # U+F00C nerd-font check (agent finished)
# Braille spinner frames for the "working" state. No timer and no extra wakeups:
# the frame is a pure function of the WALL CLOCK, sampled when a row that needs
# it is built, so a visible sidebar animates on its existing 0.5s redraw and a
# HIDDEN one simply freezes mid-spin (nobody is looking, and animating it would
# defeat the whole visibility gate).
#
# Wall clock rather than a per-process loop counter because one render.sh runs
# per window, each ticking on its own schedule: with a counter, the SAME logical
# row showed a different frame in every sidebar, so switching into a working
# window made its spinner jump instead of continue. Fixed 4 frames, 1 display
# column each.
# "flipdots": top-row dots / bottom-row dots (U+281B / U+2836), a 1s blink at
# the 0.5s tick. Chosen over the classic 10-frame rotation, which crawls at
# this cadence (5s/rev) — more frames = slower, since frames only advance on
# the tick that already exists.
SPIN_FRAMES=("$(printf '\xe2\xa0\x9b')" "$(printf '\xe2\xa0\xb6')")
SPIN_N="${#SPIN_FRAMES[@]}"
SPIN_MS=500   # ms per frame; matches the visible tick, so no frame is skipped
# Display width of the note icon, measured ONCE at startup (emit_row runs ~N
# times per tick, so no forks in there). Unlike every other glyph here,
# @sidetabs-note-icon is documented as "any string" — hardcoding its width
# under-reserves columns for anything but a single glyph and the row's cap +
# arrow wrap onto the next screen line. ${#…} can't be used directly either: it
# counts BYTES outside a UTF-8 locale, so the default 3-byte glyph would claim 3
# columns. Deleting UTF-8 continuation bytes (0x80-0xbf) leaves exactly one byte
# per codepoint in ANY locale. Codepoints, not columns: a double-width icon
# (emoji) still under-counts — that is the documented cost of choosing one.
NOTE_ICON_W=0
if [ -n "$NOTE_ICON" ]; then
    NOTE_ICON_W="$(printf '%s' "$NOTE_ICON" | LC_ALL=C tr -d '\200-\277' | LC_ALL=C wc -c | tr -d ' ')"
    case "$NOTE_ICON_W" in ''|*[!0-9]*|0) NOTE_ICON_W=1 ;; esac
fi
TAB="$(printf '\t')"
US=$'\x1f'   # field separator for multi-value option reads (never in content)
BOLD="${ESC}[1m"; NOBOLD="${ESC}[22m"; RESET="${ESC}[0m"
hex_rgb() { local h="${1#\#}"; printf '%d;%d;%d' "0x${h:0:2}" "0x${h:2:2}" "0x${h:4:2}"; }

active_bg="$(get_tmux_option '@sidetabs-active-bg' '#88c0d0')"
active_fg="$(get_tmux_option '@sidetabs-active-fg' '#2e3440')"
idle_bg="$(get_tmux_option '@sidetabs-idle-bg' '#4c566a')"
idle_fg="$(get_tmux_option '@sidetabs-fg' '#d8dee9')"
bell_bg="$(get_tmux_option '@sidetabs-bell-bg' '#bf616a')"
bell_fg="$(get_tmux_option '@sidetabs-bell-fg' '#eceff4')"
activity_fg="$(get_tmux_option '@sidetabs-activity-fg' '#ebcb8b')"
rule_fg="$(get_tmux_option '@sidetabs-rule-fg' '#616e88')"
header_bg="$(get_tmux_option '@sidetabs-header-bg' '#5e81ac')"
header_fg="$(get_tmux_option '@sidetabs-header-fg' '#2e3440')"
summary_fg="$(get_tmux_option '@sidetabs-summary-fg' '#81a1c1')"
summary_on="$(get_tmux_option '@sidetabs-summary' 'on')"
icons_on="$(get_tmux_option '@sidetabs-icons' "$DEFAULT_ICONS")"
flag_fg="$(get_tmux_option '@sidetabs-flag-fg' '#2e3440')"
flag_colors="$(get_tmux_option '@sidetabs-flag-colors' "$DEFAULT_FLAG_COLORS")"
agent_done_fg="$(get_tmux_option '@sidetabs-agent-done-fg' "$DEFAULT_AGENT_DONE_FG")"

# Agent aggregate fields for the list-windows formats, with the master switch
# folded IN rather than read into a shell variable: the switch is a runtime
# toggle, so a value cached at startup would need a fork per tick to stay fresh,
# while tmux evaluates this for free inside the interpolation the loop already
# runs. Reads have to be gated as well as writes — gating only agent_status.sh
# meant flipping the switch off FROZE whatever row was showing (a bell-red
# "attention" pill with no way left to clear it) instead of switching it off.
# Unset reads as "on": only the literal "off" hides anything.
AGENT_FMT="#{?#{==:#{${AGENT_STATUS_OPTION}},off},-,#{?${AGENT_OPTION},#{${AGENT_OPTION}},-}}"
AGENT_SINCE_FMT="#{?#{==:#{${AGENT_STATUS_OPTION}},off},0,#{?${AGENT_SINCE_OPTION},#{${AGENT_SINCE_OPTION}},0}}"

# A segment paints bg+fg (no bold); its cap paints the segment's bg as fg over a
# default bg so the trailing arrow "points" out of the colored block.
seg_sgr() { printf '%s[48;2;%s;38;2;%sm' "$ESC" "$(hex_rgb "$1")" "$(hex_rgb "$2")"; }
cap_sgr() { printf '%s[49;38;2;%sm' "$ESC" "$(hex_rgb "$1")"; }

SEG_ACTIVE="$(seg_sgr "$active_bg" "$active_fg")"; CAP_ACTIVE="$(cap_sgr "$active_bg")"
SEG_IDLE="$(seg_sgr "$idle_bg" "$idle_fg")";       CAP_IDLE="$(cap_sgr "$idle_bg")"
SEG_BELL="$(seg_sgr "$bell_bg" "$bell_fg")";       CAP_BELL="$(cap_sgr "$bell_bg")"
SEG_ACT="$(seg_sgr "$idle_bg" "$activity_fg")";    CAP_ACT="$(cap_sgr "$idle_bg")"
SEG_HDR="$(seg_sgr "$header_bg" "$header_fg")";    CAP_HDR="$(cap_sgr "$header_bg")"
RULE_SGR="${ESC}[49;38;2;$(hex_rgb "$rule_fg")m"
SUMMARY_SGR="${ESC}[49;38;2;$(hex_rgb "$summary_fg")m"

# Agent status glyphs ride INSIDE a colored pill, so they may only touch the
# foreground (38;…) — a bg-resetting SGR like SUMMARY_SGR would punch a hole in
# the row. Re-emitting the row's own `seg` afterwards restores fg AND bg in one
# escape, so the pill closes cleanly whatever color it happens to be.
SPIN_FG="${ESC}[38;2;$(hex_rgb "$summary_fg")m"        # dim, same hue as the summary lines
AGENT_DONE_FG="${ESC}[38;2;$(hex_rgb "$agent_done_fg")m"

# Flag pill colors: 1-based indexed arrays (bash 3.2 — no assoc arrays); the
# index matches the @sidetabs_flag window option directly, no translation.
SEG_FLAG=(); CAP_FLAG=(); FLAG_N=0
for _c in $flag_colors; do
    FLAG_N=$((FLAG_N + 1))
    SEG_FLAG[$FLAG_N]="$(seg_sgr "$_c" "$flag_fg")"
    CAP_FLAG[$FLAG_N]="$(cap_sgr "$_c")"
done

# The emit_* helpers set the global ROW instead of printing: build_lines runs
# them ~2N times per tick, and a $(...) capture is a fork each — printf -v
# keeps the whole row construction fork-free (bash 3.1+).

# A full-width header pill (bold) for the session name. Sets ROW.
#
# emit_header <label> <width> [sflag]
#   sflag = the session's @sidetabs_sflag (a 1-based palette index) or 0/empty.
#           When it names a real palette slot the pill takes that colour, with
#           @sidetabs-flag-fg as the text — the same SEG_FLAG/CAP_FLAG pair a
#           flagged window row uses, so a session and a window flagged the same
#           slot look the same. Otherwise the pill keeps @sidetabs-header-bg /
#           -fg exactly as before, so an uncoloured session is untouched.
#
# The colour is looked up in the arrays built once at startup rather than mixed
# per call: emit_header runs every tick, and hex_rgb + seg_sgr are two forks.
emit_header() {
    local label="$1" width="$2" sflag="${3:-0}" avail used pad spaces seg cap
    # Unset reads as empty and a hand-set option can hold anything; either way
    # an unusable value means "no session colour", never a crash under set -e.
    case "$sflag" in ''|*[!0-9]*) sflag=0 ;; esac
    seg="$SEG_HDR"; cap="$CAP_HDR"
    # An index past the end of the palette (the list was shortened since the
    # colour was set) falls back to the default header rather than indexing off
    # the end of the array and painting nothing.
    if [ "$sflag" -ge 1 ] && [ "$sflag" -le "$FLAG_N" ]; then
        seg="${SEG_FLAG[$sflag]}"; cap="${CAP_FLAG[$sflag]}"
    fi
    avail=$((width - 1)); [ "$avail" -lt 0 ] && avail=0
    label=" ${label} "
    used=${#label}
    if [ "$used" -gt "$avail" ]; then label="${label:0:avail}"; used="$avail"; fi
    pad=$((avail - used)); [ "$pad" -lt 0 ] && pad=0
    printf -v spaces '%*s' "$pad" ''
    printf -v ROW '%s%s%s%s%s%s%s%s' "$seg" "$BOLD" "$label" "$NOBOLD" "$spaces" "$cap" "$ARROW" "$RESET"
}

# emit_row <active> <bell> <activity> <flagidx> <idx> <flags> <name> <width> <collapsed> [icon] [hasnote] [agent] [spinner] [age]
# New parameters go at the END: every call site passes positionally, so an
# inserted argument silently corrupts every row.
#   agent   = working | attention | done | - (the window AGGREGATE)
#   spinner = this tick's braille frame, computed once per tick by build_lines
# Sets ROW.
emit_row() {
    local active="$1" bell="$2" activity="$3" flagidx="$4" idx="$5" flags="$6" name="$7" width="$8" collapsed="$9" icon="${10:-}" hasnote="${11:-0}" agent="${12:--}" spinner="${13:-}" age="${14:-}"
    local seg cap avail nm used pad spaces icon_seg icon_w note_seg note_w stat_seg stat_w sfg
    case "$flagidx" in ''|*[!0-9]*) flagidx=0 ;; esac   # unset/garbage -> no flag
    # "attention" is a bell in every way that matters — the agent is blocked on
    # YOU — so it shares the bell's treatment and its precedence (above flag
    # colors). That also makes it the one agent signal that survives collapsed
    # mode, where the pill color is the only channel left.
    if [ "$bell" = "1" ] || [ "$agent" = "attention" ]; then seg="$SEG_BELL"; cap="$CAP_BELL"
    elif [ "$flagidx" -ge 1 ] && [ "$flagidx" -le "$FLAG_N" ]; then
        seg="${SEG_FLAG[$flagidx]}"; cap="${CAP_FLAG[$flagidx]}"
    elif [ "$active" = "1" ]; then seg="$SEG_ACTIVE"; cap="$CAP_ACTIVE"
    elif [ "$activity" = "1" ]; then seg="$SEG_ACT"; cap="$CAP_ACT"
    else seg="$SEG_IDLE"; cap="$CAP_IDLE"; fi

    # Spinner/elapsed color: dim summary hue on plain rows, but on a COLORED
    # pill (active tab, flag color) that hue sinks into the background — there
    # the indicator inherits the pill's own fg (empty override), matching the
    # name text's contrast. SEG_ACT is idle-bg, so it keeps the dim hue.
    sfg="$SPIN_FG"
    if [ "$seg" != "$SEG_IDLE" ] && [ "$seg" != "$SEG_ACT" ]; then sfg=""; fi

    avail=$((width - 1)); [ "$avail" -lt 0 ] && avail=0

    if [ "$collapsed" = "1" ]; then
        # " N <icon>" — space + icon (1 col) after the bold number, not bold.
        # The space is dropped when it wouldn't fit (e.g. 2-digit index at the
        # default collapsed width of 5) so the row never wraps.
        icon_seg=""; icon_w=0
        if [ -n "$icon" ]; then
            icon_seg=" ${icon}"; icon_w=2
            if [ $((1 + ${#idx} + icon_w)) -gt "$avail" ]; then
                icon_seg="$icon"; icon_w=1
            fi
        fi
        used=$((1 + ${#idx} + icon_w))
        pad=$((avail - used)); [ "$pad" -lt 0 ] && pad=0
        printf -v spaces '%*s' "$pad" ''
        printf -v ROW '%s %s%s%s%s%s%s%s%s' \
            "$seg" "$BOLD" "$idx" "$NOBOLD" "$icon_seg" "$spaces" "$cap" "$ARROW" "$RESET"
        return
    fi

    # Icon segment sits between the THIN separator and the name: " <icon>" (a
    # leading space + 1-col glyph = 2 display columns). Width is hardcoded (like
    # THIN) so it's locale-independent.
    icon_seg=""; icon_w=0
    [ -n "$icon" ] && { icon_seg=" ${icon}"; icon_w=2; }

    # Note glyph rides after the flags: a leading space + the icon's own width,
    # measured once at startup (NOTE_ICON_W) because @sidetabs-note-icon is
    # user-settable to any string — assuming one column overflows the row.
    # Presence only: the note text itself never reaches this function.
    note_seg=""; note_w=0
    [ "$hasnote" = "1" ] && [ -n "$NOTE_ICON" ] && { note_seg=" ${NOTE_ICON}"; note_w=$((1 + NOTE_ICON_W)); }

    # Agent status glyph, last on the row (space + 1-col glyph). Only `working`
    # and `done` draw one: `attention` already owns the whole pill color, and a
    # glyph on top of a red row would be noise. Colors are fg-only and the row's
    # own `seg` is re-emitted right after, so the pill stays intact.
    stat_seg=""; stat_w=0
    case "$agent" in
        working)
            # Spinner + elapsed live ON the row ("⠹ 4m") — the one place the
            # working state shows. attention adds nothing here on purpose: the
            # bell-red pill IS its signal, text would be redundant.
            if [ -n "$spinner" ]; then
                if [ -n "$age" ]; then
                    stat_seg=" ${sfg}${spinner} ${age}${seg}"; stat_w=$((3 + ${#age}))
                else
                    stat_seg=" ${sfg}${spinner}${seg}"; stat_w=2
                fi
            fi
            ;;
        done)    stat_seg=" ${AGENT_DONE_FG}${AGENT_DONE_ICON}${seg}"; stat_w=2 ;;
    esac

    nm=" ${name}"
    [ -n "$flags" ] && nm="${nm} ${flags}"
    used=$((1 + ${#idx} + 1 + 1 + icon_w + ${#nm} + note_w + stat_w + 1))
    if [ "$used" -gt "$avail" ]; then
        # Shrink in a fixed order so a narrow sidebar (or a wide custom note
        # icon) degrades predictably instead of spilling the cap+arrow onto the
        # next screen line: name+flags first, then the command icon (derived
        # state), then the note glyph (explicitly user-set), and the agent status
        # glyph last of all — at 8 columns "this tab is busy / done" is the one
        # thing still worth a column. Each segment first gives up its leading
        # space — same trick as the collapsed branch — before being dropped
        # entirely. Below ~" N ‹thin› " nothing is left to trim and the index
        # wins; tmux clips the remainder.
        local over=$((used - avail)) newlen
        newlen=$((${#nm} - over)); [ "$newlen" -lt 0 ] && newlen=0
        nm="${nm:0:newlen}"
        used=$((1 + ${#idx} + 1 + 1 + icon_w + ${#nm} + note_w + stat_w + 1))
        if [ "$used" -gt "$avail" ] && [ "$icon_w" -gt 0 ]; then
            icon_seg="$icon"; icon_w=$((icon_w - 1)); used=$((used - 1))
            if [ "$used" -gt "$avail" ]; then
                icon_seg=""; used=$((used - icon_w)); icon_w=0
            fi
        fi
        if [ "$used" -gt "$avail" ] && [ "$note_w" -gt 0 ]; then
            note_seg="$NOTE_ICON"; note_w=$((note_w - 1)); used=$((used - 1))
            if [ "$used" -gt "$avail" ]; then
                note_seg=""; used=$((used - note_w)); note_w=0
            fi
        fi
        if [ "$used" -gt "$avail" ] && [ "$stat_w" -gt 2 ] && [ -n "$spinner" ]; then
            # The age is the first status casualty: a squeezed row keeps the
            # spinner ("busy") and gives up the "for how long".
            used=$((used - stat_w + 2))
            stat_seg=" ${sfg}${spinner}${seg}"; stat_w=2
        fi
        if [ "$used" -gt "$avail" ] && [ "$stat_w" -gt 0 ]; then
            stat_seg="${stat_seg# }"; stat_w=$((stat_w - 1)); used=$((used - 1))
            if [ "$used" -gt "$avail" ]; then
                stat_seg=""; used=$((used - stat_w)); stat_w=0
            fi
        fi
    fi
    pad=$((avail - used)); [ "$pad" -lt 0 ] && pad=0
    printf -v spaces '%*s' "$pad" ''

    printf -v ROW '%s %s%s%s %s%s%s%s%s %s%s%s%s' \
        "$seg" "$BOLD" "$idx" "$NOBOLD" "$THIN" "$icon_seg" "$nm" "$note_seg" "$stat_seg" "$spaces" "$cap" "$ARROW" "$RESET"
}

# seconds -> HH:MM:SS (pure bash arithmetic; hours may exceed 99). Sets HMS.
fmt_hms() {
    local s="$1" h m
    case "$s" in ''|*[!0-9]*) s=0 ;; esac
    h=$((s / 3600)); m=$((s % 3600 / 60)); s=$((s % 60))
    printf -v HMS '%02d:%02d:%02d' "$h" "$m" "$s"
}

# seconds -> a coarse human age: "37s" / "12m" / "1h05m". Deliberately NOT
# fmt_hms: the row age answers "how long has it been like this", where a
# ticking seconds field is just noise. Sets AGE.
fmt_age() {
    local s="$1" h m
    case "$s" in ''|*[!0-9]*) s=0 ;; esac
    if [ "$s" -lt 60 ]; then
        printf -v AGE '%ds' "$s"
    elif [ "$s" -lt 3600 ]; then
        printf -v AGE '%dm' "$((s / 60))"
    else
        h=$((s / 3600)); m=$((s % 3600 / 60))
        printf -v AGE '%dh%02dm' "$h" "$m"
    fi
}

# This instant's spinner frame, into build_lines' `spin` (bash's dynamic scoping
# makes the caller's local visible here). Lazy on purpose: the ms clock costs a
# fork, and a sidebar with nothing working must not pay it — so it is called
# from inside the row loop, only when a `working` row is about to be drawn, and
# only once per tick.
spin_frame() {
    local ms
    [ -n "$spin" ] && return 0
    ms="$(now_ms)"
    spin="${SPIN_FRAMES[$(( (ms / SPIN_MS) % SPIN_N ))]}"
}

# One dim summary line: " <icon> <text>", truncated to width with the icon kept.
# mode=head keeps the start of the text (branch + commit start); mode=tail keeps
# the end (so a single dir keeps its basename, e.g. …/tmux-sidetabs). Sets ROW.
emit_summary_icon() {
    local icon="$1" text="$2" width="$3" mode="$4" avail maxtext keep
    avail=$((width - 1)); [ "$avail" -lt 0 ] && avail=0
    # Prefix " <icon> " is 3 display columns (space + 1-col glyph + space).
    maxtext=$((avail - 3)); [ "$maxtext" -lt 0 ] && maxtext=0
    if [ "${#text}" -gt "$maxtext" ]; then
        keep=$((maxtext - 1)); [ "$keep" -lt 0 ] && keep=0
        if [ "$mode" = "tail" ]; then
            text="…${text:$(( ${#text} - keep ))}"
        else
            text="${text:0:keep}…"
        fi
    fi
    printf -v ROW '%s %s %s%s' "$SUMMARY_SGR" "$icon" "$text" "$RESET"
}

# Summary under the active window: git (branch + last commit) and working dir(s)
# of the window's content panes. Cached per-session for SUMMARY_TTL_MS so
# redraws across a session's sidetabs don't re-spawn git; the cache values ride
# read_state's single per-iteration tmux call (CACHE_* globals). Values are
# stripped of control chars at write time so the US-joined read can never
# mis-split. Appends to LINES.
emit_summary() {
    local wid="$1" width="$2" now_s="$3"
    local gitraw="$CACHE_GIT" dirsraw="$CACHE_DIRS" now at

    now=$((now_s * 1000))
    at="$CACHE_AT"
    case "$at" in ''|*[!0-9]*) at=0 ;; esac

    if [ "$CACHE_WIN" != "$wid" ] || [ "$((now - at))" -ge "$SUMMARY_TTL_MS" ]; then
        local paths p br sub
        gitraw=""; dirsraw=""
        # Content-pane cwds, active pane first. Use the first that's a git repo
        # for the branch line (the active pane may not be the repo one).
        paths="$(tmux list-panes -t "$wid" \
            -F "#{pane_active}${TAB}#{@is_sidetab}${TAB}#{pane_current_path}" \
            2>/dev/null | awk -F"$TAB" '$2 != "1"' | sort -r | cut -d"$TAB" -f3)"

        while IFS= read -r p; do
            [ -z "$p" ] && continue
            br="$(git -C "$p" symbolic-ref --short -q HEAD 2>/dev/null \
                  || git -C "$p" rev-parse --short HEAD 2>/dev/null)"
            if [ -n "$br" ]; then
                # Subjects may legally contain control chars (even 0x1f, our
                # separator) — strip them before they enter the cache.
                sub="$(git -C "$p" log -1 --format=%s 2>/dev/null | tr -d '\000-\037')"
                gitraw="$br $sub"
                break
            fi
        done <<< "$paths"

        # Working dirs of all content panes, home-shortened, de-duped, joined by " | ".
        dirsraw="$(tmux list-panes -t "$wid" \
            -F "#{@is_sidetab}${TAB}#{pane_current_path}" 2>/dev/null \
            | awk -F"$TAB" -v home="$HOME" '
                $1 != "1" {
                    p=$2; if (index(p,home)==1) p="~" substr(p,length(home)+1)
                    if (!(p in seen)) { seen[p]=1; out=(out=="" ? p : out " | " p) }
                } END { print out }' | tr -d '\000-\037')"

        set_session_option "$SESSION_ID" "$SUMMARY_CACHE_WIN" "$wid"
        set_session_option "$SESSION_ID" "$SUMMARY_CACHE_AT" "$now"
        set_session_option "$SESSION_ID" "$SUMMARY_CACHE_GIT" "$gitraw"
        set_session_option "$SESSION_ID" "$SUMMARY_CACHE_DIRS" "$dirsraw"
    fi

    [ -n "$gitraw" ]  && { emit_summary_icon "$GIT_ICON" "$gitraw" "$width" head; LINES+=("$ROW"); }
    [ -n "$dirsraw" ] && { emit_summary_icon "$DIR_ICON" "$dirsraw" "$width" tail; LINES+=("$ROW"); }
}

# Sets the global ICON to the glyph for window $1, using CMD_MAP (built in
# build_lines): a space-separated "window_id:command" string. No subshell per
# call (sets a global) and no associative arrays (bash 3.2).
get_icon() {
    local e cmd=""
    for e in $CMD_MAP; do
        case "$e" in "$1:"*) cmd="${e#*:}"; break ;; esac
    done
    icon_for "$cmd"
}

# Serialize ROW_WIN (line-index -> window_id) to a per-pane option so the
# background mouse_reader can resolve clicks. Only called in mouse mode, and
# only written when it changed: every set-option makes tmux redraw every
# attached client, which drops mouse selections in terminals like Alacritty.
LAST_ROWMAP=""
write_rowmap() {
    local k m=""
    for k in "${!ROW_WIN[@]}"; do m="${m}${k}:${ROW_WIN[$k]} "; done
    [ "$m" = "$LAST_ROWMAP" ] && return 0
    set_pane_option "$MY_PANE_ID" "$ROWMAP_OPTION" "$m" && LAST_ROWMAP="$m"
}

# One tmux round-trip per loop iteration: visibility + everything build_lines
# and emit_summary need that isn't per-window. Sets VIS_CLIENTS, WIN_ACTIVE,
# COLLAPSED, WIDTH, CACHE_WIN, CACHE_AT, CACHE_GIT, CACHE_DIRS, SFLAG, SNAME.
# US-separated: the numeric fields can't contain 0x1f and the cache values are
# control-char-sanitized at write time (emit_summary). window_active_clients
# gets a 'c' prefix so an empty expansion (tmux < 3.1 doesn't know the format)
# can't shift fields; SNAME is last so read's remainder-merge absorbs any
# separator that still sneaks through.
#
# The session colour (@sidetabs_sflag, the header tint) rides HERE rather than
# in a show-option call of its own: this read already happens every tick, and
# tmux expands one more field for free, so the tint costs zero extra tmux
# process invocations (~5ms each — the cost that shaped every other read in this
# file). MY_TARGET is session-qualified, so the option resolves in the right
# session even for a window linked into several. The #{?opt,…} ternary gives an
# unset option the literal 0, so the field can never be empty and shift the
# ones after it — the same guard COLLAPSED_OPTION uses, and safe here for the
# same reason: the value domain is indices >= 1, so tmux reading "0" as false
# costs nothing.
READ_STATE_FMT="#{pane_id}${US}c#{window_active_clients}${US}#{window_active}${US}#{?${COLLAPSED_OPTION},#{${COLLAPSED_OPTION}},0}${US}#{pane_width}${US}#{${SUMMARY_CACHE_WIN}}${US}#{${SUMMARY_CACHE_AT}}${US}#{${SUMMARY_CACHE_GIT}}${US}#{${SUMMARY_CACHE_DIRS}}${US}#{?${SFLAG_OPTION},#{${SFLAG_OPTION}},0}${US}#{session_name}"

# Re-pin SESSION_ID / MY_WINDOW_ID / MY_TARGET from our own pane, in one
# round-trip. The startup-pinned target goes stale when this window is MOVED
# to another session (move-window): the session half no longer contains the
# window, so every read against it fails — and build_lines would keep listing
# the session left behind. Returns non-zero when the pane itself is gone
# (window closing), so the caller can tell "moved" from "dying".
repin_session() {
    local ids
    ids="$(tmux display-message -p -t "$MY_PANE_ID" \
        "#{session_id}${US}#{window_id}" 2>/dev/null)"
    [ -n "$ids" ] || return 1
    IFS="$US" read -r SESSION_ID MY_WINDOW_ID <<< "$ids"
    if [ -n "$MY_WINDOW_ID" ]; then
        MY_TARGET="${SESSION_ID}:${MY_WINDOW_ID}.${MY_PANE_ID}"
    else
        MY_TARGET="$MY_PANE_ID"
    fi
}

read_state() {
    local state attempt pane_check
    for attempt in 1 2; do
        state="$(tmux display-message -p -t "$MY_TARGET" "$READ_STATE_FMT" 2>/dev/null)"
        IFS="$US" read -r pane_check VIS_CLIENTS WIN_ACTIVE COLLAPSED WIDTH CACHE_WIN CACHE_AT CACHE_GIT CACHE_DIRS SFLAG SNAME <<< "$state"
        # A pin invalidated by move-window does NOT fail — tmux best-matches
        # "$old-session:@my-window.%me" to the old session's CURRENT window and
        # ITS pane, so every field comes back populated with plausible values
        # from the wrong window (and with the old session killed by losing its
        # last window, they come back empty). The leading #{pane_id} is the
        # detector for both: anything but our own pane id means the pin no
        # longer points at us. Re-pin from our own pane and read once more; the
        # steady state never takes the second lap.
        [ "$pane_check" = "$MY_PANE_ID" ] && break
        repin_session || break
    done
    VIS_CLIENTS="${VIS_CLIENTS#c}"
    [ -z "$WIDTH" ] && WIDTH=4
}

# Visible = a client is viewing this window; with zero clients on the server,
# the session's active window counts (detached/test servers — same rule as
# timer_focus.sh, via the shared server_client_count helper). Empty
# VIS_CLIENTS = old tmux without the format: fail open to the always-ticking
# behavior.
is_visible() {
    case "$VIS_CLIENTS" in
        '') return 0 ;;
        0)  : ;;
        *)  return 0 ;;
    esac
    [ "$WIN_ACTIVE" = "1" ] || return 1
    [ "$(server_client_count)" = "0" ]
}

# Sleep $1 seconds, waking early on USR1. A wake that is already recorded
# returns before forking anything: typically a USR1 that bash held while this
# shell waited on a foreground child (a $(...) in the build, the draw
# subshell) and ran the trap for once that child exited — too late to have a
# sleep to kill, so WOKEN=1 is all it leaves. Forking a sleep only to kill it
# was how that wake used to get lost (see the trap: the TERM landed before the
# child had exec'd and was swallowed). Past the fork, the trap kills the sleep
# child, so a signal that lands anywhere up to and during `wait` still
# interrupts; the post-spawn WOKEN check covers one that fired between the
# check above and SLEEP_PID being set, when the trap had no child to kill.
# Both kills are KILL, for the reason given at the trap.
interruptible_sleep() {
    [ "$WOKEN" = "1" ] && return 0
    sleep "$1" &
    SLEEP_PID=$!
    [ "$WOKEN" = "1" ] && kill -KILL "$SLEEP_PID" 2>/dev/null
    wait "$SLEEP_PID" 2>/dev/null
    SLEEP_PID=""
}

# Build the visual lines (LINES[]) and a line-index -> window_id map (ROW_WIN[])
# for click-to-select. Uses process substitution (done < <(...)) so the arrays
# accumulate in THIS shell — a piped `while` would lose them to a subshell. A
# row's line index is "${#LINES[@]} - 1" right after it's appended, which keeps the
# map correct across the header, the per-window rules, each window's timer line, and
# the active window's 0-2 summary lines (all appended as plain lines, with no
# ROW_WIN entry, so clicks on them stay no-ops).
# Reads COLLAPSED/WIDTH/SFLAG/SNAME from read_state (already fetched this
# iteration). SFLAG is the session's colour and reaches only the header pill:
# collapsed mode draws no header, so there is nothing to tint there.
build_lines() {
    LINES=(); ROW_WIN=()
    local collapsed="$COLLAPSED" width="$WIDTH" i fmt flags icon now_s telapsed tlive tic
    local spin="" agent asince aelapsed

    # Rule line: rebuilt only when the pane width changes.
    if [ "$width" != "$RULE_WIDTH" ]; then
        RULE_LINE=""; i=0
        while [ "$i" -lt "$width" ]; do RULE_LINE="${RULE_LINE}${RULE}"; i=$((i + 1)); done
        RULE_LINE="${RULE_SGR}${RULE_LINE}${RESET}"
        RULE_WIDTH="$width"
    fi

    # window_id -> content command (active non-sidetab pane first), one query.
    CMD_MAP=""
    if [ "$icons_on" = "on" ]; then
        CMD_MAP="$(tmux list-panes -s -t "$SESSION_ID" \
            -F "#{window_id}${TAB}#{pane_active}${TAB}#{@is_sidetab}${TAB}#{pane_current_command}" \
            2>/dev/null \
            | awk -F"$TAB" '$3=="1"{next}
                {if($2=="1"){c[$1]=$4} else if(!($1 in c)){c[$1]=$4}}
                END{for(w in c) printf "%s:%s ", w, c[w]}')"
    fi

    if [ "$collapsed" = "1" ]; then
        LINES+=("")                       # line 0: leading blank
        # The agent aggregate is carried here too — not for a glyph (no room)
        # but because `attention` is a PILL COLOR, which collapsed mode can
        # still show. `since` is deliberately absent: collapsed has no sub-lines,
        # so nothing would read it. AGENT_FMT gates on the master switch (see
        # its definition below the expanded format).
        fmt="#{window_active}${TAB}#{window_bell_flag}${TAB}#{window_activity_flag}${TAB}#{?${FLAG_OPTION},#{${FLAG_OPTION}},0}${TAB}${AGENT_FMT}${TAB}#{window_index}${TAB}#{window_id}"
        while IFS="$TAB" read -r active bell activity flagidx agent idx wid; do
            icon=""; [ "$icons_on" = "on" ] && { get_icon "$wid"; icon="$ICON"; }
            # hasnote is hardcoded 0: the collapsed strip is ~5 columns wide —
            # number + command icon already fill it, so there is no room for a
            # note glyph. Notes are an expanded-mode affordance. The spinner is
            # empty for the same reason; only the attention pill color survives.
            emit_row "$active" "$bell" "$activity" "$flagidx" "$idx" "" "" "$width" 1 "$icon" 0 "$agent" ""
            LINES+=("$ROW")
            ROW_WIN[$(( ${#LINES[@]} - 1 ))]="$wid"
        done < <(tmux list-windows -t "$SESSION_ID" -F "$fmt" 2>/dev/null)
        [ "$MOUSE_ON" = "on" ] && write_rowmap
        return
    fi

    emit_header "$SNAME" "$width" "$SFLAG"
    LINES+=("$ROW")                       # line 0: header
    now_s="$(date +%s)"

    # All fields are non-empty booleans/numbers/ids (no #{window_flags}, which can
    # be empty and would collapse under tab-splitting). Flags are rebuilt below.
    # hasnote is the note's PRESENCE (1/0) — never the text. The text is
    # sanitized at write time, but keeping it out of this TAB-split format
    # removes the whole class of "a note broke every row" failures.
    # It uses #{!=:…,} (is the value a non-empty string?) rather than the
    # #{?OPT,…} truthiness test the other options use: those hold a constrained
    # domain (flag indices >= 1, timer states run/pause/hold), but a note is free
    # text, and tmux's ternary reads the literal value "0" as FALSE — a note of
    # "0" is set yet would show no glyph. The comparison splits on the literal
    # comma before expanding, so a comma inside the note text is safe.
    # The agent AGGREGATE (@sidetabs_agent) rides the same interpolation, both
    # fields via the cheap #{?opt,…} ternary: unlike a note, the values are a
    # closed set (working|attention|done and an epoch), so the "0" truthiness
    # trap and the TAB-splitting hazard simply cannot arise.
    fmt="#{window_active}${TAB}#{window_bell_flag}${TAB}#{window_activity_flag}${TAB}#{window_last_flag}${TAB}#{window_zoomed_flag}${TAB}#{?${FLAG_OPTION},#{${FLAG_OPTION}},0}${TAB}#{?${TIMER_STATE_OPTION},#{${TIMER_STATE_OPTION}},-}${TAB}#{?${TIMER_START_OPTION},#{${TIMER_START_OPTION}},0}${TAB}#{?${TIMER_ACC_OPTION},#{${TIMER_ACC_OPTION}},0}${TAB}#{!=:#{${NOTE_OPTION}},}${TAB}${AGENT_FMT}${TAB}${AGENT_SINCE_FMT}${TAB}#{window_index}${TAB}#{window_id}${TAB}#{window_name}"
    while IFS="$TAB" read -r active bell activity last zoomed flagidx tstate tstart tacc hasnote agent asince idx wid name; do
        flags=""
        [ "$active" = "1" ] && flags="*"
        [ "$last" = "1" ] && flags="${flags}-"
        [ "$zoomed" = "1" ] && flags="${flags}Z"
        LINES+=("$RULE_LINE")                         # rule line
        icon=""; [ "$icons_on" = "on" ] && { get_icon "$wid"; icon="$ICON"; }
        aage=""
        if [ "$agent" = "working" ]; then
            spin_frame          # samples the clock once, lazily
            # "0" is the format's default for an UNSET since, and also what a
            # half-written aggregate looks like (two set-options are two
            # round-trips). Treating it as an epoch dated the age from 1970 —
            # so it means "unknown", same as empty or garbage.
            case "$asince" in ''|*[!0-9]*|0) asince="$now_s" ;; esac
            aelapsed=$((now_s - asince)); [ "$aelapsed" -lt 0 ] && aelapsed=0
            fmt_age "$aelapsed"
            aage="$AGE"
        fi
        emit_row "$active" "$bell" "$activity" "$flagidx" "$idx" "$flags" "$name" "$width" 0 "$icon" "$hasnote" "$agent" "$spin" "$aage"
        LINES+=("$ROW")
        ROW_WIN[$(( ${#LINES[@]} - 1 ))]="$wid"       # index of the row just added
        if [ "$tstate" = "run" ] || [ "$tstate" = "pause" ] || [ "$tstate" = "hold" ]; then
            case "$tacc" in ''|*[!0-9]*) tacc=0 ;; esac
            telapsed="$tacc"
            case "$tstate" in
                run)  tic="$TIMER_RUN_ICON" ;;
                hold) tic="$TIMER_HOLD_ICON" ;;
                *)    tic="$TIMER_PAUSE_ICON" ;;
            esac
            if [ "$tstate" = "run" ]; then
                case "$tstart" in ''|*[!0-9]*) tstart="$now_s" ;; esac
                tlive=$((now_s - tstart)); [ "$tlive" -lt 0 ] && tlive=0   # clock skew clamp
                telapsed=$((tacc + tlive))
            fi
            fmt_hms "$telapsed"
            emit_summary_icon "$tic" "$HMS" "$width" head
            LINES+=("$ROW")
        fi
        # Summary only when someone can see it: a hidden sidebar's self-heal
        # rebuild would otherwise re-run the git/cwd probes (the shared cache
        # is usually past TTL by then) for lines nobody is looking at. The
        # wake-on-visible rebuild restores them instantly.
        if [ "$active" = "1" ] && [ "$summary_on" = "on" ] && [ "$VISIBLE" = "1" ]; then
            emit_summary "$wid" "$width" "$now_s"
        fi
    done < <(tmux list-windows -t "$SESSION_ID" -F "$fmt" 2>/dev/null)
    [ "$MOUSE_ON" = "on" ] && write_rowmap
}

# Paint LINES[] over the previous frame. Only ever run as `( draw_lines )`
# from the main loop, never directly in this shell, and builtins only: forking
# anything here would let its SIGCHLD interrupt the frame write — see the
# comment at the main loop.
draw_lines() {
    local line rc=0
    printf '\033[H' || rc=1
    for line in "${LINES[@]}"; do
        printf '%s\033[K\n' "$line" || rc=1
    done
    printf '\033[J' || rc=1
    return "$rc"
}

# Background click handler (mouse mode), run as a child so the main loop stays
# free to redraw on a timer. Blocks reading SGR mouse sequences; a left-button
# press maps SGR row Y (1-based, pane-relative -> line index Y-1) to a window via
# the @sidetabs_rowmap pane option (written each draw by write_rowmap), selects
# it, and keeps focus in that window's sidebar so you can keep clicking. A click
# on a non-row line (header/rule/summary) maps to no window and is a no-op.
mouse_reader() {
    local c d seq idx wid sp rowmap e
    while IFS= read -rsn1 c; do
        [ "$c" = "$ESC" ] || continue
        seq=""
        while IFS= read -rsn1 d; do
            seq+="$d"
            case "$d" in [a-zA-Z]) break ;; esac
        done
        [[ "$seq" =~ ^\[\<([0-9]+)\;([0-9]+)\;([0-9]+)M$ ]] || continue
        [ "${BASH_REMATCH[1]}" = "0" ] || continue
        idx=$(( ${BASH_REMATCH[3]} - 1 ))
        rowmap="$(get_pane_option "$MY_PANE_ID" "$ROWMAP_OPTION" "")"
        wid=""
        for e in $rowmap; do
            case "$e" in "$idx:"*) wid="${e#*:}"; break ;; esac
        done
        [ -z "$wid" ] && continue
        tmux select-window -t "$wid" 2>/dev/null || continue
        sp="$(find_sidetab_pane "$wid")"
        [ -n "$sp" ] && tmux select-pane -t "$sp" 2>/dev/null || true
    done
}

# Setup is done: from here on this shell's stderr goes to /dev/null, not the
# pane. It is the same failure class as the frame draw (see the main loop): a
# builtin error from this long-lived shell — arithmetic on a garbage option, a
# here-string temp file failing — written while the pty is stalled can be
# interrupted by a signal, and its unsent text then replays from every later
# forked child that exits as bash, forever. It also swallows the "Killed: 9"
# bash prints when the USR1 trap KILLs a sleep (see the trap). And nothing
# written to stderr from here is ever useful output: in a 20-column sidebar it
# is only garbage over the frame. Set before the mouse reader starts, so that
# long-lived child inherits it too.
exec 2>/dev/null

# In mouse mode a background reader consumes clicks; the main loop just redraws on
# a timer, woken early by refresh.sh's USR1 for instant updates on window
# switches, bells, renames, etc.
if [ "$MOUSE_ON" = "on" ]; then
    # < /dev/tty because bash redirects a backgrounded job's stdin to /dev/null
    # (job control off); without this the reader hits EOF and exits immediately.
    mouse_reader < /dev/tty &
    MOUSE_READER_PID="$!"
fi

RULE_WIDTH=""; RULE_LINE=""
# Last frame drawn. An unchanged frame is not repainted: rewriting identical
# rows every tick makes some terminals (Alacritty, at least) drop a mouse
# selection that touches those rows. Width is part of the key so a resize
# still forces a repaint. SIDETABS_REPAINT_ALWAYS=1 (tests) restores the
# repaint-every-tick behaviour.
LAST_FRAME=""

# Main loop. Every iteration rebuilds; the frame is drawn only when it differs
# from the last one drawn successfully (LAST_FRAME, set up above). Only the
# sleep differs:
# visible sidebars tick fast (live timers, activity), hidden ones sleep
# HIDDEN_TICK_SECS and are woken early by refresh.sh's USR1. Two things keep a
# USR1 from being LOST. A USR1 that lands during the sleep KILLs it (trap).
# One that lands anywhere else in the iteration — including one bash holds
# while this shell waits on a foreground child (any $(...) in the build, or the
# draw subshell below) and runs the trap for once that child exits — leaves
# WOKEN=1, and interruptible_sleep then returns without sleeping at all; the
# next iteration rebuilds unconditionally. Worst case is one redundant rebuild.
# Both halves matter: before interruptible_sleep checked WOKEN ahead of the
# fork and killed with KILL, a held wake could be swallowed and a hidden
# sidebar sat stale for the full HIDDEN_TICK_SECS (tests/render_wake_smoke.sh).
# Rebuilding unconditionally also makes the hidden tick a true staleness bound
# after a swallowed debounced signal, and guarantees a freshly spawned sidebar
# draws (and writes its mouse rowmap) before its first sleep.
#
# The frame is drawn from a SUBSHELL, and that is load-bearing: this
# long-lived shell must never write to the terminal itself. bash 3.2 installs
# its signal handlers without SA_RESTART — our traps, and its own internal
# SIGCHLD handler too — so a USR1 (or a SIGCHLD) arriving while a frame write
# was blocked on a full pty (tmux busy, output stopped, a slow client) failed
# that printf with "write error: Interrupted system call". When the error
# message about it was interrupted on its way out too, bash kept the unsent
# message in this shell's stdio state, and from then on every forked child
# that exits as bash rather than exec'ing something — a function call or
# builtin in $(...), a pipeline, a process substitution (the summary and
# command-map pipelines, the `< <(tmux list-windows …)` loops) — inherited it
# and re-printed that same stale error into the sidebar on exit: a handful of
# lines per tick, more as further stale messages stacked up, forever; only a
# respawn cleared it. (A $(...) that is just one external command — all of
# read_state's — execs it directly, and exec discards the inherited stdio.)
# The subshell fixes it from three directions:
#   - It has its own pid, and refresh.sh signals only ours ($$, published as
#     @sidetabs_render_pid), so USR1 never reaches the write, and our other
#     traps reset to default in a subshell. bash's internal SIGCHLD handler
#     does NOT reset — the subshell keeps it — so this holds only because
#     draw_lines forks nothing: no child of its own, no SIGCHLD. Keep it that
#     way (builtins only). The wake is not lost: it is held until the
#     subshell exits (see above).
#   - If a draw ever does fail, the dirty stdio state dies with the subshell
#     instead of poisoning every later fork here. draw_lines then returns
#     non-zero, LAST_FRAME is cleared, and the next tick repaints the whole
#     frame (home, clear-to-EOL per line, clear below), so it self-heals.
#   - 2>/dev/null keeps such a one-off error out of the sidebar itself (as
#     does the stderr redirect after setup, which covers the rest of this
#     shell).
# Cost: one extra fork per tick, on top of the five or so each rebuild
# already makes. The startup escape writes above go out the same way for the
# same reason; a poisoned parent never recovers.
while true; do
    WOKEN=0
    read_state
    VISIBLE=0; is_visible && VISIBLE=1
    build_lines
    printf -v FRAME '%s\n' "$WIDTH" "${LINES[@]}"
    if [ "$FRAME" != "$LAST_FRAME" ] || [ -n "${SIDETABS_REPAINT_ALWAYS:-}" ]; then
        if ( draw_lines ) 2>/dev/null; then
            LAST_FRAME="$FRAME"
        else
            LAST_FRAME=""   # a failed draw repaints on the next tick
        fi
    fi
    if [ "$VISIBLE" = "1" ]; then
        interruptible_sleep 0.5
    else
        interruptible_sleep "$HIDDEN_TICK_SECS"
    fi
done
