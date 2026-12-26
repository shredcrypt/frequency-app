import AppKit
import Foundation
import UniformTypeIdentifiers

/// Imports Google Chrome bookmarks into Frequency's favourites.
/// Reads local Chrome profile `Bookmarks` files off the main thread; if Chrome isn't installed
/// or its folder can't be read, falls back to choosing an exported Chrome HTML or JSON file.
@MainActor
enum ChromeImport {
    @discardableResult
    static func importFavorites(chromeRoot: URL? = nil) async -> String {
        let result: (items: [Favorite], readErrors: [(profile: String, why: String)], fileCount: Int) = await Task.detached(priority: .userInitiated) {
            let files = ChromeBookmarkParser.discoverFiles(chromeRoot: chromeRoot)
            var all: [Favorite] = []
            var errors: [(profile: String, why: String)] = []
            for file in files {
                do {
                    let parsed = try ChromeBookmarkParser.parse(url: file)
                    all.append(contentsOf: parsed)
                } catch {
                    errors.append((file.deletingLastPathComponent().lastPathComponent, error.localizedDescription))
                }
            }
            return (ChromeBookmarkParser.dedupe(all), errors, files.count)
        }.value
        // Said in the language of the app; the log stays in English.
        let unread = result.readErrors.isEmpty ? nil
            : result.readErrors.map { "\($0.profile): \(AppLanguageManager.shared.tr($0.why))" }.joined(separator: " ")
        let log = result.readErrors.map { "\($0.profile): \($0.why)" }.joined(separator: "; ")

        if !result.items.isEmpty {
            if !result.readErrors.isEmpty {
                AppLog.write("browser: chrome import skipped unreadable profile(s): \(log)")
            }
            return finish(result.items, source: "Chrome", unread: unread)
        }

        if result.fileCount == 0 {
            let plain = AppLanguageManager.shared.tr("Chrome's bookmarks file wasn't found on this Mac. Choose a bookmarks file exported from Chrome.")
            AppLog.write("browser: chrome import: no local Chrome bookmark files found")
            return await chooseExportedFile(fallback: plain)
        }

        if let unread {
            let plain = String(format: AppLanguageManager.shared.tr("Chrome's bookmarks couldn't be read (%@). Choose a bookmarks file exported from Chrome."), unread)
            AppLog.write("browser: chrome import failed: \(log)")
            return await chooseExportedFile(fallback: plain)
        }

        let plain = AppLanguageManager.shared.tr("No bookmarks were found in Chrome.")
        BrowserFavorites.shared.message = plain
        AppModel.shared.notice = plain
        AppLog.write("browser: chrome import: 0 bookmarks in local Chrome profiles")
        return plain
    }

    private static func finish(_ found: [Favorite], source: String, unread: String? = nil) -> String {
        let added = BrowserFavorites.shared.add(found)
        var plain: String
        if added == 0 {
            plain = AppLanguageManager.shared.tr("Those bookmarks are already saved.")
        } else {
            plain = String(format: AppLanguageManager.shared.tr("Added %d bookmark(s) from %@."), added, source)
        }
        if let unread {
            plain += " " + String(format: AppLanguageManager.shared.tr("Some of Chrome's bookmarks couldn't be read (%@)."), unread)
        }
        if let why = BrowserFavorites.shared.cannotSave { plain = why }
        BrowserFavorites.shared.message = plain
        AppModel.shared.notice = plain
        return plain
    }

    private static func chooseExportedFile(fallback: String) async -> String {
        let panel = NSOpenPanel()
        panel.title = AppLanguageManager.shared.tr("Choose Chrome's bookmarks file")
        panel.message = fallback
        panel.allowedContentTypes = [UTType.html, UTType.json, UTType.data]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let answer = await panel.begin()
        guard answer == .OK, let url = panel.url else {
            let plain = AppLanguageManager.shared.tr("No bookmarks file was chosen.")
            BrowserFavorites.shared.message = "\(fallback)\n\(plain)"
            AppModel.shared.notice = plain
            AppLog.write("browser: chrome import cancelled")
            return plain
        }
        let result: Result<[Favorite], Error> = await Task.detached(priority: .userInitiated) {
            Result {
                let data = try Data(contentsOf: url)
                return try ChromeBookmarkParser.parseChosen(data: data)
            }
        }.value
        switch result {
        case .success(let items) where items.isEmpty:
            let plain = AppLanguageManager.shared.tr("No bookmarks were found in that file.")
            BrowserFavorites.shared.message = plain
            AppModel.shared.notice = plain
            AppLog.write("browser: chrome file import: 0 bookmarks in the chosen file")
            return plain
        case .success(let items):
            return finish(items, source: "Chrome")
        case .failure(let error):
            let plain = String(format: AppLanguageManager.shared.tr("That bookmarks file couldn't be read: %@"), AppLanguageManager.shared.tr(error.localizedDescription))
            BrowserFavorites.shared.message = plain
            AppModel.shared.notice = plain
            AppLog.write("browser: chrome file import failed: \(error.localizedDescription)")
            return plain
        }
    }
}
