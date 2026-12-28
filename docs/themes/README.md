# Create a Porpoise theme

Change the accent, give file names more space, or try a different tab style. You can start in **Settings → Appearance** and share a single JSON file. No build tools are needed.

[Try an example](#try-a-theme) · [Write a theme](#write-a-theme) · [Color palettes](#colors-and-effects) · [Component options](#component-options) · [Measurements](#measurements-and-motion) · [JSON schema](porpoise-theme.schema.json)

## Try a theme

1. Save [Selection study](examples/selection.theme.json) as a plain `.json` file. On GitHub, use **Download raw file** on the file page.
2. Open **Porpoise → Settings → Appearance** and choose **Import Theme…**. Select the file. The new design takes effect immediately.
3. Choose **Light** in Appearance, then select a file in a browser window. Repeat in **Dark** to see how the selection color changes. Choose **Match macOS** to follow your Mac.
4. Switch back anytime using **Design**. Choose **Classic** for the earlier look and your saved palette, or **Glass** for the default on new installations.

For a bigger change, try [Layout study](examples/layout.theme.json). It changes tabs, list rows, spacing, navigation icons and the background. Both studies are editable examples.

## Customize and share

- **Start a copy.** Select Glass and choose **Duplicate…**. Editing Glass also makes a copy automatically. Editing a saved design updates it directly.
- **Adjust the design.** Try **Pane spacing**, **Row scale** and **Component Styles**. These apply to both appearances. Under **Colors**, edit each appearance separately. Changing Selection here also sets both selection gradient stops to the chosen color.
- **Send one file.** Choose **Export Theme…**. Share that JSON together with a screenshot of each appearance and the Porpoise version you tested. Use sample folders and check the screenshots for private details.
- **Keep a backup.** The library holds 16 user designs. Reimporting a name already in use adds a suffix such as “Copy”. **Rename…** and **Remove…** manage saved designs. Removing one leaves exported files on disk.

Use **Export Theme…** for public downloads. **Share all appearance settings** is a separate backup workflow that can include personal settings and terminal commands.

## Write a theme

Save this text as `selection.theme.json` in a plain text editor. It is the same file used in the exercise above.

```json
{
  "version": 2,
  "name": "Selection study",
  "extends": "Glass",
  "options": { "selection": "solid" },
  "light": {
    "colors": { "selection": "#146151", "selectionText": "#ffffff", "accent": "#146151" }
  },
  "dark": {
    "colors": { "selection": "#226d61", "selectionText": "#ffffff", "accent": "#81e2c3" }
  }
}
```

With a base design you need just three fields, `version`, `name` and `extends`. Add only the changes you want. To see every current value, choose Glass and export it, or inspect the [built-in Glass source](../../Sources/PorpoiseCore/GlassDesign.swift).

| Field | What to supply |
| --- | --- |
| `version` | The number `2`. |
| `name` | A display name of 1–64 characters, at most 256 UTF-8 bytes. Avoid control characters and leading or trailing whitespace. |
| `extends` | Optional. Use `Glass` or the exact name of a saved version 2 design. Classic and color palettes cannot serve as parents. |
| `light`, `dark` | The [colors and effects](#colors-and-effects) for each appearance. |
| `options` | [Component styles](#component-options) from the choices Porpoise supports. |
| `metrics` | [Measurements and motion](#measurements-and-motion) shared by both appearances. |
| `symbols` | [Icon roles](#symbols) mapped to SF Symbols. |

Porpoise merges objects by key. In the example, `light.colors.text` comes from Glass while `light.colors.accent` comes from the file. Arrays replace whole arrays. Supply all stops for a gradient, or use `"lights": []` to remove inherited lights. An empty object leaves inherited keys in place.

The app resolves the base once at import. Later edits to the base leave your copy unchanged. Export writes the complete design without `extends`, so recipients can use it even if they don't have your base. For a standalone design, start with an export and keep all sections. The importer supplies defaults for fields added since the first version 2 files.

### Check the file

Associate [porpoise-theme.schema.json](porpoise-theme.schema.json) with `*.theme.json` and `*.palette.json` in your editor. The schema uses JSON Schema Draft 2020-12. For example, save the schema in your workspace root and add this to [VS Code workspace settings](https://code.visualstudio.com/docs/languages/json#_mapping-to-a-schema-in-the-workspace).

```json
{
  "json.schemas": [
    {
      "fileMatch": ["*.theme.json", "*.palette.json"],
      "url": "./porpoise-theme.schema.json"
    }
  ]
}
```

Keep `$schema` out of the theme itself. Porpoise rejects unknown design fields, `null`, unsupported versions and out-of-range values. Use plain UTF-8 JSON with no comments or trailing commas. Choose a regular file. Porpoise rejects symbolic links. The import and its expanded export must each fit in 64 KiB.

The schema checks the file's structure and values. The app also checks byte limits, the installed parent and the final merged result. A name with combining characters can count differently in a JSON validator and in Porpoise. If an import fails, check those limits and the exact spelling of the parent first.

## Colors and effects

Each appearance has four groups of settings. Use six hexadecimal sRGB digits per color, such as `#146151`. The leading `#` is optional on input. Alpha belongs in `opacity` or a light's `alpha` field.

### colors

The first twelve roles also form a [Classic palette](#classic-palettes). The last six are extra design colors.

| Role | Used for |
| --- | --- |
| `windowBackground` | Solid window color and fallback behind the workspace |
| `viewBackground` | Main file surface |
| `alternateRow` | Alternating rows when striping is enabled |
| `selection`, `selectionText` | Solid selection fill and text on selected items |
| `text`, `secondaryText` | Names, labels and quieter information |
| `accent` | Emphasis and outlined selections |
| `panel`, `sidebar` | Supporting panels and the Places sidebar |
| `hover` | Pointer feedback |
| `folderTint` | Folder color when using the theme color preset |
| `border`, `shadow`, `frost` | Edges, shadows and the tint of frosted surfaces |
| `scrim`, `panelScrim`, `previewScrim` | Shading behind sheets, auxiliary panels and Quick Preview |

### gradients

`window` and `selection` each take an ordered array of 2–8 colors. The window uses `options.backdrop` and `metrics.backdropAngle`. Selections use `options.selection` and `metrics.selectionAngle`. If changing the solid selection color seems to have no effect, check whether you are seeing a gradient. To change it, override `gradients.selection` too.

### opacity

Use numbers from 0 (transparent) to 1 (opaque). `top` and `bottom` control the frosted fill. `border` and `shadow` control its edges and shadow. `scrim`, `panelScrim` and `previewScrim` control their respective overlays.

### lights

A gradient backdrop can include up to eight radial lights. Every light needs all five fields. The coordinates `x` and `y` run from 0 to 1 across and down the window. `radius` is 0.01–2 times its shorter side. `alpha` is 0–1 at the center and fades toward the edge. `color` uses the same hex format as the palette. See [Layout study](examples/layout.theme.json) for a light backdrop with one glow and a dark backdrop without it.

### Classic palettes

With Classic selected, use **Palette** to choose system colors or a saved color scheme. **Follow system** lets you pair a light palette with a dark one. **Export Theme…** saves the current palette only. **Import Theme…** loads older Porpoise palette JSON and KDE `.colors` files into the **Custom** palette. Export any existing Custom palette you want to keep before replacing it.

A [Classic palette JSON file](examples/contrast.palette.json) has exactly four top-level fields.

| Field | Value |
| --- | --- |
| `name` | A nonblank palette name |
| `isDark` | `true` for a dark palette, `false` for a light palette |
| `colors` | All twelve shared color roles above. Additional named hex colors are preserved. |
| `terminalPalette` | Exactly 16 ANSI colors, normal 0–7 followed by bright 8–15 |

The KDE importer needs `BackgroundNormal` in `[Colors:Window]` or `[Colors:View]`. It reads comma-separated RGB components from 0 to 255, maps Window, View and Selection colors, and fills missing values from Breeze. See the [palette importer](../../Sources/PorpoiseCore/AppearanceTheme.swift) for the mapping.

Version 2 designs derive terminal colors from the active appearance and system palette. A separately selected terminal scheme takes precedence. [Terminal schemes and appearance backups](../design/THEMING.md) use their own formats.

## Symbols

Map a Porpoise role to an SF Symbol name. For example, `"symbols": { "go-previous": "arrow.left", "context.open": "arrow.up.forward.app" }` changes the Back icon and the contextual Open command. Other roles include `go-next`, `user-home`, `terminal`, `sidebar` and `shelf`. Browse the [native icon map](../../Sources/Porpoise/Theme/Icons.swift) and [Glass context menu roles](../../Sources/PorpoiseCore/GlassDesign.swift) for more keys.

Use up to 256 mappings. Each key and value takes 1–80 ASCII letters, digits, dots, underscores or hyphens. Unknown roles have no effect. If a symbol is unavailable on the current Mac, Porpoise uses the usual icon. The selected icon theme and macOS can affect which symbols appear. The file cannot load images, fonts, scripts or external resources.

## Component options

Use the exact lowercase values in `options`. The first value in each row is the Glass default.

| Property | Choices | Controls |
| --- | --- | --- |
| `navigation` | `separate`, `inline` | Path bar placement |
| `sidebarPicker` | `compact`, `segmented` | Sidebar switcher |
| `sidebarIcons` | `symbols`, `files` | Sidebar icon source |
| `controls` | `frost`, `flat`, `native` | Control treatment |
| `tabs` | `capsule`, `document`, `underline` | Tab treatment |
| `selection` | `gradient`, `outline`, `solid` | Selected items |
| `rows` | `plain`, `striped` | File list backgrounds |
| `detailColumns` | `adaptive`, `standard` | Details column sizing |
| `status` | `minimal`, `standard` | Status bar content |
| `font` | `system`, `monospaced`, `rounded`, `serif` | Interface type style |
| `material` | `frost`, `header`, `opaque`, `sidebar` | Surface treatment |
| `backdrop` | `gradient`, `solid` | Window background |
| `settingsNavigation` | `sidebar`, `toolbar` | Settings page navigation |
| `settingsForm` | `grouped`, `columns` | Settings form layout |
| `onboarding` | `compact`, `detailed` | Setup layout |

## Measurements and motion

Use JSON numbers inside `metrics`. Dimensions use points. Angles use degrees, durations use seconds,
and scales multiply their base value. The dots in `spacing.m` and `duration.fold` are part of the key.
All ranges include both endpoints. Porpoise can adjust layout to fit a window, preserve legibility or honor a user override.

### Window and navigation

| Property | Range | Glass | Controls |
| --- | ---: | ---: | --- |
| `windowInset` | 0–24 | 10 | Outer margin around the workspace |
| `gutter` | 0–24 | 8 | Space between surfaces |
| `paneRadius` | 0–32 | 15 | Browser pane corner radius |
| `sidebarRadius` | 0–40 | 23 | Sidebar corner radius |
| `sidebarWidth` | 160–300 | 210 | Preferred sidebar width |
| `sidebarSelectionRadius` | 0–24 | 14 | Sidebar selection corner radius |
| `sidebarRowHeight` | 26–46 | 32 | Base height of a sidebar row |
| `tabHeight` | 30–48 | 35 | Tab height |
| `tabRadius` | 0–24 | 14 | Tab corner radius |
| `controlHeight` | 28–44 | 36 | Toolbar control height |
| `controlRadius` | 0–24 | 18 | Toolbar control radius |
| `toolbarHeight` | 48–76 | 62 | Main toolbar height |
| `pathHeight` | 42–64 | 51 | Height of a separate path bar |
| `splitGap` | 1–19 | 9 | Gap between split panes |
| `contextMenuWidth` | 0–420 | 270 | Minimum width of a context menu. Zero leaves sizing to AppKit |

### File lists and columns

| Property | Range | Glass | Controls |
| --- | ---: | ---: | --- |
| `density` | 0.8–1.5 | 1 | Row scale, where 1 is 100% |
| `rowHeight` | 24–52 | 35 | Base height of a Details row |
| `splitRowHeight` | 24–52 | 27 | Base height of a compact Details row |
| `rowRadius` | 0–20 | 8 | Row selection corner radius |
| `rowInset` | 4–24 | 14 | Horizontal content inset |
| `rowTop` | 0–10 | 5 | Gap below the column header |
| `rowIconSize` | 16–32 | 26 | Normal row icon size |
| `splitRowIconSize` | 16–32 | 22 | Compact row icon size |
| `nameGap` | 4–20 | 11 | Space between icon and filename |
| `compactListWidth` | 480–800 | 600 | Pane width threshold for compact rows |
| `dateWidth` | 120–240 | 204 | Preferred date column width |
| `kindWidth` | 90–210 | 170 | Preferred kind column width |
| `sizeWidth` | 75–150 | 107 | Preferred size column width |
| `headerHeight` | 24–42 | 28 | Column header height |
| `statusHeight` | 24–48 | 35 | Status bar height |
| `columnWidth` | 160–320 | 218 | Browser column width in Columns view |
| `columnHeight` | 28–56 | 34 | Row height in Columns view |
| `columnIconSize` | 16–28 | 22 | Icon size in Columns view |
| `columnPreviewWidth` | 200–440 | 324 | Preview width in Columns view |

### Type, Settings and terminal

| Property | Range | Glass | Controls |
| --- | ---: | ---: | --- |
| `fontSize` | 11–18 | 13 | Standard interface text size |
| `rowTextSize` | 11–18 | 13.6 | Filename text size |
| `metadataSize` | 10–16 | 12.5 | Secondary file information size |
| `headerTextSize` | 10–16 | 12 | Column title size |
| `settingsSidebarWidth` | 180–260 | 228 | Navigation width in Settings |
| `settingsFormWidth` | 600–900 | 737 | Grouped form width |
| `settingsRowHeight` | 36–54 | 44 | Grouped row height |
| `settingsGroupRadius` | 0–24 | 13 | Grouped form corner radius |
| `terminalHeaderHeight` | 28–52 | 36 | Terminal header height |
| `terminalLineSpacing` | 1–1.6 | 1.35 | Terminal line height multiplier |

### Gradients and materials

| Property | Range | Glass | Controls |
| --- | ---: | ---: | --- |
| `backdropAngle` | -360–360 | 22 | Window gradient angle in degrees |
| `selectionAngle` | -360–360 | 90 | Selection gradient angle in degrees |
| `shadowBlur` | 0–24 | 4 | Shadow softness |
| `shadowOffset` | 0–8 | 1 | Vertical shadow displacement |
| `borderWidth` | 0–3 | 0.65 | Stroke thickness |
| `blur` | 0–24 | 0 | Background blur on frosted sidebar surfaces |

### Shared scales

| Property | Range | Glass | Controls |
| --- | ---: | ---: | --- |
| `radius.xsmall` | 0–32 | 2 | Smallest corners |
| `radius.small` | 0–32 | 4 | Small controls |
| `radius.row` | 0–32 | 6 | Shared row styling |
| `radius.medium` | 0–32 | 8 | Medium controls |
| `radius.card` | 0–32 | 10 | Cards |
| `radius.sheet` | 0–32 | 14 | Sheet content |
| `spacing.xxs` | 1–4 | 2 | Tiny gaps between related details |
| `spacing.xs` | 2–8 | 4 | Padding inside tight controls |
| `spacing.s` | 4–16 | 8 | Gaps between related controls |
| `spacing.m` | 6–24 | 12 | Rows of a form |
| `spacing.l` | 8–32 | 16 | Padding inside a group |
| `spacing.xl` | 10–40 | 20 | Window content margins |
| `spacing.xxl` | 12–48 | 24 | Gap before a button row |
| `spacing.xxxl` | 16–64 | 32 | Large empty states and setup |

### Motion

Multiply each duration by `motion` to get its effective length. For example, a 0.3 second glide with `motion` set to 0.5 takes 0.15 seconds. Reduce Motion can suppress animations.

| Property | Range | Glass | Controls |
| --- | ---: | ---: | --- |
| `motion` | 0.2–2 | 1 | Duration multiplier, where 1 is 100% |
| `duration.glide` | 0.02–3 | 0.3 | Items changing position |
| `duration.searchResults` | 0.02–3 | 0.45 | Search results appearing |
| `duration.remote` | 0.02–3 | 0.35 | Changes from another location |
| `duration.flight` | 0.02–3 | 0.42 | Items moving between panes |
| `duration.splitOpen` | 0.02–3 | 0.28 | Open a split |
| `duration.splitClose` | 0.02–3 | 0.24 | Close a split |
| `duration.splitReset` | 0.02–3 | 0.2 | Recenter a split divider |
| `duration.panelOpen` | 0.02–3 | 0.22 | Show a panel |
| `duration.panelClose` | 0.02–3 | 0.18 | Hide a panel |
| `duration.fold` | 0.02–3 | 0.24 | Collapse or expand a sidebar section |
| `duration.scroll` | 0.02–3 | 0.22 | Scroll to a new column |
| `duration.zoomStep` | 0.02–3 | 0.16 | One zoom step |
| `duration.appsGlide` | 0.02–3 | 0.34 | Applications grid reflow |
| `duration.fade` | 0.02–3 | 0.18 | Show or hide a control |
| `duration.previewZoom` | 0.02–3 | 0.16 | Quick preview zoom |
| `duration.progress` | 0.02–3 | 0.16 | Progress bar interpolation |
| `duration.indeterminate` | 0.02–3 | 1.2 | One sweep of an indeterminate bar |
| `duration.hoverIn` | 0.02–3 | 0.085 | Enter a hover state |
| `duration.hoverOut` | 0.02–3 | 0.14 | Leave a hover state |

## Before publishing

- Check Light, Dark and Match macOS in a single pane and in split view. Try narrow windows, long names and several selected files.
- Test keyboard focus, dimmed windows, Increase Contrast, Reduce Transparency and Reduce Motion. System accessibility settings can override the design.
- Keep text legible against every gradient stop. Try the design with and without thumbnails and with a different folder tint.
- Reimport the exported file, then remove the extra copy. Make sure both appearances work without the original parent.
