import Foundation

/// A portable, resolved design. An import may extend a previously validated design. Persistence
/// and export always flatten the result, so neither loading nor drawing follows file references.
public struct DesignTheme: Codable, Equatable, Sendable {
    public struct Variant: Codable, Equatable, Sendable {
        public var colors: [String: ThemeColor]
        public var gradients: [String: [ThemeColor]]
        public var opacity: [String: Double]
        public var lights: [Light]
    }

    public struct Light: Codable, Equatable, Sendable {
        public let x, y, radius, alpha: Double
        public let color: ThemeColor
    }

    public struct Invalid: LocalizedError {
        public let errorDescription: String?
        init(_ reason: String) { errorDescription = reason }
    }

    public static let maxBytes = 65536
    public let version: Int
    public var name: String
    public var metrics: [String: Double]
    public var options: [String: String]
    public var symbols: [String: String]
    public var light, dark: Variant

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        name = try c.decode(String.self, forKey: .name)
        metrics = try c.decode([String: Double].self, forKey: .metrics)
        options = try c.decode([String: String].self, forKey: .options)
        symbols = try c.decode([String: String].self, forKey: .symbols)
        light = try c.decode(Variant.self, forKey: .light)
        dark = try c.decode(Variant.self, forKey: .dark)
        // Additive tokens are optional on input for already exported version 2 documents.
        if light.colors["scrim"] == nil { light.colors["scrim"] = ThemeColor(11, 18, 30) }
        if dark.colors["scrim"] == nil { dark.colors["scrim"] = ThemeColor(11, 18, 30) }
        if light.opacity["scrim"] == nil { light.opacity["scrim"] = 0.23 }
        if dark.opacity["scrim"] == nil { dark.opacity["scrim"] = 0.42 }
        for (role, alpha) in ["panelScrim": 0.25, "previewScrim": 0.29] {
            if light.colors[role] == nil { light.colors[role] = ThemeColor(11, 22, 38) }
            if dark.colors[role] == nil { dark.colors[role] = ThemeColor(11, 22, 38) }
            if light.opacity[role] == nil { light.opacity[role] = alpha }
            if dark.opacity[role] == nil { dark.opacity[role] = alpha }
        }
        if metrics["contextMenuWidth"] == nil { metrics["contextMenuWidth"] = 270 }
        if metrics["settingsFormWidth"] == nil { metrics["settingsFormWidth"] = 737 }
        if metrics["settingsRowHeight"] == nil { metrics["settingsRowHeight"] = 44 }
        if metrics["settingsGroupRadius"] == nil { metrics["settingsGroupRadius"] = 13 }
        if metrics["terminalHeaderHeight"] == nil { metrics["terminalHeaderHeight"] = 36 }
        if metrics["columnWidth"] == nil { metrics["columnWidth"] = 218 }
        if metrics["columnHeight"] == nil { metrics["columnHeight"] = 34 }
        if metrics["columnIconSize"] == nil { metrics["columnIconSize"] = 22 }
        if metrics["columnPreviewWidth"] == nil { metrics["columnPreviewWidth"] = 324 }
        if options["settingsForm"] == nil { options["settingsForm"] = "grouped" }
        if options["onboarding"] == nil { options["onboarding"] = "compact" }
        if metrics["terminalLineSpacing"] == nil { metrics["terminalLineSpacing"] = 1.35 }
        try validate()
    }

    public func metric(_ key: String) -> Double? { metrics[key] }
    public func palette(dark: Bool) -> AppearanceTheme {
        var p = AppearanceTheme.system(dark: dark)
        p.name = name
        p.colors = (dark ? self.dark : light).colors
        p.terminalPalette[0] = p[.windowBackground]; p.terminalPalette[7] = p[.text]; p.terminalPalette[4] = p[.accent]
        return p
    }
    public mutating func setColor(_ role: ThemeRole, _ color: ThemeColor, dark: Bool) {
        if dark { self.dark.colors[role.rawValue] = color } else { light.colors[role.rawValue] = color }
        if role == .selection {
            if dark { self.dark.gradients["selection"] = [color, color] } else { light.gradients["selection"] = [color, color] }
        }
    }

    public static let ranges: [String: ClosedRange<Double>] = [
        "radius.xsmall": 0...32,
        "radius.small": 0...32,
        "radius.row": 0...32,
        "radius.medium": 0...32,
        "radius.card": 0...32,
        "radius.sheet": 0...32,
        "spacing.xxs": 1...4,
        "spacing.xs": 2...8,
        "spacing.s": 4...16,
        "spacing.m": 6...24,
        "spacing.l": 8...32,
        "spacing.xl": 10...40,
        "spacing.xxl": 12...48,
        "spacing.xxxl": 16...64,
        "duration.glide": 0.02...3,
        "duration.searchResults": 0.02...3,
        "duration.remote": 0.02...3,
        "duration.flight": 0.02...3,
        "duration.splitOpen": 0.02...3,
        "duration.splitClose": 0.02...3,
        "duration.splitReset": 0.02...3,
        "duration.panelOpen": 0.02...3,
        "duration.panelClose": 0.02...3,
        "duration.fold": 0.02...3,
        "duration.scroll": 0.02...3,
        "duration.zoomStep": 0.02...3,
        "duration.appsGlide": 0.02...3,
        "duration.fade": 0.02...3,
        "duration.previewZoom": 0.02...3,
        "duration.progress": 0.02...3,
        "duration.indeterminate": 0.02...3,
        "duration.hoverIn": 0.02...3,
        "duration.hoverOut": 0.02...3,
        "contextMenuWidth": 0...420,
        "settingsFormWidth": 600...900, "settingsRowHeight": 36...54, "settingsGroupRadius": 0...24, "terminalHeaderHeight": 28...52,
        "columnWidth": 160...320, "columnHeight": 28...56, "columnIconSize": 16...28, "columnPreviewWidth": 200...440, "terminalLineSpacing": 1...1.6,
        "settingsSidebarWidth": 180...260, "backdropAngle": -360...360, "selectionAngle": -360...360, "windowInset": 0...24, "gutter": 0...24,
        "paneRadius": 0...32, "sidebarRadius": 0...40,
        "sidebarWidth": 160...300,
        "sidebarSelectionRadius": 0...24, "sidebarRowHeight": 26...46, "tabHeight": 30...48, "tabRadius": 0...24,
        "controlHeight": 28...44, "controlRadius": 0...24, "toolbarHeight": 48...76, "pathHeight": 42...64,
        "density": 0.8...1.5, "rowRadius": 0...20, "rowHeight": 24...52, "splitRowHeight": 24...52,
        "rowInset": 4...24, "nameGap": 4...20, "rowTop": 0...10, "rowTextSize": 11...18, "metadataSize": 10...16,
        "headerHeight": 24...42, "headerTextSize": 10...16, "statusHeight": 24...48,
        "fontSize": 11...18, "motion": 0.2...2, "shadowBlur": 0...24, "shadowOffset": 0...8,
        "borderWidth": 0...3, "blur": 0...24, "splitGap": 1...19, "rowIconSize": 16...32, "splitRowIconSize": 16...32, "compactListWidth": 480...800,
        "dateWidth": 120...240, "kindWidth": 90...210, "sizeWidth": 75...150,
    ]
    public static let choices: [String: Set<String>] = [
        "detailColumns": ["adaptive", "standard"], "settingsForm": ["grouped", "columns"], "onboarding": ["compact", "detailed"],
        "settingsNavigation": ["toolbar", "sidebar"], "navigation": ["inline", "separate"],
        "sidebarPicker": ["compact", "segmented"],
        "controls": ["frost", "flat", "native"], "tabs": ["capsule", "document", "underline"],
        "sidebarIcons": ["symbols", "files"], "selection": ["gradient", "solid", "outline"],
        "rows": ["plain", "striped"], "status": ["minimal", "standard"],
        "font": ["system", "rounded", "serif", "monospaced"], "material": ["frost", "opaque", "sidebar", "header"],
        "backdrop": ["gradient", "solid"],
    ]

    public func validate() throws {
        guard version == 2 else { throw Invalid("Unsupported theme version.") }
        guard !name.isEmpty, name.count <= 64, name.utf8.count <= 256, name.trimmingCharacters(in: .whitespacesAndNewlines) == name,
            name.rangeOfCharacter(from: .controlCharacters) == nil
        else { throw Invalid("Use a theme name of 1–64 visible characters.") }
        guard metrics.count == Self.ranges.count, options.count == Self.choices.count else {
            throw Invalid("Missing design tokens. Specify a base with extends.")
        }
        for (key, bounds) in Self.ranges {
            guard let value = metrics[key], bounds.contains(value) else { throw Invalid("Invalid metric \(key). Expected \(bounds).") }
        }
        for (key, choices) in Self.choices where !choices.contains(options[key] ?? "") { throw Invalid("Invalid option \(key).") }
        func identifier(_ s: String) -> Bool {
            !s.isEmpty && s.utf8.count <= 80
                && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0) }
        }
        guard symbols.count <= 256, symbols.allSatisfy({ identifier($0.key) && identifier($0.value) }) else {
            throw Invalid("Use SF Symbol names only.")
        }
        for v in [light, dark] {
            guard
                Set(v.colors.keys) == Set(ThemeRole.allCases.map(\.rawValue) + ["border", "shadow", "frost", "scrim", "panelScrim", "previewScrim"]),
                Set(v.gradients.keys) == ["selection", "window"], v.gradients.values.allSatisfy({ (2...8).contains($0.count) }),
                Set(v.opacity.keys) == ["border", "shadow", "top", "bottom", "scrim", "panelScrim", "previewScrim"],
                v.opacity.values.allSatisfy({ (0...1).contains($0) }),
                v.lights.count <= 8,
                v.lights.allSatisfy({
                    (0...1).contains($0.x) && (0...1).contains($0.y) && (0.01...2).contains($0.radius) && (0...1).contains($0.alpha)
                })
            else { throw Invalid("Invalid color, gradient, opacity or light in \(name).") }
        }
    }

    public func encoded() throws -> Data {
        try validate()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let bytes = try encoder.encode(self)
        guard bytes.count <= Self.maxBytes else { throw Invalid("The expanded theme exceeds 64 KiB.") }
        return bytes
    }

    public static func decode(_ data: Data, inheriting library: [Self] = []) throws -> Self {
        guard data.count <= maxBytes else { throw Invalid("Theme files must be at most 64 KiB.") }
        typealias Object = [String: Any]
        guard var root = try JSONSerialization.jsonObject(with: data) as? Object,
            root["version"] != nil, root["name"] is String
        else { throw Invalid("Expected a versioned theme object.") }
        func check(_ object: Object, _ allowed: Set<String>) throws {
            guard Set(object.keys).isSubset(of: allowed), !object.values.contains(where: { $0 is NSNull }) else {
                throw Invalid("Unknown or null theme field.")
            }
        }
        try check(root, ["version", "name", "extends", "options", "symbols", "metrics", "light", "dark"])
        for key in ["light", "dark"] {
            if let v = root[key] as? Object {
                try check(v, ["colors", "opacity", "gradients", "lights"])
                if let lights = v["lights"] as? [Object] { for light in lights { try check(light, ["x", "y", "radius", "alpha", "color"]) } }
            }
        }
        if let parent = root.removeValue(forKey: "extends") {
            guard let parent = parent as? String, let base = ([Self.glass] + library).first(where: { $0.name == parent }),
                let defaults = try JSONSerialization.jsonObject(with: base.encoded()) as? Object
            else { throw Invalid("Could not find the base theme.") }
            func merge(_ source: Object, _ changes: Object) -> Object {
                source.merging(changes) { old, new in
                    if let a = old as? Object, let b = new as? Object { return merge(a, b) }
                    return new
                }
            }
            root = merge(defaults, root)
        }
        let value = try JSONDecoder().decode(Self.self, from: JSONSerialization.data(withJSONObject: root))
        _ = try value.encoded()
        return value
    }
}
