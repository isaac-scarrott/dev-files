# Motion

## Values

Use the project's motion tokens where they exist.

| Topic | Rule |
|---|---|
| Whether | No motion is valid. Keyboard-triggered and constantly repeated actions are immediate |
| Press | Only an enabled, occasional, standalone button with no press treatment of its own adds `scale(0.97)`, 150ms ease-out, transition on the resting state. No scale on toolbar tools, rows, inline links, or under reduced motion |
| Anchored menu | 250ms in, 150ms out, ease-out, from its trigger; can reopen mid-close |
| Other durations | Under 300ms; edge-attached sheets up to 500ms |
| Curves | Ease-out `cubic-bezier(0.23, 1, 0.32, 1)`; on-screen movement `(0.77, 0, 0.175, 1)`; sheets `(0.32, 0.72, 0, 1)` |
| Entrances | From scale 0.9–0.97 with opacity 0, never scale 0 |
| Stagger | Product UI: none, or 30–50ms, 300ms total. Landing pages: one entrance, 80–100ms between groups. Never delay a usable control |
| Springs | Bounce 0 |
| Interruption | Start from the current on-screen value. State changes on the click. No `isAnimating` guards. Keyframes only for what can't be reversed |
| Properties | Named, never `all`. Transform and opacity first; profile exceptions on target hardware |
| Reduced motion | Keep the feedback, drop the travel |

## Whether to animate

Name its job: feedback, origin, state, continuity or explanation. If none fits, make the change instant. Data being read never moves for style.

If a requested animation fails this, say so and offer a static cue.

## Origin

- A menu, popover or tooltip scales from the side touching its trigger, including after it flips. Use the primitive's variable: `--transform-origin` in Base UI, `--radix-<component>-content-transform-origin` in Radix. Centred dialogs scale from the centre.
- Positioning transforms go on the wrapper and animated ones on the child, or one overwrites the other.
- Exits are quicker than entrances and leave together.

## Interruption faults

Test by closing at about 30% and 70% of the opening, then toggling five times in a second. It must end in the last click's state. Slow playback finds jumps; judge feel at full speed.

| You see | Cause | Fix |
|---|---|---|
| Snaps fully open, then closes | Keyframes begin at their first frame | A transition between two states, with `@starting-style` for entry |
| Restarts on every click | Changing `key`, or initial values applied again | Keep it mounted and change its state |
| Clicks ignored until it ends | A guard or disabled trigger | Remove it; retarget instead |
| New content waits for old to leave | Sequential exit, such as `mode="wait"` | Overlap them |
| Page dead after closing | A fading overlay still catches clicks | Release pointer events when closing starts |
| Vanishes or sticks after quick toggles | A stale timer or end event | Cancel it on each change; check current state before unmounting |
| Press snaps | Transition names `transform` while `scale` changes | Name the property that changes |

## Dropped frames

| When | Cause | Fix |
|---|---|---|
| Always | Animating size, position or margin | Transform; accordions may use height |
| During loading or navigation | Script-driven motion on a busy main thread | CSS or Web Animations |
| Motion's `x`, `y` or `scale` under load | Not accelerated before 14.2 | Upgrade, or animate the full `transform` string |
| Worse as content grows | Parent CSS variable updated each frame | Set the transform on the moving element |
| In hand-written React motion | State set every frame | Write to the ref's style |
| With shadow or blur | Repaint every frame | Fade a pre-shadowed layer; keep animated blur under 20px |
| 1px shift at start or end | Layer handoff | `will-change`, only once seen |
