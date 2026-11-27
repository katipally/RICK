# RICK design system

One set of tokens, one motion language, one tab indicator. New features use these. They do not invent their own spring, color, radius or tab control.

```
 Packages/RickKit/Sources/RDesign  (the one source of truth)
 Theme.swift  colors (light, dark, Increased Contrast), type, radii, spacing, sizes, tones, ink, glass look, rickCard, empty state, header
 Motion.swift tiers -> roles, Reduce Motion inside, pill and drop clocks, Board draw-on, RickTiming
 Glass.swift  rickGlass, hitSurface, liquid scale
 RickButton.swift  RickButtonStyle
        |                         |                          |
   Rick app (one @_exported    RComputer Board overlay    RComputerNative
   import in App/Views/        (import RDesign)           cursor fill -> Rust agent cursor
   Theme.swift)                                           (start options "cursor.fill")
        |
   App/Views/DesignSystem: RickTabs, rickSwap, ScrollEdges; RickTextField, RickToggleStyle, SettingsComponents
```

`App/Views/Theme.swift` keeps only what is the notch's own: `NotchMetrics` and the `WidgetNode.Tone` to `RickTone` mapping. Every other app file sees RDesign through its one `@_exported import`, so a new app file needs no import. A package target imports `RDesign` itself. RDesign has no strings of its own: `RickEmptyState` and `RickSectionHeader` look their keys up in the main bundle, where the app's callers keep them. A package view localizes with its own `bundle: .module`, as the Board does.

## Rules

1. New features must use these tokens and components.
2. Open slower than close. `reveal` waits and settles calm, `dismiss` is quick and firm.
3. Content swaps blur through behind the shape. The shape morphs, the content never slides under it unblurred.
4. One owner per animated property. If two modifiers animate the same value, delete one.
5. Reduce Motion lives inside the role, not at the call site. Reduce Transparency swaps glass for a solid surface.
6. Nothing is sized for one screen. Measure, derive from the container, and let long text scale or truncate.
7. No view outside RDesign declares a raw color, font, spacing, radius, duration or frame size. `TokenLintTests` (RDesignTests) enforces it: a literal that is not on `TokenLintAllowlist.txt` fails, and a fixed one must leave the list.
8. Every color role has an Increased Contrast value, resolved by `NSColor.rick(light:dark:lightHigh:darkHigh:)`, so no view reads `colorSchemeContrast` for color. Text holds 4.5:1 (large text 3:1) and strokes 3:1 under Increased Contrast.
9. One component per job (catalog below). A second look for the same job is a bug, and a component needs two real users.
10. Settings: every `settings.json` key has exactly one home in `SettingsIndex` (App/Views/SettingsIndex.swift), and `SettingsIndexTests` fails on a key with no home. A setting lives where its feature lives (memory learning beside Memory, the iPhone link in Connections), else on the Settings tab for what the person is trying to do: General (how Rick shows up and runs), Brain (what it thinks with and spends), Voice (talking and hearing), Privacy (what it may do, then what it sees, then what it keeps). Pages are built only from `SettingsSection`, `SettingsRow`, `SettingsToggle`, `settingsFootnote`, `StatusLabel` for state and `RickEmptyState(inline:)` for an empty list.

## Tokens (`RDesign/Theme.swift`)

