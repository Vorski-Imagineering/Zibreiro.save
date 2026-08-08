# day-horizon: a light-appearance scenario

Date: 2026-08-07

## Purpose

Every existing Zibreiro composition is dark-grounded. This adds the first light
one — `day-horizon` — inspired by a photograph of stippled altocumulus over
rolling green and gold farmland: pale blue sky, cold white cloud pebbling, a
warm cream light break above the horizon, a grey-mauve cloud shelf, and an
olive/gold land field below.

The composition takes its colour and tone from that photograph. Its structure is
deliberately not a landscape reproduction: it stays a soft-edged field painting
in the same family as the existing four, sharing their slow eased vertical
sweep.

## Scenario selection

`Scenario` gains a `mode` property alongside `slug` and `shaderValue`:

- `.night` — `originalForms`, `twoBands`, `warmCoolHorizon`, `stackedStrata`,
  `smokyCircle`
- `.day` — `dayHorizon`, `dayFog`, `dayFields`

Selection is exclusive: a light system appearance draws only `.day` scenarios, a
dark appearance only `.night` ones. macOS "Auto" appearance already flips at
sunrise and sunset, so following it gives day compositions by day and night
compositions by night without Zibreiro owning a clock, and it respects a user
who deliberately pins one appearance.

`smokyCircle` remains out of rotation (a separate, temporary exclusion); its
shader path and per-composition tuning stay intact.

The effective pool is therefore:

```swift
Scenario.allCases.filter { $0.mode == mode && $0 != .smokyCircle }
```

`day-fields` is the land, with the sky kept to a strip along the top and a broad
cloud shadow crossing the ground as its subject.

`day-fog` comes from a second photograph — a hillside under thick fog — and is
mostly a near-featureless pale field, with a treeline low in it and a warm band
of dry grass along the bottom. Its subject is visibility rather than form:
nothing travels across the frame, the fog thickens and thins once every 5 to 11
minutes, and the treeline dissolves and returns with it. It has its own grey and
rust palette families, since the blue-sky day families do not suit it.

It replaced `day-rifts`, which was three near-horizontal cloud strata shearing
past one another. That composition was removed as unwanted: with `day-horizon`
already giving the sky two thirds of the frame, a second sky-only composition
made the day rotation feel like weather and little else.

A fourth composition, `day-zenith`, was built and removed. It looked straight up
at a sheet converging on a point, rotating slowly. Rotation about a point
produces arcs whether or not the point is in frame, so it read as a circle no
matter how far the centre was pushed off screen, and mixing the grey-mauve slot
into its cloud turned it pink under the late-afternoon palette. It was also a
third cloud field, which added nothing next to the other two. `day-fields`
replaced it.

### Reading the appearance

`startNewComposition()` resolves the mode from the attached `MTKView`'s
`effectiveAppearance`, falling back to `NSApp.effectiveAppearance`, then to
`.night` if neither is available. It passes the resolved mode into
`makeComposition(mode:)`, which stays static and side-effect free.

The renderer's `init` also builds a composition before a view is attached; it
resolves the mode by the same fallback path.

Re-resolving per composition means an appearance change mid-session is picked up
at the next composition boundary rather than mid-paint.

## Palette

Palette selection becomes scenario-aware. The five existing dark families remain
for `.night` scenarios. Three new families serve `.day`:

- **cool morning** — blue-leaning sky, cold white cloud, green-dominant land
- **flat overcast** — desaturated grey-blue sky, warm-grey shelf, olive land
- **late afternoon** — warmer cream break, gold-leaning land, mauve shelf

Each is six entries in the existing slot order and receives the existing
±0.035 per-channel jitter. No change to palette plumbing beyond choosing which
family list to draw from.

The six uniform slots keep their names — they are wire slots, not semantics —
but the day branch reads them as:

| slot | day meaning |
| --- | --- |
| `baseDark` | sky blue |
| `deepRed` | cloud white |
| `ember` | cream light break |
| `ochre` | gold land |
| `bruised` | grey-mauve cloud shelf |
| `smokeGold` | dark green foreground |

A comment at both the Swift palette definition and the shader branch records
this mapping.

## Shader composition

