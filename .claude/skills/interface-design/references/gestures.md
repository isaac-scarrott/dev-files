# Gestures

Prefer the installed drawer or sortable library, and scroll snapping for carousels. Every gesture also has a tap and keyboard route.

## Values

| Topic | Rule |
|---|---|
| Track | 1:1 with the pointer: no easing, spring or per-move re-render |
| Past an edge | `offset = over × size × 0.55 / (size + 0.55 × abs(over))`; `over` is the signed distance past it, `size` the element's length |
| Release to a snap point | Momentum-driven snapping only, dismissal included: `landing = position + (v / 1000) × 0.998 / (1 − 0.998)`; `v` is signed release velocity per second, in the same units and coordinates as `position`. Spring to the rest point nearest `landing`, starting at `v`. No separate flick threshold |
| Release on a value or target | Sliders, reordering, drop zones: commit the value or target at release, never a projected one |
| Cancellation | Never commits |
| Bounce | Up to 0.2, only when released with momentum |
| Dismissal | Leaves the way it entered |
| Test | Short flick, slow release, reversal, cancellation, catch mid-flight |

## Track

- After about 10px of travel settles the axis, capture the pointer and measure its offset from the element there, so nothing jumps. Capturing earlier swallows taps on buttons inside.
- Follow one `pointerId`; a second finger neither moves the element nor ends the drag.
- Set `touch-action` before contact; it names what the browser keeps: `pan-y pinch-zoom` on a horizontal swipe, `pan-x pinch-zoom` on a vertical handle, `none` only on fully custom surfaces.
- A scroll the browser owns can't become a drag midway. Drag a scrolling sheet by its handle, or use a library.

## Release

- Take velocity from the last few moves; a pause before lifting means zero.
- Check the spring's velocity unit: some want it divided by the remaining distance.
- A caught element tracks from where it is on screen.
- `pointercancel`, `lostpointercapture` before release, and Escape return it to its start.
- Under reduced motion, tracking stays; settle without bounce.

## Linked values

Derive the overlay's opacity and the page behind from the drag position. Separate animations drift.

## Holds

The fill is linear: it shows time. Letting go early empties it fast with ease-out. Commit when the fill completes.

## Symptoms

| You see | Cause | Fix |
|---|---|---|
| Dies after a few pixels on a phone | The browser claimed the pan and sent `pointercancel` | Correct `touch-action` |
| A click fires after a drag | Release counts as a tap | Suppress the click once the axis is settled |
