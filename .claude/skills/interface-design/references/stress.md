# Stress

Feed worst cases through the fixture, props or stubbed response, never by editing markup. Use values a real person or the schema could produce. A field with no limit anywhere is itself a finding. Keep any demo switch out of production.

## Worst values

Spread these over the first visible rows.

| Field | Try |
|---|---|
| Name | `Aleksandra Wiśniewska-Kowalczyk`, `Jo`, `王秀英`, `🦊 Fox`, right-to-left, missing |
| Email, URL, ID | 60+ characters without spaces; two that differ only at the end |
| Label, status | German compound, 30% longer translation, every status at once |
| Number | 0, 1, 1,284, negative, null, 99 becoming 100, a total in the longest currency format |
| Date | Now, future, years ago, near midnight in another timezone |
| List | 0, 1, page size plus one, 1,000 |
| Image | Missing, slow, very wide, very tall, dark logo on dark |
| Free text | 2,000 characters, line breaks, `<b>` and `&amp;` shown literally |

Then change the setting: 200% zoom, large text, dark, right-to-left if supported, scrollbars always visible.

## Overflow

| You see | Cause | Fix |
|---|---|---|
| Text pushes a button off the row | Flex or grid child won't shrink | `min-width: 0` on the text, `flex-shrink: 0` on the action |
| Avatar squashed to an oval | It shrinks with the row | `flex-shrink: 0` |
| Long email leaves its box | No break point | `overflow-wrap: anywhere` |
| Two items look identical | End truncation hid the difference | Truncate the middle, or wrap |
| Accents clipped | Tight line height with hidden overflow | Loosen it |
| "1 members" | Fixed plural | `Intl.PluralRules` |

Wrap what identifies an item. Truncate secondary text, with the full value reachable without hover. Never truncate amounts or dates.

## Layout shift

Replay with the cache off on Slow 4G at 390 and 1440px, watching neighbouring controls. Then submit errors, change labels and let counters tick. Movement someone just asked for is fine. Fix by making the final size known early; hiding or fading only masks it.

| What moves | Cause | Fix |
|---|---|---|
| All text, early | Fallback font has other metrics | Generated `size-adjust` fallback |
| Content below media | Unknown size | `width` and `height`, or `aspect-ratio` |
| List after loading | Skeleton differs from the row | Render the real row in a loading state |
| Section pushed down | Late banner or block | Reserve it, overlay it or server-render it |
| Results collapse on filter | Data cleared on refetch | Keep previous results |
| Page sideways when a dialog opens | Scrollbar removed | `scrollbar-gutter: stable` |
| Neighbours of a number | Proportional digits, or one more digit | `tabular-nums`, plus width for the longest |
| Header after hydration | Session or theme read on the client | Read it on the server |

Page scripts can't see shifts inside iframes, though field scores count them. Watch a recording for transforms and in-place text changes.

## Stalls

Repeat the slow action with CPU throttled and a full list. Separate waiting on the network from a blocked main thread; a spinner fixes neither. Virtualise or paginate long lists.

## Phone-only

| You see | Fix |
|---|---|
| Content under the notch or home bar | `viewport-fit=cover`, then `env(safe-area-inset-*)`; without the first, insets are 0 |
| Keyboard hides the bottom field (Android) | `interactive-widget=resizes-content` |
| Long press selects a button's label | `user-select: none` on controls only |
| Laggy taps | `touch-action: manipulation`; show feedback on press, commit on click |

Emulation can't prove sticky hover, input zoom, browser bars, keyboard, overscroll, safe areas or touch feel. List those as needing a phone.
