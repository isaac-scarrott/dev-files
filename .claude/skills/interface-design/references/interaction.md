# Interaction

## Rules

| Topic | Rule |
|---|---|
| Pressed cue | Every enabled pressable control has a static one, such as a darker fill |
| Focus | Keyboard focus stays visible |
| Hover (web) | Behind `(hover: hover) and (pointer: fine)`; colour or fill. If the house style lifts, move a child so the hit area stays still |
| Targets | Touch web 44px, iOS 44pt, Android 48dp; desktop aims for 40px, floor 24px. Grow the hit area, not the glyph. Hit areas don't overlap |
| Inputs | 16px on mobile web, or iOS zooms the page; zoom stays enabled |
| Waiting | Block duplicate writes at once; keep label, width and existing results; delay only the indicator. Roll back failed optimistic changes; keep drafts. Irreversible outcomes wait for the real response. Name waits after work really happening |
| Stability | Controls keep size and place as state changes |
| Overscroll, tap flash | `overscroll-behavior: none` in app shells only; hide tap flash only where a pressed colour exists |

## Controls

- Actions revealed on row hover also appear on `:focus-within`, and always show on touch. Reserve their space so the row doesn't reflow.
- When a label changes (Follow, Unfollow), stack both in one grid cell with `visibility: hidden` on the idle one. The wider, as translated, sets the width.
- Show success only after the operation resolves. "Copied" waits for the clipboard promise. A second click cancels the first reset timer.
- In a toolbar, delay the first tooltip and open its neighbours at once. Tooltips never carry the only name.
- Decorative fades and glows over controls take `pointer-events: none`.

## Forms

- Keep submit enabled until the request starts. Submitting an incomplete form shows what's missing and focuses the first error.
- Validate on blur or submit; once a field has failed, recheck it as it's corrected. Normalise spaces and dashes.
- Give messages a reserved line, or place them where they can't push the submit button.
- Set `autocomplete`, `inputmode` and `enterkeyhint`. Never block paste, including into one-time codes.
- A server failure keeps every value and says whether anything was saved.

## Overlays and focus

- Use the project's installed accessible primitive (Radix, Base UI, React Aria, native `dialog`) for menus, dialogs, comboboxes and drawers, and keep its focus handling.
- Dialogs take focus on opening; an editable combobox keeps it in the input. Escape returns focus to the trigger; an outside click doesn't. If the action deleted the trigger, focus the next item or the list heading.
- An overlay that fades out stops taking clicks and focus the moment it closes: `pointer-events: none` and `inert`, cleared on reopen.
- Escape closes only the top layer. Inner scrollers use `overscroll-behavior: contain`.

## Undo or confirm

| Action | Pattern |
|---|---|
| Reversible, even if it feels destructive | Do it now, offer Undo |
| Irreversible, one item | A dialog naming the item and consequence. The button repeats the verb: "Delete invoice" |
| Irreversible, wide effect | The same, with the count, plus typing the name |

## URL and Back

Anything worth sharing or returning to lives in the URL: tab, filter, sort, page, open record. Discrete steps push a history entry; typing in a search box replaces it. Back closes a full-screen mobile overlay and restores scroll position and filters.

## Wording

- Buttons name the outcome: verb plus object. One action keeps one name on the button, in the dialog and in the toast.
- An error says what failed, whether work is safe, and the next step. Codes go last.
- Empty states differ by cause: first use offers the first action, no results offers to clear filters, no permission says who can grant it, and failure offers retry.
- Say each thing once.