| Group | Names |
| --- | --- |
| Color | `rickSurface`, `rickSurfaceHover`, `rickSurfaceActive`, `rickWell`, `rickStroke`, `rickSolid`, `rickSolidRaised`, `rickTextPrimary`, `rickTextSecondary`, `rickTextTertiary`, `rickPlaceholder` (field placeholders, AppKit ones through `NSColor(.rickPlaceholder)`), `rickAccent`, `rickLink`, `rickOnAccent`, `rickError`, `rickSuccess`, `rickWarning`, `rickCodeText`, `rickIdentity(hue:)` |
| Tone | `RickTone` `neutral`, `success`, `warning`, `error`, `accent`: one `color` and `symbol` per meaning, for settings, status labels and (through `WidgetNode.Tone`) cards |
| Ink | `RickInk.red`, `orange`, `yellow`, `green`, `blue`, `purple` (Okabe-Ito, apart for color vision deficiencies) and `RickInk.halo`, the dark edge Board ink draws on any content |
| Radius | `RickRadius.chip` 6, `control` 8, `inset` 10, `card` 12, `panel` 20, `attach` 26, `pill` |
| Spacing | `RickSpacing.hair` 2, `xxs` 4, `xs` 6, `sm` 8, `md` 12, `lg` 16, `xl` 24 |
| Type | `Font.rickTitle`, `rickBody`, `rickRow`, `rickCaption`, `rickFootnote`, `rickGlyph`, `rickTabGlyph`, `rickInputGlyph` (composer and attach button glyphs) and the rest, each a text style plus weight |
| Opacity | `RickOpacity.disabled`, `dimmed`, `pressed`, `wash`, `tint`, `edge`, `outline` |
| Size | `RickSize.hairline`, `tab`, `segment`, `notchTab`, `tabGap`, `closeButton` 24 (the drawn box of a close or remove x), `minHit` 28 (the least pointer target), `hitTarget` 44 (a primary action), `rule` 2 (a step connector or quote bar), `track` 4 (a slider or progress track), `emptyPane` 180 (the least height of a pane's full empty state) |
| Glass and shadow | `RickGlassLook`, `rickShadow`, `rickScrim`, `RickLiquid` |
| Notch geometry (app) | `NotchMetrics` in `App/Views/Theme.swift`: closed notch, corners, tray, pill, composer, `minClosedHeight` 30, `notchOverlap` 4 |
| Panel sizes | `NotchMetrics.Panel`: `widthShare` 0.4 of the display; `homeMinWidth` 480; Chats `chatsWidth` 540...680, `chatsHeightShare` 0.42 in `chatsHeight` 300...480; other tabs `paneWidth` 560...700, `paneHeightShare` 0.48 in `paneHeight` 380...560; setup `onboardingWidth` 520...680, `onboardingHeightShare` 0.62 in `onboardingHeight` 420...640; `homeBodyPad` 24; `closeZoneInset` 48 x 44, `clickZoneInset` 8 |
| Timing | `RickTiming`: `hoverOpen` 0.28s, `hoverOpenCompact` 0.65s, `openGrace` 0.6s, `taskDoneHold` 6s, `rebuildDebounce` 0.5s, `copiedHold` 2s (a Copy button's Copied) |

### Increased Contrast

```
 appearance              resolves to
 aqua / darkAqua         light / dark
 high-contrast aqua      lightHigh       (System Settings > Accessibility > Display > Increase contrast)
 high-contrast dark      darkHigh
```

The high-contrast values raise text (primary 1.0, secondary 0.9, tertiary 0.84 white in Dark), spread the surface steps, lift `rickStroke` from 0.10 to 0.5 so edges stay visible, and deepen `rickScrim` (0.55 to 0.78) and the body fade's glassy bottom (0.32 to 0.75). `rickGlass` draws a `rickStroke` edge under Increased Contrast. `rickAccent` and `rickLink` are the system accent, which has its own high-contrast value; `rickNotch` is already black and `rickOnAccent` white; `rickHit` is never seen; `RickInk` hues stay and the halo goes nearly opaque. Measured over glass that reads mid gray on a white wallpaper, every text role holds 6.6:1 or more on every surface under Increased Contrast, and 4.6:1 even where the glass reads white.

Panel sizes are a share of the display clamped to a range, never a fixed size. The live chat hugs its content between its minimum and the display's limit.

### Where the closed notch rests

```
 camera notch (safe area top > 0)  -> rests on the camera housing, always
 menu bar strip on this display    -> a notch drawn into the strip
 no strip (auto-hidden menu bar,   -> the compact handle (NotchVisibilityPolicy.compactHandleSize);
   display without the menu bar,      the window shrinks to it, so nothing covers app content;
   fullscreen Space) or fullscreen    while a pill is out it grows to the pill's canvas, and only
   content edge to edge               the pill's shape takes clicks
```

The strip is `frame.maxY - visibleFrame.maxY`, read again on every display, Space, fullscreen, activation and menu bar change. Settings > General > Notch chooses the displays (`notch_displays`), whether hover opens (`notch_hover_opens`) and the Open Rick shortcut (`summon_shortcut`).

## Motion (`RDesign/Motion.swift`)

Five spring tiers, then roles that pick one and carry their own Reduce Motion substitute.

| Tier | Spring | Feel |
| --- | --- | --- |
| `tight` | duration 0.14, bounce 0 | no overshoot, a press under the pointer |
| `responsive` | 0.32, 0.25 | small give, lands on a segment or tab |
| `elastic` | 0.42, 0.38 | visible give, a release |
| `expressive` | 0.48, 0.48 | a resolved action, once per interaction |
| `calm` | 0.5, 0.2 | opening large surfaces |

| Role | Moment | Spring | Reduce Motion |
| --- | --- | --- | --- |
| `press` | touch-down | tight | tight, and the control dims instead of shrinking |
| `release` | pointer lifts | elastic | short spring, no overshoot |
| `snap` | lands on a segment, tab or place | responsive | short spring |
| `morph` | a card changes size or form | 0.4, 0.2 | short spring |
| `value` | a number people read moves | 0.35, 0 | short spring |
| `reveal` | appears, waits 0.14s for the outgoing stage | calm | 0.2s ease-out |
| `dismiss` | leaves | 0.3, 0.08 | 0.18s ease-in |
| `success` | a resolved action lands | expressive | 0.24s ease-out |
| `swap` | content replaced in place | `blurReplace` transition | opacity |
| `budOut`, `budHome` | a bubble leaves or returns | 0.62 / 0.5 | ease-out / ease-in |

`RickMotion.DrawOn` is the Board's ink clock: the stroke runs out in 0.35s, then the arrow head and words fade in over 0.2s. Under Reduce Motion ink shows fully drawn.

Use roles through `rickAnimation(.role, value:)`, `rickPress(_:)` and `RickMotion.animation(_:reduceMotion:)`. The moving edge of a stretching shape uses `RickMotion.edge(leading:reduceMotion:)`.

Older names still compile and now point at a tier:

| Name | Now |
| --- | --- |
| `panel` | morph spring |
| `content` | value spring |
| `micro` | tight |
| `page` | responsive |
| `flip` | morph spring |
| `tick` | linear 1s, a countdown step |

## RickTabs (`App/Views/DesignSystem/RickTabs.swift`)

```
 track  ( [ Home ]   History     Time     Settings )
              ^
              glass capsule, two edges on two springs

 leading edge:  tight       ---->|
 trailing edge: responsive     ------->|   it stretches across, then gathers in
```

```swift
RickTabs(items, selection: $selection, style: .segment)
RickTabs(items, selection: $tab, style: .header, gapAfter: .history, gapWidth: cameraGap)
```

| Style | Where | Behavior |
| --- | --- | --- |
| `.segment` | inside content, History, Routines, cards | track, equal cells, fills its container or hugs its labels when fixed |
| `.bar` | Settings | track, unselected cells collapse to icons when labels do not fit |
| `.header` | notch header | no track, compact cells, optional camera gap the capsule travels across |

- Ink flips under the capsule's own edge, from a masked copy of the labels.
- Hover tints a cell on the press spring. Arrow keys move the selection when focused. Every cell is a button with a label and the selected trait.
- Widths are measured. Long titles use one line and scale to 0.8, then truncate.
- `SettingsTabBar` and `RickSegmented` are thin wrappers over it.

## rickSwap

```
 old body --blur out, fade (dismiss)-->
                                        new body --blur 6 to 0, fade, slide 16pt (reveal)-->
```

```swift
ZStack {
    body(for: tab).rickSwap(tab, forward: newIndex > oldIndex)
}
```

Put it on a tab body inside a container that stays. Under Reduce Motion both sides only fade.

## RickSwitch

`RickToggleStyle` draws the switch. The thumb's leading edge crosses on `tight`, the trailing edge follows on `responsive`, the track fill uses `snap`.

## rickGlass and the pill

`rickGlass(shape, tint:, interactive:, shadow:)` is the one glass surface, with the hit backing, rim and scrim the non-key notch panel needs. Reduce Transparency swaps it for `rickSolidRaised`. `shadow: false` is for glass that fills its own window (the Board's chips and Clear pill), whose edge would cut the shadow off. The status pill runs on `RickMotion.Pill`: content fades out, shape and buttons morph together, content fades in, all on one clock. The pill dropping out of a closed notch (`DropGoo`, `RickMotion.Dictation`) is liquid: a blurred, alpha-thresholded `Canvas` layer of the notch's bottom edge, a strand and the pill's fused mass, which fuses where the pill straddles the notch, pinches to the strand as the gap opens, and lets go by itself, then meets and merges on the way home. It is a function of the shape's spring progress, with no clock of its own (`gooBlur`, `gooStrand`, `gooReach`, `gooPinch` are its only constants), only shapes pass through the filter so the content stays crisp, and the canvas is mounted only while the pill is still black.

## Outside the notch

```
 Board overlay (RComputer/Board)            agent cursor (Rust, Driver/crates/cursor-overlay)
 chips + Clear pill: rickGlass, forced Dark  fill = Color.rickNotch, sent as sRGB bytes in
 Rick buttons, rick fonts, spacing, radius   rick_computer_start's "cursor.fill"; the halo and
 ink: RickInk + halo, RickMotion.DrawOn      glow follow the fill; Reduce Motion from the system
 strings: bundle .module (RComputer)
```

The Board's chips and pill force Dark like the notch, because the glass scrim is dark. Hit targets there are at least `RickSize.minHit`.

## Components

| Job | Component | Where | Notes |
| --- | --- | --- | --- |
| Close, dismiss or remove x | `RickCloseButton(Text, filled:)` | RDesign | `closeButton` 24 box, `filled` adds a surface disc; takes the caller's color |
| Pointer target | `rickHitTarget(_:)` | RDesign | the whole frame takes clicks, and a clear backing overhangs it to at least `minHit`, then toward `side` (`hitTarget` for a primary) by at most half of `RickSpacing.sm` per edge, so neighbors 8pt apart meet and never cross; layout and drawing unchanged. Every `RickButtonStyle` applies it; a `.plain` button puts it inside its label. Rows in a dense list are left as they are: they already tile the list |
| Section header | `RickSectionHeader(title:size:isExpanded:actionTitle:action:)` | RDesign | uppercase caption semibold; `.compact` is footnote (mention menu); `isExpanded` makes it a disclosure (History Archived) |
| Disclosure glyph | `RickChevron(open:)` | RDesign | `chevron.forward`, rickGlyph, tertiary, turns down while open, mirrored right to left |
| Disclosure group | `RickDisclosureStyle`, `SettingsDisclosure` | App/Views/SettingsComponents | label then trailing chevron; `SettingsPage` sets it for every `DisclosureGroup` inside |
| Removable chip | `RickChip(remove:onRemove:content:)` | App/Views/DesignSystem/RickChip | capsule on `rickSurface`, color from the caller (attachments, routine grants) |
| Empty state | `RickEmptyState(symbol:title:message:...)`, `RickEmptyState(inline:)` | RDesign | full pane, or one footnote tertiary line inside a section or card |
| Loading | `ProgressView().controlSize(.small)` | system | the one spinner; a label beside it is `settingsFootnote`; the pill's shimmer is only for Rick's own work |
| Inline error or state | `StatusLabel(text:tone:)` | App/Views/SettingsComponents | glyph and sentence in a `RickTone`; a change that failed goes to `SettingsBanner` |
| Missing grant | `AccessNeeded`, `AccessWatch` | App/Views/AccessNeeded | closed pill `.access` with Open System Settings, and a warning note under the reply that needed it; clears when the grant returns. Screen Recording is named from the system preflight plus a failed screen-reading driver step, never from a step's words. Grants are read again on Rick or any app coming to the front, the `com.apple.accessibility.api` notice and a failed computer step (`ComputerPermissions.stepFailed`); a 30 s read runs only while a grant is missing |
| Offline | `ErrorBanner` tone, Chats empty state | App/Views/HomeView, ChatsTabView | the closed pill's `wifi.slash` and `RickTone.warning`: a model that needs the network waits, on-device work carries on |
| Note under a reply | `ReplyNote(_:symbol:tone:)` | App/Views/HomeView | a warning or error in its `RickTone`; where Rick stopped stays tertiary |

Right to left: `offset` and rotation are not mirrored by SwiftUI (only layout and, on macOS 14 and later, a custom `Shape`'s path are), so positions inside `RickTabs` and the switch are offsets from the leading edge mirrored with `layoutDirection`, `rickSwap` and `rickKept` slide from the mirrored side, and `RickChevron` turns the mirrored way.
