#if M10_OUTAGES
import Foundation
import PorpoiseCore
import PorpoiseServicesTestSupport
import PorpoiseTestSupport
import Testing

@testable import PorpoiseServices

struct ConnectedProviderBoundaryTests {
    @Test func androidDeviceStates() async throws {
        let root = URL(string: "adb://fixture/data/")!
        for state in ["absent", "unauthorized", "offline", "device"] {
            let calls = Locked<[[String]]>([])
            let failure = state == "absent" ? "adb: device 'fixture' not found" : "adb: device " + state
            let execute: ([String]) throws -> (Int32, Data, String) = { args in
                calls.append(args)
                if args == ["devices", "-l"] {
                    var text = "List of devices attached\nother device model:Different_Phone\n"
                    if state != "absent" { text += "fixture " + state + " model:Fixture_Phone\n" }
                    return (0, Data(text.utf8), "")
                }
                try #require(args == ["-s", "fixture", "shell", "ls -la '/data/'"])
                let data = Data("-rw-r--r-- 1 owner group 3 Jan 12 2025 sample.txt\n".utf8)
                return state == "device" ? (0, data, "") : (1, data, failure)
            }
            let provider = ConnectedOutageTests.androidAdapter(serial: "fixture", execute: execute)
            try await offThePool {
                let found = ConnectedOutageTests.androidDevices(execute: execute)
                #expect(found.map { $0.serial } == (state == "device" ? ["other", "fixture"] : ["other"]))
                #expect(found.map { $0.model } == (state == "device" ? ["Different Phone", "Fixture Phone"] : ["Different Phone"]))
                if state == "device" {
                    let rows = try provider.list(root)
                    #expect(rows.map { $0.name } == ["sample.txt"])
                    #expect(rows.first?.url == root.appendingPathComponent("sample.txt"))
                } else {
                    do {
                        _ = try provider.list(root)
                        Issue.record("An unavailable device yielded a listing")
                    } catch RemoteError.failed(let message) { #expect(message == failure) }
                }
            }
            #expect(calls.value == [["devices", "-l"], ["-s", "fixture", "shell", "ls -la '/data/'"]])
        }
    }

    @Test func r2CopyAndUploadBoundary() async throws {
        for size in [3, 4, 5] {
            let scratch = try Scratch()
            let data = Data(repeating: 65, count: size)
            let local = try scratch.file("stage", String(decoding: data, as: UTF8.self))
            let location = S3Location(
                bucket: "fixture", endpoint: URL(string: "https://fixture.r2.cloudflarestorage.com")!,
                region: "auto", accountID: UUID())
            let stage = location.replacingKey("stage").url, target = location.replacingKey("target").url
            let calls = Locked<[String]>([])
            let provider = try ConnectedOutageTests.s3Adapter(
                location: location, directory: scratch.path("records"),
                multipartCopyThreshold: 4
            ) { request in
                let event = (request.httpMethod ?? "?") + " " + (request.url?.path ?? "?")
                calls.append(event)
                let url = try #require(request.url)
                try #require(url.scheme == "https" && url.host == location.endpoint.host)
                try #require(request.value(forHTTPHeaderField: "Authorization") == nil)
                var headers = [String: String](), xml = ""
                switch event {
                case "PUT /fixture/stage":
                    try #require(request.httpBody == data)
                case "HEAD /fixture/stage":
                    headers = ["Content-Length": String(size), "ETag": "\"source\""]
                case "HEAD /fixture/target":
                    headers = ["Content-Length": "1", "ETag": "\"old\""]
                case "GET /fixture", "GET /fixture/":
                    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                    try #require(query.contains(URLQueryItem(name: "prefix", value: "target/")))
                    xml = "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>"
                case "PUT /fixture/target":
                    try #require(request.value(forHTTPHeaderField: "x-amz-copy-source") == "/fixture/stage")
                    try #require(request.value(forHTTPHeaderField: "x-amz-copy-source-if-match") == "\"source\"")
                    try #require(request.value(forHTTPHeaderField: "cf-copy-destination-if-match") == "\"old\"")
                    xml = "<CopyObjectResult><ETag>published</ETag></CopyObjectResult>"
                case "DELETE /fixture/stage":
                    try #require(request.value(forHTTPHeaderField: "If-Match") == "\"source\"")
                default:
                    Issue.record("Unexpected R2 request")
                    throw S3Error.invalidResponse
                }
                return (Data(xml.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!)
            }
            try #require(provider.client.multipartCopyThreshold == 4)
            try await offThePool {
                if size > 4 {
                    do {
                        try provider.upload(local, into: location.url)
                        Issue.record("Oversized upload accepted")
                    } catch RemoteError.unsupported(_) {}
                    try #require(calls.value.isEmpty)
                    do {
                        try provider.publishTransferFile(stage, to: target, modified: nil)
                        Issue.record("Oversized staged copy accepted")
                    } catch RemoteError.unsupported(_) {}
                    #expect(calls.value == ["HEAD /fixture/stage", "HEAD /fixture/target"])
                } else {
                    try provider.upload(local, into: location.url)
                    try #require(calls.value == ["PUT /fixture/stage"])
                    try provider.publishTransferFile(stage, to: target, modified: nil)
                    let observed = calls.value.map { $0 == "GET /fixture/" ? "GET /fixture" : $0 }
                    #expect(
                        observed == [
                            "PUT /fixture/stage", "HEAD /fixture/stage", "HEAD /fixture/target",
                            "HEAD /fixture/target", "GET /fixture", "PUT /fixture/target", "DELETE /fixture/stage",
                        ])
                }
            }
            #expect(try Data(contentsOf: local) == data)
        }
    }
}
#endif
