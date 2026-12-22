---
name: interface-design
description: Load before designing, building, fixing or reviewing any web or native UI, even one button, menu or hover style. Covers layout, type, colour, UI copy, forms, accessibility, animation and gestures. Also when UI looks flat or generic, feels slow, jumps, sticks, breaks on a phone or with real data, or must match a mock. Also for page-diagnose, to measure a page or Paper frame against similar sites, house rules or an earlier run, or to run its evals.
---

**Authority**: the user's ask, then project, platform, this skill. First read any project UI skills and design docs that apply (such as `storefront-design`, `ui-consistency`, `tailwind-hygiene`, `react-component-api`). If one sets a process, follow it and use only these references. Artifact and chart skills keep their output contracts.

|Reference|Read when|
|---|---|
|[direction](references/direction.md)|Composing a new screen or landing page, replacing a look, fixing generic-looking work, matching a mock, comparing alternatives|
|[visual](references/visual.md)|Layout, spacing, type, colour, surfaces, images or icons change or are judged|
|[interaction](references/interaction.md)|A control, its hover or pressed state, a form, overlay, navigation, focus, async action or UI wording is involved|
|[motion](references/motion.md)|Anything animates, might animate or animates badly, including transitions, press effects, standalone buttons and anchored menus|
|[gestures](references/gestures.md)|Anything is dragged, swiped, flung or held; read motion too|
|[native](references/native.md)|iOS, Android, React Native or Expo|
|[stress](references/stress.md)|An audit; a new screen before hand-back; overflow, layout shift, stalls or phone-only faults|
|[page-diagnose](page-diagnose/USAGE.md)|Measuring a URL or Paper frame, comparing measured runs, house-rule checks, its evals. Not for comparing screenshots|

For each page-diagnose operation, go straight to its `USAGE.md` and use its completion checks. Apply the steps below to any remaining design, build or review work.

1. **Locate.** Read the nearest finished example, tokens and data shape. Reproduce a reported fault first. *Done when* you can name the surface, its one job, how often it's used and what must not change.
2. **Choose.** Read every reference whose row matches. Take one direction; compare alternatives only when asked or a real choice needs it. *Done when* you can name the references you read, and each requested outcome maps to a visible state or action.
3. **Make or inspect.** Use project primitives and real content. Reviews change no files. *Done when*, building: every outcome exists in the requested medium, in each reachable state (loading, empty, error, interrupted), holding its longest and emptiest real value. Reviewing: every requested outcome has evidence or a named access gap.
4. **Check** the latest render: replay the changed path by keyboard and touch as applicable; interrupt whatever moves. A still can't prove timing or focus.
   - **Sizes**: always the reported size, then the project's list. Without a list: a component at its tightest real container, a page at 390 and 1440px, plus 320px if anything could overflow. Native: shipped device classes.
   - *Done when*, building: each outcome has evidence newer than the last edit, and each in-scope failure is fixed and rechecked, however many rounds, or listed with its blocker. Taste polish: at most three passes, ending when one doesn't beat the last; ship the best.
   - *Done when*, reviewing: findings ordered by user impact, each with location, reproduction and smallest fix; seen kept apart from inferred; evidence limits stated.
5. **Hand back** what changed, what was checked, what needs a real device. On a general preference or repeated correction, offer one reasoned rule for the project's design doc; write it only on a yes.
