import AppKit
import PorpoiseCore
import PorpoiseServices
import UniformTypeIdentifiers

/// All edits persist immediately and notify open windows, so the window itself is the preview.
enum AppearancePage {
    static func build(_ f: FormBuilder) {
        let s = Settings.shared
        f.section("Appearance")
        DesignThemeLibrary.appearanceCards(f)
        DesignThemeLibrary.designPicker(f)
        f.section("Icons")
        let icons =
            ["Native macOS", Icons.nativeColourTheme, "Tela-circle"] + IconTheme.bundledThemes
            + IconTheme.installedThemes.filter { !IconTheme.bundledThemes.contains($0) }
        f.popup("Icon theme:", icons, icons.firstIndex(of: s.appearancePreferences.iconTheme) ?? 0) { i in
            s.updateAppearance { $0.iconTheme = icons[i] }
        }
        let variants = ["default", "blue", "green", "red", "orange", "yellow", "purple", "pink", "grey"]
        f.popup(
            "Folder preset:", variants.map { $0 == "default" ? "Use the theme color" : ($0 == "grey" ? "Gray" : $0.capitalized) },
            variants.firstIndex(of: s.appearancePreferences.folderVariant) ?? 0
        ) { i in
            s.updateAppearance { $0.folderVariant = variants[i] }
        }
        f.help(
            "Install freedesktop themes in ~/Library/Application Support/Porpoise/icons, then reopen Settings. Missing icons fall back to Tela-circle."
        )
        f.section("Fonts & Density")
        f.fontPicker("Interface font:", name: s.appearancePreferences.uiFontName, size: s.appearancePreferences.uiFontSize) { name, size in
            s.updateAppearance {
                $0.uiFontName = name; $0.uiFontSize = size
            }
        }
        f.fontPicker("File-list font:", name: s.labelFontName, size: s.labelFontSize) { name, size in
            s.labelFontName = name; s.labelFontSize = size
        }
        f.popup(
            "Density:", ViewDensity.allCases.map { $0.rawValue.capitalized },
            ViewDensity.allCases.firstIndex(of: s.appearancePreferences.density) ?? 1
        ) { i in s.updateAppearance { $0.density = ViewDensity.allCases[i] } }
        // Column view keeps Finder's small icons; its size follows the zoom like the other modes'.
        for mode in ViewMode.allCases where mode != .columns {
            f.stepper(mode.title + " icon size:", iconSize(mode), 8...256, suffix: "pt") { value in
                s.updateAppearance { p in
                    switch mode {
                    case .icons: p.iconsSize = value;
                    case .compact: p.compactSize = value;
                    case .details, .columns: p.detailsSize = value
                    }
                }
                s.applyAppearanceIconSizes()
            }
        }
        f.section("Theme")
        DesignThemeLibrary.controls(f)
        let themes = AppearancePreferences.classicPalettes
        f.disclosure("Classic Palettes") {
            f.themeCards(
                themes, selected: { s.appearancePreferences.themeName },
                theme: { i in
                    let name = themes[i]
                    if name == AppearanceTheme.systemName { return Tokens.palette(dark: Theme.isDark) }
                    var p = s.appearancePreferences
                    p.themeName = name
                    return p.theme(dark: Theme.isDark)
                }
            ) { DesignThemeLibrary.select(themes[$0]) }
        }
        let names = AppearanceTheme.builtIns.map(\.name)
        f.popup("System light theme:", names, names.firstIndex(of: s.appearancePreferences.lightThemeName) ?? 0) { i in
            s.updateAppearance { $0.lightThemeName = names[i] }
        }
        // Only "Follow system" uses these two; under any other theme they would only confuse.
        let followsSystem = { s.appearancePreferences.themeName == "Follow system" }
        f.visibleWhen(followsSystem)
        f.popup("System dark theme:", names, names.firstIndex(of: s.appearancePreferences.darkThemeName) ?? 1) { i in
            s.updateAppearance { $0.darkThemeName = names[i] }
        }
        f.visibleWhen(followsSystem)
        f.popup("Code theme:", CodeTheme.allCases.map(\.title), CodeTheme.allCases.firstIndex(of: s.appearancePreferences.codeTheme) ?? 0) { i in
            s.updateAppearance { $0.codeTheme = CodeTheme.allCases[i] }
        }
        f.button("Import Theme…") {
            readFile(extensions: ["json", "colors"], load: DesignThemeLibrary.read) { url, data in
                let kdeName = url.pathExtension.lowercased() == "colors" ? url.deletingPathExtension().lastPathComponent : nil
                DesignThemeLibrary.change { try DesignThemeLibrary.importing(data, kdeName: kdeName, into: $0) }
            }
        }
        f.button("Export Theme…") {
            writeFile(name: "Porpoise-theme.json") {
                if let design = s.appearancePreferences.designTheme { return try design.encoded() }
                return try Theme.palette(dark: Theme.isDark).encoded()
            }
        }
        f.section("Colors")
        f.note("Glass and imported designs have separate light and dark colors. Editing a Classic palette creates a custom palette.")
        f.colorGrid(
            ThemeRole.allCases.map(\.title),
            values: { index in
                let role = ThemeRole.allCases[index]
                let c = Theme.palette(dark: Theme.isDark)[role]
                return NSColor(rgb: c.red, c.green, c.blue)
            },
            set: { index, color in
                let role = ThemeRole.allCases[index]
                guard let c = color.usingColorSpace(.sRGB) else { return }
                let value = ThemeColor(
                    Int((c.redComponent * 255).rounded()), Int((c.greenComponent * 255).rounded()), Int((c.blueComponent * 255).rounded()))
                DesignThemeLibrary.change { current in
                    var next = current
                    if role == .folderTint { next.folderVariant = "default" }
                    if next.designTheme != nil {
                        return try DesignThemeLibrary.editing(next) { $0.setColor(role, value, dark: Theme.isDark) }
                    }
                    var theme = Theme.palette(dark: Theme.isDark)
                    theme[role] = value
                    theme.name = "Custom"; next.customTheme = theme; next.themeName = "Custom"
                    return next
                }
            })
        f.section("Share all appearance settings")
        f.button("Export Appearance…") { writeFile(name: "Porpoise-appearance.json") { try s.exportAppearance() } }
        f.button("Import Appearance…") {
            readFile(extensions: ["json"]) { _, data in
                // What the file would have terminals run is shown, and taken only if the user says so.
                var commands = false
                let asked = try s.appearanceCommands(in: data)
                if !asked.isEmpty {
                    let a = NSAlert()
                    a.messageText = "This file also sets what the terminal runs"
                    a.informativeText = asked.joined(separator: "\n") + "\n\nUse these only if you trust where the file came from."
                    a.addButton(withTitle: "Keep My Terminal Settings")
                    a.addButton(withTitle: "Use the File's")
                    commands = a.runModal() == .alertSecondButtonReturn
                }
                try s.importAppearance(data, includingCommands: commands); s.applyAppearanceIconSizes()
            }
        }
    }
    private static func iconSize(_ mode: ViewMode) -> Int {
        let p = Settings.shared.appearancePreferences
        switch mode {
        case .icons: return p.iconsSize;
        case .compact: return p.compactSize;
        case .details, .columns: return p.detailsSize
        }
    }
    static func argumentsJSON() -> String {
        String(data: (try? JSONEncoder().encode(Settings.shared.appearancePreferences.shellArguments)) ?? Data("[]".utf8), encoding: .utf8) ?? "[]"
    }
    static func show(_ error: Error) { NSAlert(error: error).runModal() }
    static func readFile(extensions: [String], load: (URL) throws -> Data = { try Data(contentsOf: $0) }, action: (URL, Data) throws -> Void) {
        let panel = NSOpenPanel(); panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) };
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try action(url, load(url)) } catch { show(error) }
    }
    private static func writeFile(name: String, data: () throws -> Data) {
        let panel = NSSavePanel(); panel.nameFieldStringValue = name
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try data().write(to: url, options: .atomic) } catch { show(error) }
    }
}
