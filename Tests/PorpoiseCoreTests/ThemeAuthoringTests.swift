import Foundation
import PorpoiseCore
import Testing

struct ThemeAuthoringTests {
    private static let guide = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("docs/themes")

    @Test(arguments: ["selection.theme.json", "layout.theme.json"])
    func downloadableExamplesProducePortableDesigns(_ filename: String) throws {
        let data = try Data(contentsOf: Self.guide.appendingPathComponent("examples/" + filename))
        let theme = try DesignTheme.decode(data)
        let exported = try theme.encoded()
        #expect(try DesignTheme.decode(exported) == theme)
        #expect(theme.light != theme.dark)
        let file = try #require(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        #expect(file["extends"] == nil)
    }

    @Test func classicExampleIsAStandalonePalette() throws {
        let data = try Data(contentsOf: Self.guide.appendingPathComponent("examples/contrast.palette.json"))
        let palette = try AppearanceTheme.decode(data)
        #expect(try AppearanceTheme.decode(palette.encoded()) == palette)
        #expect(throws: Error.self) { try DesignTheme.decode(data) }
    }

    /// Keep the editor's suggestions, the guide and the app's public theme vocabulary in sync.
    @Test func schemaMatchesDesignTokens() throws {
        typealias Object = [String: Any]
        let data = try Data(contentsOf: Self.guide.appendingPathComponent("porpoise-theme.schema.json"))
        let schema = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        let definitions = try #require(schema["$defs"] as? [String: Object])
        let guide = try String(contentsOf: Self.guide.appendingPathComponent("README.md"), encoding: .utf8)
        func properties(_ key: String) throws -> [String: Object] {
            let group = try #require(definitions[key]?["properties"] as? [String: Object])
            for name in group.keys {
                #expect(guide.contains("`\(name)`"), "Missing \(key).\(name) in the author guide")
            }
            return group
        }
        let glass = DesignTheme.glass
        let metrics = try properties("metrics")
        #expect(Set(metrics.keys) == Set(DesignTheme.ranges.keys))
        for (key, range) in DesignTheme.ranges {
            let field = try #require(metrics[key])
            #expect(field["minimum"] as? Double == range.lowerBound)
            #expect(field["maximum"] as? Double == range.upperBound)
            #expect(field["default"] as? Double == glass.metrics[key])
        }
        let options = try properties("options")
        #expect(Set(options.keys) == Set(DesignTheme.choices.keys))
        for (key, allowed) in DesignTheme.choices {
            let choices = try #require(options[key]?["enum"] as? [String])
            #expect(Set(choices) == allowed)
            #expect(options[key]?["default"] as? String == glass.options[key])
        }
        #expect(try Set(properties("colors").keys) == Set(glass.light.colors.keys))
        #expect(try Set(properties("gradients").keys) == Set(glass.light.gradients.keys))
        #expect(try Set(properties("opacity").keys) == Set(glass.light.opacity.keys))
    }
}
