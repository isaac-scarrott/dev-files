# Native

Structure, navigation and controls come from the platform. Brand shows in tint, type and content.

| Need | iOS | Android |
|---|---|---|
| Top-level sections | Tab bar; sidebar on iPad | Navigation bar; rail or drawer when wide |
| Back | Left-edge swipe stays alive | System and predictive Back always work |
| Short side task | Sheet with detents | Bottom sheet |
| Colour | Semantic system colours, one tint | Material colour roles |
| Icons | SF Symbols | Material Symbols |

- **Layout**: choose structure by size class, not device model. Split view can be phone-width.
- **Insets**: backgrounds run edge to edge; controls stay inside safe-area and system-bar insets.
- **Text**: use text styles or `sp`. Check the largest accessibility size on iOS and 200% on Android. Rows grow; no fixed heights.
- **Keyboard**: the focused field and its action stay visible, following the keyboard's real frame, not a timer.
- **Haptics**: one per commit or detent, on the same frame as the visual, never alone.

## React Native and Expo

- Use native stack transitions, `formSheet` and native tabs before building any in JavaScript. Tabs don't slide.
- Reanimated and Gesture Handler for anything dragged or scroll-driven. In Reanimated 4, a two-state change needs only a CSS transition.
- Keep per-frame work in worklets on the UI thread, with no React state. Cross back once, at the end or a threshold: `scheduleOnRN(fn, ...args)` from `react-native-worklets` in v4, `runOnJS(fn)(...args)` in v3.
- Touch shared values outside render: `.get()` and `.set()`, or `.value` in older versions.
- Gestures that silently do nothing usually lack `GestureHandlerRootView` at the root.
- On Android, crossfade static layers instead of animating `elevation` or blur intensity.
- Extend small targets with `hitSlop`; set `pressRetentionOffset` so a drifting finger keeps its press.

## Evidence

A browser preview isn't native evidence. A simulator or emulator shows layout, themes, text size and navigation. Touch feel, haptics, frame rate, reach and real keyboard timing need a release build on the slowest supported device. Say which one you used.
