import AppKit
import Darwin
import PorpoiseCore
import PorpoiseServices

/// Theme files have no access to the shell, commands or any other appearance settings.
enum DesignThemeLibrary {
    enum Failure: LocalizedError {
        case file, full, name
        var errorDescription: String? {
            switch self {
            case .file: return "Choose a regular theme file up to 64 KB."
            case .full: return "The theme library is full. Export and remove a saved theme before adding another."
            case .name: return "Choose a unique theme name with 1 to 64 characters."
            }
        }
    }

    static func read(_ url: URL) throws -> Data {
        guard url.isFileURL else { throw Failure.file }
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= DesignTheme.maxBytes else { throw Failure.file }
        var data = Data()
        while let block = try file.read(upToCount: DesignTheme.maxBytes + 1 - data.count), !block.isEmpty {
            data.append(block)
            guard data.count <= DesignTheme.maxBytes else { throw Failure.file }
        }
        return data
    }

    static func importing(_ data: Data, kdeName: String? = nil, into current: AppearancePreferences) throws -> AppearancePreferences {
        guard data.count <= DesignTheme.maxBytes else { throw Failure.file }
        var next = current
        if let kdeName {
            next.customTheme = try AppearanceTheme.kde(String(decoding: data, as: UTF8.self), name: kdeName)
        } else {
            // A malformed or newer design must never silently become an old palette.
            let keys = try (JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys
            if let keys, Set(keys) == ["name", "isDark", "colors", "terminalPalette"] {
                next.customTheme = try AppearanceTheme.decode(data)
            } else {
                let theme = try DesignTheme.decode(data, inheriting: current.designThemes)
                return try adding(theme, to: current)
            }
        }
        next.themeName = "Custom"
        try next.validate()
        return next
    }

    private static func reserved(_ preferences: AppearancePreferences) -> Set<String> {
        let names =
            [DesignTheme.glass.name, "Classic"] + AppearancePreferences.classicPalettes + preferences.designThemes.map(\.name)
        return Set(names.map { $0.lowercased() })
    }

    static func availableName(_ name: String, in current: AppearancePreferences) -> String {
        let used = reserved(current)
        if !used.contains(name.lowercased()) { return name }
        for i in 1... {
            let suffix = i == 1 ? " Copy" : " Copy \(i)"
            let candidate = String(name.prefix(64 - suffix.count)) + suffix
            if !used.contains(candidate.lowercased()) { return candidate }
        }
        return name
    }

    static func adding(_ theme: DesignTheme, to current: AppearancePreferences, name: String? = nil) throws -> AppearancePreferences {
        guard current.designThemes.count < 16 else { throw Failure.full }
        let title = name ?? availableName(theme.name, in: current)
        guard !title.isEmpty, title.count <= 64, !reserved(current).contains(title.lowercased()) else { throw Failure.name }
        var copy = theme
        copy.name = title
        var next = current
        next.designThemes.append(copy)
        next.selectDesign(copy)
        try next.validate()
        return next
    }

    /// The first edit of Glass creates a copy. Subsequent edits update that copy, including the other variant.
    static func editing(_ current: AppearancePreferences, change: (inout DesignTheme) -> Void) throws -> AppearancePreferences {
        guard var theme = current.designTheme else { throw AppearanceError.invalidTheme }
        change(&theme)
        guard let index = current.designThemes.firstIndex(where: { $0.name == current.themeName }) else {
            return try adding(theme, to: current)
        }
        if theme.name != current.themeName, theme.name.lowercased() == "classic" { throw Failure.name }
        var next = current
        next.themeName = theme.name
        next.designThemes[index] = theme
        try next.validate()
        return next
    }
}
