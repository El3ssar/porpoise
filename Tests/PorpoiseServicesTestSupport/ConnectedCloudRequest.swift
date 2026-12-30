#if M10_OUTAGES || M10_INTERFACE
import Foundation
import PorpoiseServices

package enum ConnectedCloudRequest {
    private static let fileFields =
        "id,name,mimeType,driveId,resourceKey,size,parents,headRevisionId,version,md5Checksum,appProperties,modifiedTime,thumbnailLink,hasThumbnail,webViewLink,owners(displayName,emailAddress,photoLink),shared,capabilities(canDownload,canListChildren,canEdit,canRename,canTrash,canUntrash,canAddChildren,canMoveItemWithinDrive,canMoveItemOutOfDrive,canCopy),shortcutDetails,exportLinks,trashed,permissions(id,type,role,displayName,emailAddress,photoLink),sharingUser(displayName,emailAddress,photoLink),lastModifyingUser(displayName,emailAddress,photoLink),sharedWithMeTime"
    package static func fixtureMarker(_ provider: CloudProvider, _ account: UUID) -> String {
        "offline-" + provider.rawValue + "-" + account.uuidString
    }
    private static func matchesAccount(_ request: URLRequest, provider: CloudProvider, account: UUID, expectedNamespace: String? = nil) -> Bool {
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer " + fixtureMarker(provider, account) else { return false }
        guard let url = request.url, let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
            c.scheme == "https", c.port == nil, c.user == nil, c.password == nil, c.fragment == nil
        else { return false }
        let root = request.value(forHTTPHeaderField: "Dropbox-API-Path-Root")
        if let expectedNamespace {
            guard provider == .dropbox, !expectedNamespace.isEmpty,
                expectedNamespace.allSatisfy({ $0.isASCII && $0.isNumber }),
                root == #"{".tag":"namespace_id","namespace_id":"\#(expectedNamespace)"}"#
            else { return false }
        } else if root != nil {
            return false
        }
        guard request.value(forHTTPHeaderField: "Dropbox-API-Select-User") == nil,
            request.value(forHTTPHeaderField: "Dropbox-API-Select-Admin") == nil,
            request.value(forHTTPHeaderField: "X-Goog-Drive-Resource-Keys") == nil
        else { return false }
        return true
    }

    package static func preview(_ request: URLRequest, provider: CloudProvider, account: UUID, item: String, revision: String, size: Int) -> Bool? {
        guard matchesAccount(request, provider: provider, account: account), let url = request.url,
            let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        let range = request.value(forHTTPHeaderField: "Range")
        switch provider {
        case .googleDrive:
            guard request.httpMethod == "GET", c.percentEncodedHost == "www.googleapis.com", c.percentEncodedPath == "/drive/v3/files/" + item,
                request.httpBody == nil, request.httpBodyStream == nil, range == nil, let items = c.queryItems
            else { return nil }
            var expected = ["supportsAllDrives": "true", "fields": fileFields]
            let media = items.contains(URLQueryItem(name: "alt", value: "media"))
            if media { expected["alt"] = "media" }
            guard items.count == expected.count, Set(items.map(\.name)) == Set(expected.keys),
                items.allSatisfy({ $0.value == expected[$0.name] })
            else { return nil }
            return media
        case .dropbox:
            guard request.httpMethod == "POST", c.query == nil else { return nil }
            if c.percentEncodedHost == "api.dropboxapi.com", c.percentEncodedPath == "/2/files/get_metadata" {
                guard range == nil, request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                    let data = request.httpBody, let object = try? JSONSerialization.jsonObject(with: data) as? NSDictionary,
                    let deleted = object["include_deleted"] as? NSNumber, CFGetTypeID(deleted) == CFBooleanGetTypeID(),
                    object.isEqual(to: ["path": "id:" + item, "include_deleted": false])
                else { return nil }
                return false
            }
            guard c.percentEncodedHost == "content.dropboxapi.com", c.percentEncodedPath == "/2/files/download",
                range == "bytes=0-\(size - 1)", request.httpBody == nil, request.httpBodyStream == nil,
                let header = request.value(forHTTPHeaderField: "Dropbox-API-Arg"),
                let object = try? JSONSerialization.jsonObject(with: Data(header.utf8)) as? [String: String],
                object == ["path": "rev:" + revision]
            else { return nil }
            return true
        default: return nil
        }
    }

    package static func lists(_ request: URLRequest, provider: CloudProvider, account: UUID, folder: String, expectedNamespace: String? = nil) -> Bool
    {
        guard matchesAccount(request, provider: provider, account: account, expectedNamespace: expectedNamespace), let url = request.url,
            let c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return false }
        switch provider {
        case .googleDrive:
            let fields = "nextPageToken,incompleteSearch,files(" + fileFields + ")"
            let expected = [
                "pageSize": "1000", "q": "'\(folder)' in parents and trashed = false", "fields": fields,
                "supportsAllDrives": "true", "includeItemsFromAllDrives": "true", "corpora": "user",
            ]
            guard request.httpMethod == "GET", c.percentEncodedHost == "www.googleapis.com", c.percentEncodedPath == "/drive/v3/files",
                request.httpBody == nil, request.httpBodyStream == nil,
                let items = c.queryItems, items.count == expected.count, Set(items.map(\.name)) == Set(expected.keys)
            else { return false }
            return items.allSatisfy { $0.value == expected[$0.name] }
        case .dropbox:
            guard request.httpMethod == "POST", c.percentEncodedHost == "api.dropboxapi.com", c.percentEncodedPath == "/2/files/list_folder",
                c.query == nil, request.value(forHTTPHeaderField: "Content-Type") == "application/json", let data = request.httpBody,
                let object = try? JSONSerialization.jsonObject(with: data) as? NSDictionary
            else { return false }
            guard let recursive = object["recursive"] as? NSNumber, let deleted = object["include_deleted"] as? NSNumber,
                CFGetTypeID(recursive) == CFBooleanGetTypeID(), CFGetTypeID(deleted) == CFBooleanGetTypeID()
            else { return false }
            return object.isEqual(to: ["path": "id:" + folder, "recursive": false, "include_deleted": true, "limit": 2000])
        default: return false
        }
    }
}
#endif
