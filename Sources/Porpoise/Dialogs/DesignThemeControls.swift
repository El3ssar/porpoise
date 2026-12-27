import AppKit
import PorpoiseCore
import PorpoiseServices

extension DesignThemeLibrary {
    static func change(_ update: (AppearancePreferences) throws -> AppearancePreferences) {
        let settings = Settings.shared
        do {
            let next = try update(settings.appearancePreferences)
            try next.validate()
            settings.appearancePreferences = next
        } catch { AppearancePage.show(error) }
    }

    private static func nameTheme(renaming: Bool) {
        let current = Settings.shared.appearancePreferences
        guard let theme = current.designTheme else { return }
        let dialog = NSAlert()
        dialog.messageText = renaming ? "Rename Theme" : "Duplicate Theme"
        let field = NSTextField(string: renaming ? theme.name : availableName(theme.name, in: current))
        field.frame.size = NSSize(width: 290, height: 24)
        field.setAccessibilityLabel("Theme name")
        dialog.accessoryView = field
        dialog.addButton(withTitle: renaming ? "Rename" : "Duplicate")
        dialog.addButton(withTitle: "Cancel")
        dialog.window.initialFirstResponder = field
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        change { latest in
            if !renaming { return try adding(theme, to: latest, name: name) }
            guard latest.themeName == theme.name, latest.designThemes.contains(where: { $0.name == theme.name }) else { throw Failure.name }
            return try editing(latest) { $0.name = name }
        }
    }

    private static func remove() {
        let title = Settings.shared.appearancePreferences.themeName
        let dialog = NSAlert()
        dialog.messageText = "Remove “\(title)”?"
        dialog.informativeText = "Porpoise will switch to Glass. Exported files will stay on disk."
        dialog.addButton(withTitle: "Cancel")
        dialog.addButton(withTitle: "Remove").hasDestructiveAction = true
        guard dialog.runModal() == .alertSecondButtonReturn else { return }
        change { current in
            var next = current
            next.designThemes.removeAll { $0.name == title }
            next.themeName = DesignTheme.glass.name
            return next
        }
    }

    static func appearanceCards(_ f: FormBuilder) {
        let row = NSStackView()
        row.distribution = .fillEqually
        row.spacing = Tokens.Space.m
        for choice in AppearanceChoice.allCases {
            row.addArrangedSubview(ThemePreviewButton(choice: choice))
        }
        f.wide(row)
    }

    static func controls(_ f: FormBuilder) {
        let settings = Settings.shared
        func names() -> [String] {
            let saved = settings.appearancePreferences.designThemes.map(\.name)
            return [DesignTheme.glass.name] + saved + [AppearanceTheme.systemName, "Follow system"] + AppearanceTheme.builtIns.map(\.name) + [
                "Custom"
            ]
        }
        f.popup("Current theme:", items: names, names().firstIndex(of: settings.appearancePreferences.themeName) ?? 0) { i in
            let options = names()
            guard options.indices.contains(i) else { return }
            select(options[i])
        }
        let active = { settings.appearancePreferences.designTheme != nil }
        let saved = {
            let p = settings.appearancePreferences
            return p.designThemes.contains { $0.name == p.themeName }
        }
        f.button("Duplicate…", enabled: active) { nameTheme(renaming: false) }
        f.button("Rename…", enabled: saved) { nameTheme(renaming: true) }
        f.button("Remove…", enabled: saved, remove)
        f.note("Editing Glass creates a copy. Changes appear immediately in open windows.")
        f.visibleWhen(active)
        for (key, title, unit) in [
            ("paneRadius", "Pane radius:", "pt"),
            ("gutter", "Pane spacing:", "pt"),
            ("density", "Row scale:", "%"),
            ("motion", "Animation duration:", "%"),
        ] {
            guard let limits = DesignTheme.ranges[key] else { continue }
            let scale = unit == "%" ? 100.0 : 1.0
            let bounds = Int((limits.lowerBound * scale).rounded())...Int((limits.upperBound * scale).rounded())
            let value = { settings.appearancePreferences.designTheme?.metric(key).map { Int(($0 * scale).rounded()) } ?? bounds.lowerBound }
            f.stepper(title, value(), bounds, suffix: unit, enabled: active) { amount in
                change { current in try editing(current) { $0.metrics[key] = Double(amount) / scale } }
            }
            f.visibleWhen(active)
        }
        f.disclosure("Component Styles") {
            for (key, title) in [
                ("settingsForm", "Settings form:"), ("settingsNavigation", "Settings navigation:"), ("navigation", "Path bar:"),
                ("sidebarPicker", "Sidebar switch:"),
                ("sidebarIcons", "Sidebar icons:"),
                ("controls", "Controls:"), ("tabs", "Tabs:"), ("selection", "Selection:"), ("rows", "Rows:"),
                ("status", "Status bar:"), ("font", "Type style:"), ("material", "Material:"), ("backdrop", "Backdrop:"),
            ] {
                guard let choices = DesignTheme.choices[key]?.sorted() else { continue }
                let selected = { choices.firstIndex(of: settings.appearancePreferences.designTheme?.options[key] ?? "") ?? 0 }
                f.popup(title, choices.map(\.capitalized), selected(), enabled: active) { index in
                    guard choices.indices.contains(index) else { return }
                    change { current in try editing(current) { $0.options[key] = choices[index] } }
                }
            }
        }
    }

    static func select(_ name: String) {
        Settings.shared.updateAppearance { p in
            if name == "Custom", p.customTheme == nil { p.customTheme = Theme.palette(dark: Theme.isDark) }
            p.themeName = name
        }
    }
}
