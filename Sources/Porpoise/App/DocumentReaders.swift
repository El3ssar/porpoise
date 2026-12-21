import Foundation
import PDFKit
import PorpoiseServices

enum DocumentReaders {
    nonisolated static func install() { _ = registration }

    private static let worker = DispatchQueue(label: "app.porpoise.search.pdf", qos: .utility)
    private static let registration: Void = DocumentReader.install { data, cancelled, emit in
        try worker.sync {
            try autoreleasepool {
                guard !cancelled() else { throw CancellationError() }
                // Input, pages and emitted text are capped. PDFKit exposes no
                // budget for internal stream decompression during page access.
                guard let document = PDFDocument(data: data) else { throw DocumentFailure.invalid }
                guard !document.isEncrypted, !document.isLocked else { throw DocumentFailure.encrypted }
                let count = document.pageCount
                guard count > 0 else { throw DocumentFailure.invalid }
                guard count <= DocumentReader.pageLimit else { throw DocumentFailure.limit }
                for index in 0..<count {
                    try autoreleasepool {
                        guard !cancelled() else { throw CancellationError() }
                        guard let page = document.page(at: index) else { throw DocumentFailure.invalid }
                        try emit(page.string ?? "")
                    }
                }
            }
        }
    }
}
