# RICK design system

One set of tokens, one motion language, one tab indicator. New features use these. They do not invent their own spring, color, radius or tab control.

```
 Theme.swift            Motion.swift            DesignSystem/RickTabs.swift
 colors radii spacing   tiers -> roles          RickTabs, rickSwap
 type sizes glass       Reduce Motion inside    one indicator everywhere
        \                    |                     /
         +-------------------+--------------------+
                             |
        RickSegmented  SettingsTabBar  RickSwitch  ChoicePart  notch header
```

## Rules

1. New features must use these tokens and components.
2. Open slower than close. `reveal` waits and settles calm, `dismiss` is quick and firm.
3. Content swaps blur through behind the shape. The shape morphs, the content never slides under it unblurred.
4. One owner per animated property. If two modifiers animate the same value, delete one.
5. Reduce Motion lives inside the role, not at the call site. Reduce Transparency swaps glass for a solid surface.
6. Nothing is sized for one screen. Measure, derive from the container, and let long text scale or truncate.

## Tokens (`App/Views/Theme.swift`)

| Group | Names |
| --- | --- |
| Color | `rickSurface`, `rickSurfaceHover`, `rickSurfaceActive`, `rickWell`, `rickStroke`, `rickSolid`, `rickSolidRaised`, `rickTextPrimary`, `rickTextSecondary`, `rickTextTertiary`, `rickAccent`, `rickOnAccent`, `rickError`, `rickSuccess`, `rickWarning` |
| Radius | `RickRadius.chip` 6, `control` 8, `inset` 10, `card` 12, `panel` 20, `attach` 26, `pill` |
| Spacing | `RickSpacing.hair` 2, `xxs` 4, `xs` 6, `sm` 8, `md` 12, `lg` 16, `xl` 24 |
| Type | `Font.rickTitle`, `rickBody`, `rickRow`, `rickCaption`, `rickFootnote`, `rickGlyph`, `rickTabGlyph` and the rest, each a text style plus weight |
| Opacity | `RickOpacity.disabled`, `dimmed`, `pressed`, `wash`, `tint`, `edge`, `outline` |
| Size | `RickSize.hairline`, `tab`, `segment`, `notchTab`, `tabGap`, `iconButton` |
| Glass and shadow | `RickGlassLook`, `rickShadow`, `rickScrim`, `RickLiquid` |

## Motion (`App/Views/Motion.swift`)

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
| `.segment` | inside content, History, Time Travel, cards | track, equal cells, fills its container or hugs its labels when fixed |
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

`rickGlass(shape, tint:, interactive:)` is the one glass surface, with the hit backing, rim and scrim the non-key notch panel needs. Reduce Transparency swaps it for `rickSolidRaised`. The status pill runs on `RickMotion.Pill`: content fades out, shape and buttons morph together, content fades in, all on one clock. The pill dropping out of a closed notch (`DropGoo`, `RickMotion.Dictation`) is liquid: a blurred, alpha-thresholded `Canvas` layer of the notch's bottom edge, a strand and the pill's fused mass, which fuses where the pill straddles the notch, pinches to the strand as the gap opens, and lets go by itself, then meets and merges on the way home. It is a function of the shape's spring progress, with no clock of its own (`gooBlur`, `gooStrand`, `gooReach`, `gooPinch` are its only constants), only shapes pass through the filter so the content stays crisp, and the canvas is mounted only while the pill is still black.
