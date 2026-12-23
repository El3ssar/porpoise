import Foundation
import PorpoiseCore

/// A folder on a server or a device (SFTP, FTP, adb), listed through its provider off the main thread.
final class ProviderSource: LocationContentSource {
    let location: URL
    let provider: RemoteProvider
    init(location: URL, provider: RemoteProvider) {
        self.location = location
        self.provider = provider
    }

    var traits: LocationTraits { LocationTraits(optimisticEdits: true, prunesSelection: true) }

    func load(_ folder: URL, expanded: Set<URL>, deliver: @escaping (LocationListing) -> Void) -> LocationLoad {
        let provider = provider
        DispatchQueue.global(qos: .userInitiated).async {
            var listing = LocationListing()
            do {
                let result = try provider.listWithNotice(folder)
                listing.items = result.items
                listing.error = result.notice.map(LocationLoadError.provider)
            } catch {
                // A failed refresh has no authoritative replacement for the visible rows.
                let failure = LocationListing(part: .end, error: .provider(error.localizedDescription))
                DispatchQueue.main.async { deliver(failure) }
                return
            }
            var kids: [URL: [FileItem]] = [:]
            for e in expanded { kids[e] = (try? provider.list(e)) ?? [] }
            listing.children = kids
            DispatchQueue.main.async { deliver(listing) }
        }
        return LocationLoad()
    }
}
