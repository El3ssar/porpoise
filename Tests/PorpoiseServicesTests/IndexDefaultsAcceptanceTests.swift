#if M5_INDEX_POLICY
import Foundation
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct IndexDefaultsAcceptanceTests {
    @Test func onlyFreshInstallsDefaultToAutomaticNames() throws {
        let scratch = try Scratch()
        let defaults = MemoryDefaults()
        func load() -> IndexConfiguration {
            SearchIndex(directory: scratch.path("store"), defaults: defaults).configuration
        }
        let fresh = load()
        #expect(fresh.enabled && fresh.automaticLocalVolumes && !fresh.content)
        for enabled in [false, true] {
            let legacy: [String: Any] = [
                "enabled": enabled, "roots": [scratch.path("old").path],
                "exclusions": [scratch.path("private;folder").path], "content": true,
            ]
            defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "searchIndex.configuration")
            let saved = load()
            #expect(!saved.automaticLocalVolumes && saved.enabled == enabled && saved.content)
            #expect(saved.roots == [scratch.path("old").path])
            #expect(saved.exclusions == [scratch.path("private;folder").path])
        }
        defaults.set(Data([0xff]), forKey: "searchIndex.configuration")
        let damaged = load()
        #expect(!damaged.enabled && !damaged.automaticLocalVolumes)
    }
}
#endif
