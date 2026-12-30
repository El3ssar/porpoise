import Foundation
import Testing

@testable import PorpoiseServices

struct BoxEventEndpointTests {
    @Test func eventsStayAtTrustedEndpoints() throws {
        var config = BoxConfiguration(clientID: "test", clientSecret: "fixture")
        let path = "2.realtime.services.box.net/subscribe?channel=abc&stream_position=old"
        let accepted = try #require(config.eventURL("https://" + path, cursor: "123"))
        #expect(accepted.query == "channel=abc&stream_position=123")
        for raw in ["http://" + path, "https://x.box.net.invalid", "https://x.box.net:8000", "https://evil@" + path, "http://127.0.0.1:8080"] {
            #expect(config.eventURL(raw, cursor: "123") == nil)
        }
        config.apiURL = try #require(URL(string: "http://127.0.0.1:8080/2.0"))
        #expect(config.eventURL("http://127.0.0.1:8080/realtime", cursor: "123") != nil)
        #expect(config.eventURL("http://127.0.0.1:8081/realtime", cursor: "123") == nil)
    }
}
