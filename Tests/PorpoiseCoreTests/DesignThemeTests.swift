import Foundation
import PorpoiseCore
import Testing

struct DesignThemeTests {
    @Test func exportedVersionTwoBeforePanelTokensStillLoads() throws {
        let current = DesignTheme.glass
        var root = try #require(JSONSerialization.jsonObject(with: current.encoded()) as? [String: Any])
        var metrics = try #require(root["metrics"] as? [String: Double])
        for key in [
            "columnHeight", "columnWidth", "columnIconSize", "columnPreviewWidth", "settingsFormWidth", "settingsRowHeight", "settingsGroupRadius",
            "terminalLineSpacing", "terminalHeaderHeight", "contextMenuWidth",
        ] {
            metrics.removeValue(forKey: key)
        }
        root["metrics"] = metrics
        var options = try #require(root["options"] as? [String: String])
        options.removeValue(forKey: "settingsForm")
        options.removeValue(forKey: "onboarding")
        root["options"] = options
        for variant in ["light", "dark"] {
            var v = try #require(root[variant] as? [String: Any])
            for group in ["opacity", "colors"] {
                var values = try #require(v[group] as? [String: Any])
                for key in ["scrim", "panelScrim", "previewScrim"] { values.removeValue(forKey: key) }
                v[group] = values
            }
            root[variant] = v
        }
        let legacy = try JSONSerialization.data(withJSONObject: root)
        #expect(try DesignTheme.decode(legacy) == current)
        metrics["columnWidth"] = 0
        root["metrics"] = metrics
        let invalid = try JSONSerialization.data(withJSONObject: root)
        #expect(throws: Error.self) { try DesignTheme.decode(invalid) }
    }

    @Test func defaultDesignRoundTripsThroughThePublicFormat() throws {
        let glass = DesignTheme.glass
        #expect(glass.name == "Glass")
        #expect(glass.version == 2)
        let bytes = try glass.encoded()
        let imported = try DesignTheme.decode(bytes)
        #expect(imported == glass)
        #expect(try imported.encoded() == bytes)
        for dark in [false, true] {
            let palette = imported.palette(dark: dark)
            try palette.validate()
            #expect(palette.isDark == dark)
            #expect(palette.name == glass.name)
            let variant = dark ? glass.dark : glass.light
            for role in ThemeRole.allCases {
                #expect(palette[role] == variant.colors[role.rawValue])
            }
        }
        #expect(glass.light != glass.dark)
    }

    @Test func aPartialDesignChangesCompositionAndOnlyTheRequestedVariantTokens() throws {
        let data = Data(
            ##"""
            {
              "version": 2, "name": "Test print", "extends": "Glass",
              "options": {
                "navigation": "inline", "controls": "flat", "tabs": "underline",
                "rows": "striped", "font": "serif", "material": "opaque"
              },
              "metrics": {"paneRadius": 1, "gutter": 2, "motion": 0.6},
              "symbols": {"folder": "folder.fill"},
              "light": {"colors": {"text": "#241a12"}, "lights": []},
              "dark": {"gradients": {"selection": ["#12412a", "#136a5b"]}}
            }
            """##.utf8)
        let base = DesignTheme.glass
        let theme = try DesignTheme.decode(data)
        #expect(theme.options["navigation"] == "inline")
        #expect(theme.options["tabs"] == "underline")
        #expect(theme.options["selection"] == base.options["selection"])
        #expect(theme.metric("paneRadius") == 1)
        #expect(theme.metric("motion") == 0.6)
        #expect(theme.metric("rowHeight") == base.metric("rowHeight"))
        #expect(theme.symbols["folder"] == "folder.fill")
        #expect(theme.palette(dark: false)[.text].hex == "#241a12")
        #expect(theme.light.lights.isEmpty)
        #expect(theme.light.gradients == base.light.gradients)
        #expect(theme.dark.colors == base.dark.colors)
        #expect(theme.dark.lights == base.dark.lights)
        #expect(theme.dark.gradients["selection"]?.map(\.hex) == ["#12412a", "#136a5b"])
        #expect(theme.dark.gradients["window"] == base.dark.gradients["window"])
        #expect(DesignTheme.glass == base)
    }

    @Test func namedInheritanceIsResolvedBeforeDistribution() throws {
        var parent = DesignTheme.glass
        parent.name = "Parent"
        parent.metrics["gutter"] = 3
        let bytes = Data(#"{"name":"Child","version":2,"extends":"Parent","options":{"controls":"flat"}}"#.utf8)
        #expect(throws: (any Error).self) { try DesignTheme.decode(bytes) }
        let child = try DesignTheme.decode(bytes, inheriting: [parent])
        parent.metrics["gutter"] = 9
        #expect(child.metric("gutter") == 3)
        #expect(child.options["controls"] == "flat")
        let exported = try child.encoded()
        let document = try #require(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        #expect(document["extends"] == nil)
        #expect(try DesignTheme.decode(exported) == child)
    }

    @Test func changingSelectionUpdatesItsGradientWithoutChangingTheOtherAppearance() throws {
        var theme = DesignTheme.glass
        let green = ThemeColor(10, 112, 74)
        theme.setColor(.selection, green, dark: true)
        let imported = try DesignTheme.decode(theme.encoded())
        #expect(imported.palette(dark: true)[.selection] == green)
        #expect(imported.dark.gradients["selection"] == [green, green])
        #expect(imported.light == DesignTheme.glass.light)
    }

    @Test(arguments: [
        #""shell": "/bin/sh""#,
        #""externalCommand": "open {dir}""#,
        #""options": {"script": "run"}"#,
        #""options": {"navigation": "hidden"}"#,
        #""symbols": {"folder": "../../file"}"#,
        #""symbols": {"folder": "https://example.invalid/icon"}"#,
        #""metrics": {"motion": 0}"#,
        #""metrics": {"paneRadius": -1}"#,
        #""metrics": {"contextMenuWidth": 421}"#,
        #""metrics": {"density": true}"#,
        #""metrics": {"gutter": null}"#,
        #""dark": {"onLoad": "run"}"#,
        #""dark": {"opacity": {"border": 2}}"#,
        ##""light": {"gradients": {"selection": ["#ffffff"]}}"##,
        #""dark": {"colors": {"text": "invalid"}}"#,
        ##""light": {"lights": [{"x":0.4,"y":0.4,"radius":0.4,"alpha":0.4,"color":"#fffabb","action":"run"}]}"##,
    ])
    func invalidOverridesAreRejected(_ fragment: String) {
        let data = Data(#"{"name":"Invalid","version":2,"extends":"Glass",\#(fragment)}"#.utf8)
        #expect(throws: (any Error).self) { try DesignTheme.decode(data) }
    }

    @Test func envelopeValidationRejectsUnknownVersionsMissingNamesAndOversizedInput() throws {
        for text in [
            #"{"extends":"Glass","name":"Missing version"}"#,
            #"{"version":3,"name":"Unknown version","extends":"Glass"}"#,
            #"{"version":2,"extends":"Glass"}"#,
            #"{"version":2,"name":"Invalid\nname","extends":"Glass"}"#,
            #"{"version":2,"name":"Incomplete"}"#,
            #"{"version":2,"name":"Input","extends":"https://example.invalid/theme"}"#,
        ] {
            #expect(throws: (any Error).self) { try DesignTheme.decode(Data(text.utf8)) }
        }
        var padded = try DesignTheme.glass.encoded()
        padded.append(Data(repeating: 32, count: DesignTheme.maxBytes + 1 - padded.count))
        #expect(throws: (any Error).self) { try DesignTheme.decode(padded) }
    }
}
