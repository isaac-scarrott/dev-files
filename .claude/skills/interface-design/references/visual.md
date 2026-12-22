# Visual

Project tokens win. These settle what the project leaves open.

## Rules

| Topic | Rule |
|---|---|
| Contrast | 4.5:1 for text; 3:1 for large text and essential graphics. Measure on the rendered background, in each theme. Status never by colour alone |
| Edges | One per surface: a border for structure, or ring and shadow for elevation |
| Radii | Outer = inner + padding + outer border width, for even insets up to about 24px |
| Fonts | Operate and read: project or system sans. Decide: a chosen face with a reason |
| Eyebrows, numbered sections, card trios | Off unless the label or order carries information, or the user asks |
| Sections | No target count |
| Missing facts | Sample data inside a product view, labelled as sample. Claims, prices, people and proof only from the user |
| Heights | `dvh` for a fixed app shell, `svh` in a scrolling page |

## Layout

- Group with space first, then alignment, then a divider. Use a box only when the group is an object someone can select, move or open. A card inside a card means one of them should be space.
- The gap inside a group is clearly smaller than the gap around it.
- One thing leads. Blur or shrink the render: if two things compete, quieten one rather than enlarging the other.

## Type and colour

- Give each size a role. Try weight or colour before adding another.
- Tracking follows size: about −0.02em on display text, never tighter than −0.04em, 0 on body, slightly open on small capitals. Line height goes the other way: tight on headings, looser on body.
- `text-wrap: balance` for short headings, `pretty` for short descriptions.
- Monospace is for code and identifiers, not "technical" flavour.
- Give colour jobs: ground, text, action, selection, status. If the accent also decorates, it stops marking the action.
- On a coloured surface, tint secondary text from that surface.

## Symptoms

| You see | Cause | Fix |
|---|---|---|
| Nested corners pinch or bulge | Same radius on both layers | The radii rule, using resolved token values |
| Double line where rows or cards meet | Each draws its own border | One element owns the shared edge |
| Icon looks off-centre in a centred box | Uneven whitespace in the glyph | Move the glyph 1–2px and leave the hit area. If it's off everywhere, fix the `viewBox` |
| Icon heavier or lighter than its label | Stroke doesn't match weight | On a 24px grid, about 1.5px beside regular text, 2px beside medium or semibold |
| Selected icon changes size | Outline and filled glyphs differ | Same silhouette and slot for both |
| Photo dissolves into the page | Its edge matches the background | 1px inset outline: black at 10% in light, white at 10% in dark. Never tinted. Skip logos and cutouts |

## Dark theme

- Rebuild it, don't invert it: raised surfaces get lighter, because shadows barely show. Mark elevation with a white ring at about 8%.
- Lower the saturation of large fills, then measure contrast again.
- Set `color-scheme` so scrollbars and form controls follow. Give a native `select` an explicit background and text colour, or Windows can render it unreadable.
- Forced colours remove shadows, so a control outlined only by a ring needs a real or transparent border too.
