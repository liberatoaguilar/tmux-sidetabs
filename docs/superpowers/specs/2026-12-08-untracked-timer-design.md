# Untracked timers — design

Date: 2026-12-08. Size: small change, two repos (`tmux-sidetabs`, `aguilabs-cli`).

## Intent

Liberato wants to run a sidetabs timer on a window that belongs to no client
and is not Aguilabs internal work, and have the nightly `aguilabs hours push`
launchd job skip that time: no rows written, no abort.

Today there is no such state. Untagged positive time aborts the whole push
(the D5 guard), an internal window is pushed as unattributed owner hours, and
any tag that is not a registered customer aborts the push as an unknown tag.

## Goals

- A window can be marked "don't track" from the timer menu's assign-client
  picker, in one keypress, like assigning a client.
- Time logged under that mark never reaches `owner_time_daily`, under any
  customer or as a NULL-customer row, and never fails a push or a doctor check.
- The timer itself behaves exactly as before: toggle, auto-hold, adjust,
  cancel, reset, restore.

## Non-goals

- No change to internal windows (`usage configure --internal-window`).
- No change to `agent-time push` or `agent-hours`; they do not read the timelog.
- No sidebar marker for the tag. The sidebar shows no tag for any timer today.

## Anti-goals

- Plain untagged time must keep aborting the push. That guard is what catches
  a client window whose tag a tmux restart stripped.
- An untracked mark must never be writable by accident: it is an explicit pick.

## Approaches

1. **Explicit reserved tag, picked from the menu (chosen by Liberato).** The
   picker gets a fixed "don't track" entry that stores a reserved tag on the
   window. The CLI drops time under that tag. Untagged time still aborts.
2. **Untagged means skip.** Nothing to pick, but it removes the restart guard:
   a client window that loses its tag silently stops billing. Rejected.
3. **Declare skipped windows in the CLI registry by `session:window`**, like
   internal windows. Rejected: it is keyed on window names, which is the
   transitional pre-tag scheme, and it cannot be set from the tmux menu.

## Design

### The reserved tag

The stored value is the literal tag `untracked` (Claude's call). It passes the
existing tag alphabet `[A-Za-z0-9:._-]`, is not a UUID so it cannot collide
with a customer tag, and reads plainly in `timelog.tsv`. It is written to
`@sidetabs_timer_tag` and therefore to column 10 of every v3 timelog row, the
same as a client tag. A tag change is logged as it is today: `auto-pause` under
the old tag, `auto-resume` under the new one.

Both repos name the value in one constant each. The CLI matches the whole tag
exactly; `untracked:anything` is not the reserved tag and stays an unknown tag.

### tmux-sidetabs

- `scripts/variables.sh`: one constant for the reserved tag.
- `scripts/tag_picker.sh`: a fixed entry `don't track` above
  `untagged (clear)`, on its own shortcut key, suffixed `(current)` when the
  window carries the reserved tag. It runs `tag_set.sh <wid> untracked`. It is
  shown whether or not a tags file exists. A tags-file row whose tag is the
  reserved value is skipped, so the entry appears once.
- `scripts/timer.sh`:
  - `retag` needs no new path; it already accepts any tag in the alphabet.
  - `menu`: the `register repo for <label>…` item is hidden on an untracked
    window.
  - `cycle_check`: no change needed. The tag has no tags-file row, so its
    reset day is 0 and the timer never auto-resets. A test pins this.
- `scripts/register_repo.sh`: refuses an untracked window the same way it
  refuses an untagged one, so `untracked` is never passed to
  `aguilabs usage configure --customer`.
- `scripts/timer_restore.sh`: no change; the tag is restored like any other.
  A test pins this.
- `README.md`: the timer section documents the entry and what the push does
  with it.

### aguilabs-cli

- `aguilabs/usage_sources.py`: a constant `UNTRACKED_TAG = "untracked"`.
  `read_tag_usage` keeps time under it in its own bucket (seconds by day and
  the windows it came from), never in a tag's seconds, never in unattributed,
  never in internal.
- **Concurrency (Claude's call):** an untracked interval takes its share of
  the wall-clock split like any other distinct tag. Time spent on personal
  work beside a running client timer is not billed to the client. Auto-hold on
  focus loss makes this overlap rare in practice.
- `aguilabs/commands/hours.py`:
  - `fold_tag_seconds` never sees untracked time, so it is not an unknown tag.
  - The D5 abort ignores it. Nothing is deleted or inserted for it.
  - The plain push reports `untracked_hours` and `untracked_windows` in its
    text and `--json` output, so the skipped time is visible locally. Nothing
    about it leaves the machine.
  - `--replay` (the repository-keyed rebuild) drops it the same way.
- `aguilabs/commands/usage.py`:
  - `usage doctor` check 1 passes on untracked time, in both the replay pass
    and the live-timer pass. Its no-problem text names the third state.
  - Check 3 (live vs replay drift) already skips non-customer tags.
  - `usage estimate` and `usage apply-all` already keep only the estimated
    customer's tags; the only effect on them is the concurrency split above.
  - `usage configure --sync` never writes a row for the reserved tag.
- Docs: `docs/onboarding-time-tracking.md` and the `aguilabs` skill template's
  owner-hours section gain one paragraph on untracked time. The skill is
  regenerated with `aguilabs install-skill` and the CLI reinstalled with
  `pipx install . --force`.

### Tests

- tmux-sidetabs (scratch sockets only, never the live server):
  `tests/tag_menu_smoke.sh` (the entry, `(current)`, the stored tag, the
  hidden register-repo item, `register_repo.sh` refusal),
  `tests/timer_cycle_smoke.sh` (no auto-reset),
  `tests/timer_restore_smoke.sh` (the tag survives a restore).
- aguilabs-cli (`.venv/bin/python -m unittest discover -s tests`):
  `tests/test_usage_sources.py` (bucketing, concurrency split,
  `untracked:x` is not reserved), `tests/test_hours.py` (push succeeds with
  untracked time, writes no row for it, reports it; untagged time beside it
  still aborts), `tests/test_usage_doctor.py` (check 1 passes, replay and
  live), `tests/test_usage_registry.py` or `test_usage.py` (sync writes no
  reserved row).

## Rollout order

The CLI change lands and is reinstalled first. Until then, picking
"don't track" on the Mac would make the next nightly push abort as an unknown
tag. The plugin change follows.

## Left to the builder

- The picker entry's shortcut key and exact label casing.
- The names of the new result fields inside `read_tag_usage`'s return type.