A new `dayHorizon` branch in `pigmentFragment`. The photograph supplies colour
and tone only; nothing in the branch reconstructs its geometry. There is no
perspective compression, no field parcelling, and no hard boundary anywhere —
every element is a broad soft field with a deliberately wide transition, as in
the night compositions, so the result reads as weather remembered rather than a
landscape depicted.

- **Sky** — vertical gradient, pale blue at the zenith warming slightly toward
  the horizon.
- **Cloud** — two broad, low-frequency fbm masses drifting laterally at
  different rates. The smoothstep ranges are wide on purpose; narrowing them
  resolves the noise into individual clouds and the result stops being abstract.
- **Light break** — a broad warm bloom above the horizon whose centre wanders
  slowly, with a falloff wide enough to have no edge.
- **Shelf** — a hazy grey-mauve gradient settling toward the horizon.
- **Land** — two broad fbm fields of gold and green at the same scale as the
  cloud masses, so both halves feel like one painting.

The horizon itself is the widest blend in the composition, and is the main
reason the result reads as two fields meeting rather than as ground under sky.
It rides the same signed, eased 10–200 minute vertical sweep as the other
compositions.

### Motion

The horizon sweep is shared with the other compositions and is imperceptible
over the span of a minute by design — a full traverse takes 10 to 200 minutes.
The cloud masses therefore carry the visible motion: they cross the frame
laterally once every 5 to 12 minutes. Two frames 60 seconds apart differ by a
mean of 9.4/255 with 92% of pixels changing, which is enough to be seen without
being restless.

### The vertical flip, fixed

`outputFragment` indexed the pigment texture with `read()`, whose origin is
top-left, using `uv`, whose origin is bottom-left, so the pigment pass was
presented upside down. The four night compositions are close enough to
vertically symmetric that it had never been visible; a sky-over-land
composition is not.

The output pass now samples `float2(uv.x, 1.0 - uv.y)`. The night compositions
were composed by eye against the flipped presentation, so `pigmentFragment`
inverts `uv.y` — and `frag.y`, which drives the fine grain — for scenarios below
`dayHorizon`, leaving them unchanged. Verified by rendering all four (plus
`smokyCircle`) before and after: maximum per-channel deviation is 4/255 across
every one, which is exactly the blue-noise dither amplitude and follows from the
content being mirrored under a screen-indexed dither pattern. No compositional
difference.

Day compositions read `uv.y` as up, with no workaround.

### Uniform transport

The lateral cloud drift rate uses `motion.y`, currently reserved. No field is
added and `MemoryLayout<ZibreiroUniforms>.stride` stays 192, so the existing
`precondition` in `init` continues to hold. `ZibreiroUniforms.swift`'s comment on
`motion` is updated to record the new occupant.

## Tone

The shared `pigment()` helper applies a 1.35 density exponent tuned to keep dark
sRGB endpoints from collapsing. Applied to pale values it darkens and muddies
them, so the day branch does not use it: light fields mix directly with a
`smoothstep` interpolant.

Within the day branch only:

- vignette range softens from `mix(0.60, 1.06, …)` to `mix(0.88, 1.04, …)`
- the closing gamma is `pow(0.98)` rather than `pow(0.92)`, and the `1.15` gain
  is dropped

The output pass is unchanged. Its black-point mapping only affects the lowest
six sRGB codes, which a day frame reaches only in the darkest foreground.

## Testing

`Tools/validate_renderer.swift` currently asserts only that output is not black,
which a day frame passes trivially. Add:

1. A day-frame case that forces `dayHorizon` and asserts mean luminance falls in
   a daylight band (0.35–0.75). This catches palette slots wired into the wrong
   shader roles, which would otherwise render as a plausible but wrong image.
2. A night-frame case retaining the existing non-black assertion.
`makeComposition` accepts an optional scenario override so a specific scenario
can be forced; it defaults to `nil`.

The validator holds its own copy of the uniform struct and builds case uniforms
by hand, so it does not exercise `rotation(for:)` or the appearance resolution.
Those are covered by inspection only. A real unit-test target for the pool and
mode mapping is worth adding and is not part of this change.

## Out of scope

- Restoring `smokyCircle` to rotation.
- Any transition or cross-fade when the system appearance changes; the switch
  takes effect at the next composition boundary.
- Additional day scenarios beyond `dayHorizon`.
