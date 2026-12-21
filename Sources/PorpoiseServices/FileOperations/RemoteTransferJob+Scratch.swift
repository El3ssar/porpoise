import Foundation

extension RemoteTransferJob {
    #if M10_ISOLATED && PORPOISE_TEST_HOOKS
    enum ScratchError: Error, Equatable { case invalidRoot }

    static func validatedScratchRoot(_ raw: String?) throws -> String {
        guard let raw, raw.hasPrefix("/") else { throw ScratchError.invalidRoot }
        return raw
    }

    @TaskLocal static var scratchStorage: @Sendable (URL) throws -> Void = {
        try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
    }
    #endif

    static func temporaryFolder() throws -> URL {
        #if M10_ISOLATED && PORPOISE_TEST_HOOKS
        let path = try validatedScratchRoot(TestEnvironment.testIndexDirectory.value())
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let folder = root.appendingPathComponent("porpoise-transfer-" + UUID().uuidString, isDirectory: true)
        try scratchStorage(folder)
        return folder
        #else
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("porpoise-transfer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
        #endif
    }
}
