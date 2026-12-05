# Built-in physical-display placement

`window_placement: "builtin_display"` moves one caller-confirmed Agent window
to the MacBook's physical `CGDisplayIsBuiltin=1` display without activating the
app, switching Space, or moving the system pointer. It is the placement route
for Agent-owned development-test windows. It is not a replacement for a human
window-management tool and it never selects a window by title or focus.

## Required inputs

Use the exact running PID and an explicit positive `CGWindowID`:

```json
{
  "app": "12345",
  "window_id": 67890,
  "window_placement": "builtin_display",
  "include_screenshot": false
}
```

The app must already be running and the window must be on screen when the call
starts. An app that can only create its first window on a non-built-in Space
must be rejected by the host before that GUI journey starts; `builtin_display`
does not unhide, launch, activate, raise, or migrate it.

The route trusts the caller's confirmation that this exact PID/window is an
Agent-owned development-test window. macOS does not expose a general ownership
bit that distinguishes human and Agent-created windows, so this is an explicit
precondition, not an OS-verified provenance claim. A caller must not pass a
human, draft, shared-session, production, or otherwise unconfirmed window.

An `AXWindow` is moved directly. If the requested ID is an `AXSheet`, OCU only
moves its confirmed parent `AXWindow` and records both the requested sheet ID
and the parent ID. A missing, changed, or non-unique parent fails closed.
The receipt's `window_id` is the actual moved parent ID; use that exact value
for a later restore or release. A sheet's requested ID is evidence, not an alias.

## Display selection and geometry

Each call enumerates the current online displays and accepts exactly one built-in
display. That display must be online, active, awake, outside hardware and
software mirror sets, and report valid bounds. Zero, multiple, sleeping,
inactive, mirrored, or geometrically unconfirmed built-in displays fail closed.

The visible area is the current `NSScreen.visibleFrame` mapped to the matching
`CGDirectDisplayID`, so menu bar, Dock, and other system-reserved areas are not
treated as available geometry. The original complete AX frame is read before
any write. OCU persists a recovery record before the first AX position or size
write, then fits the complete live frame into that current visible area. The
initial AX and WindowServer frames must agree within the normal one-point
geometry tolerance; disagreement fails before any write. A window that is
already fully contained is left unchanged and still receives an owner-scoped
recovery record. Success requires a fresh
WindowServer read-back of the same PID, process start identity, and window ID
with the complete frame inside that area.

`right_display`, retired `agent_display`, a fixed display ID, a display name, a
relative screen position, or a cached coordinate is never used as a fallback.

## Recovery records

Records are stored under the user Application Support directory, one JSON file
per exact window, with mode `0600` and a cross-process window lock. Each atomic
replace is fully synced together with its parent directory before any AX write.
The fixed protocol-1 schema contains:

- task or connection owner
- PID and process start identity
- positive `window_id`, `parent_window_id`, and `requested_window_id`
- phase
- original, built-in display, and safe visible frames
- display ID, `is_builtin=true`, schema, and protocol version

`OPEN_COMPUTER_USE_TASK_ID` is the preferred stable owner across connections.
Without it, ownership is bound to the app-agent connection. A different task or
connection cannot restore or release the record.

The write phases are persisted before AX effects. An uncertain size or position
write is never replayed. OCU attempts to roll the same exact window back to its
original complete frame:

- `rolled_back`: the original frame was read back and the record was safely
  removed.
- `restore_uncertain`: the live window identity is known, but original geometry
  could not be confirmed; the record is retained.
- `identity_unknown`: PID, process start, AX window, or geometry cannot be
  confirmed; the record is retained.

Inspect the exact window before attempting a later restore. Do not retry an
unconfirmed write or reuse a `window_id` for another window.

The public identity is the WindowServer `CGWindowID` plus the kernel process
start time. Apple defines `CGWindowID` as a unique value within the user session
representing a window; macOS exposes no additional public birth or AX-generation
token that can be persisted across app-agent connections. PID reuse is rejected
by the process start identity, and an unresolved record blocks reassociation
with another placement until it is restored or released.

## Restore and release

`restore` and `release` for this route require the exact recorded `window_id`.
There is no app-level batch restore.

`restore` writes the original complete frame, verifies it on the same live
identity, and only then removes the record. A live uncertain window remains
registered. Restore resolves the exact WindowServer window in any Space so an
already-live window can be recovered without activating the app, switching
Space, or moving the pointer. Initial placement remains stricter: the first
binding must be on-screen and already wholly inside the physical built-in
display before OCU writes it. Successful restore and release receipts use
terminal phases `restored` and `released`; `restore_uncertain` and
`identity_unknown` remain non-terminal.

`release` only clears a record whose exact window is already gone or replaced.
A live window is refused: restore its original frame first. If the stale AX
lookup reports gone but the WindowServer inventory is live or unavailable, the
record is retained.

Use `keep` to observe without moving. A new placement refuses an unresolved
record for the same window, and a foreign owner is rejected before any write.

## Receipts

Placement and restore responses include a JSON receipt text item after the normal
snapshot text. `release` returns the receipt directly. The receipt uses
`open-computer-use.builtin-display-receipt/v1` and carries the operation,
result, owner, PID, process start, all three window IDs, phase, three frames,
display ID, `is_builtin=true`, and protocol version. Failure receipts use the
same schema and are attached to the tool error.

## Test-window rule

A development-test app must support hidden creation or direct creation on the
built-in display before an exact window ID is bound. Do not create a test window
on the current external Space and then move it in. The initial complete frame
must already be inside the built-in display bounds. The repository fixture accepts
`OPEN_COMPUTER_USE_FIXTURE_INITIAL_FRAME` plus
`OPEN_COMPUTER_USE_FIXTURE_NO_ACTIVATION=1` for this controlled path; it rejects an
initial frame outside the built-in display.
