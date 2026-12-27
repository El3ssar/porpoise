# Porpoise design system

Porpoise is a dense native file workspace: location, filenames and selection come first. Preserve its AppKit rendering, split-pane workflow and ordinary Mac file commands. A special presentation must retain a clear route to normal file management.

## Color and materials

- `Sources/Porpoise/Theme/Tokens.swift` owns the native system-color, spacing, type and radius scales.
- `Theme.swift` maps semantic roles through the user's native/custom appearance preferences. Never replace existing theme choices with a hard-coded palette.
- Glass is the default for new settings. An explicit macOS choice keeps system colors and the user's accent. Stored palettes keep their original names and roles.
- Text uses semantic primary/secondary roles. Selection, focus, errors and status always have a shape, label or action as well as color.
- Materials belong to chrome, navigation and inspector surfaces; file content remains a readable working surface.
- Active and inactive windows are distinct states. Never “repair” inactive-window dimming from a background screenshot.

## Writing a theme

Choose **Settings › Appearance › Export Theme** with Glass selected for a full working document.
To change only a few values, save the following as UTF-8 JSON and use **Import Theme**.

```json
{
  "version": 2,
  "name": "Reading",
  "extends": "Glass",
  "metrics": { "rowHeight": 40, "duration.fold": 0.18 },
  "options": { "tabs": "underline", "rows": "striped" },
  "light": { "colors": { "text": "#28231b" } },
  "dark": { "colors": { "text": "#fff7eb" } }
}
```

A parent is Glass or a design already in your library. Objects merge by key, including individual colors in each variant.
Arrays replace the entire inherited array. Import resolves the parent once. Export includes the resolved values for both
appearances, so the recipient does not need your parent theme. Duplicate names receive a suffix. The library stores up to
16 user designs. Each file and its expanded export must fit in 64 KiB.

| Key | What it controls |
| --- | --- |
| `metrics` | Dimensions and type sizes in points, angles in degrees, density and motion multipliers. Keys such as `radius.card`, `spacing.m` and `duration.fold` are literal strings. Durations are in seconds. |
| `options` | Presentation choices such as separate or inline paths, sidebar or toolbar settings navigation, flat or frosted controls, and gradient, solid or outline selections. |
| `symbols` | Porpoise icon names mapped to SF Symbol names. A missing symbol falls back to the original icon. |
| `light`, `dark` | Semantic `colors` as `#RRGGBB`, `gradients` with two to eight colors, `opacity` fractions, and at most eight radial `lights`. Positions are fractions from the upper left. Radius is relative to the shorter side. |

The [example](Example.theme.json) changes composition, typography and motion together. The authoritative
[metric ranges and option lists](../Sources/PorpoiseCore/DesignTheme.swift) and
[complete Glass document](../Sources/PorpoiseCore/GlassDesign.swift) define the vocabulary.
Use `DesignTheme.decode` for files. The loader rejects unknown keys, unsupported versions and out-of-range values before
applying a design. The format has no commands, callbacks, external resources, or paths to load.
Classic palette JSON and KDE files still use their original importers.

Views consume semantic values through `DesignStyle`, `Theme`, `Tokens` and `Motion`. A component can change presentation
while retaining the same controllers, actions, selection and keyboard focus order for its layout. Respect explicit user
preferences and system accessibility overrides. Keep theme names out of layout and event handling.

## Type and layout

- Use Tokens fonts and space/radius scales, preserving the user's font and density choices.
- Keep related controls on shared baselines and column edges. Native controls take their intrinsic size; wrapping content owns enough height to remain readable.
- Compact file panes are supported states. Preserve a usable editable field, then consolidate secondary options into one labeled menu.
- Invalid input gets a separate feedback line; long recoverable errors retain full selectable text in a bounded scroll area.
- Long filenames truncate with the full value available. Metadata can scroll; previews shrink with available height.
- Respect the system scrollbar preference. Layout against the scroll view's actual content area.

## Interaction and accessibility

- A view-mode command must visibly produce that view. Applications Library and ordinary files have explicit local entry points.
- Tabs always preserve reachable New Tab, All Tabs and the active/focused context after resizing. Deliberate wheel scrolling remains possible.
- Every custom control implements mouse, keyboard, visible focus, label/value and an accessibility action that does the advertised job.
- Selection, preview and Open are separate actions. Applications are still manageable files.
- Keep playback controls available without hover. Keyboard traversal reaches Play and seek; seek has time-based keys and an accessible time description.
- Preserve the native responder-chain protection for text editors and the terminal. File commands must not act on files while the user is editing text.
- Empty/loading/offline/error/recovery states identify the location, explain the next action and retain access to details.

## Settings

- Common appearance, icons, fonts and density precede theme/palette customization.
- Search/index and automation remain discoverable. Terminal ANSI colors and custom sign-in registration use explicit disclosure.
- Moving a control does not rename its stored preference or erase the user's configuration.

## Motion and performance

- Use the existing Motion/Animator policy, honoring Reduce Motion. Never delay input to finish an animation.
- Rendering consumes prepared rows and identities; it does not resolve file paths or enumerate folders.
- Preview discovery and search readers have bounded ownership and cancellation. Closing a tab ends its work.
- Keep frame submission, actual presented frames, debug timings and optimized measurements distinct.

## Finish proof

Use isolated fixtures and current key-window light/dark captures. Check compact panes, short windows, large tab sets, long names/errors and all Settings pages. Verify Increase Contrast, Reduce Transparency/Motion and Always scrollbars without changing normal user preferences. Unit geometry and accessibility-contract tests complement actual input and visual review; they do not replace attended VoiceOver or presented-frame measurements.
