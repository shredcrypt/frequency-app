import Foundation

/// The note `scripts/stage-update.sh` leaves next to a new copy of the app while the old one is open.
struct StagedUpdate: Codable, Equatable {
    /// CFBundleVersion, e.g. 202612191930. A new one on every install.
    var build: String
    /// CFBundleShortVersionString, e.g. 1.261219.1930 (what About shows).
    var version: String
    /// SHA-256 of the new copy's main program file (Contents/MacOS/<name>).
    var sha256: String
    var bundleID: String
    var stagedAt: String
    /// The source folder, for the logo refresh steps install.sh also runs. Optional.
    var repo: String?
    /// When true (from `scripts/live-update.sh`), Frequency applies the update automatically after a brief countdown.
    var autoApply: Bool?

    enum CodingKeys: String, CodingKey {
        case build, version, sha256, repo
        case bundleID = "bundle_id"
        case stagedAt = "staged_at"
        case autoApply = "auto_apply"
    }
}

/// Staged Go engine binary (`Update.noindex/core-ready.json`) for zero-restart live hot-reload.
struct StagedCoreUpdate: Codable, Equatable {
    var build: String
    var sha256: String
    var bundleID: String
    var stagedAt: String

    enum CodingKeys: String, CodingKey {
        case build, sha256
        case bundleID = "bundle_id"
        case stagedAt = "staged_at"
    }
}

/// Saved right before a live update swap so the exact open tab, Split View, and chat come right back.
struct UpdateSessionState: Codable, Equatable {
    var filterKey: String
    var splitFilterKey: String?
    var selectedChatID: Int64?
}

/// Written by the app right before it closes for an update, read by the copy that opens next.
struct PendingUpdate: Codable, Equatable {
    var expectedBuild: String
    var expectedVersion: String
    var expectedSHA: String
    var oldBuild: String
    var oldVersion: String
    /// Where the app was when the update was asked for; the new copy must open from the same place.
    var appPath: String
    var requestedAt: Double
}

/// Written by the update script once it has finished (or given up).
struct UpdateScriptResult: Codable, Equatable {
    var ok: Bool
    var reason: String
    var installedBuild: String?
}

enum UpdateLogic {
    /// Builds are yyyyMMddHHmm numbers, so a bigger number is newer.
    static func isNewer(_ staged: String, than running: String) -> Bool {
        guard let s = Int64(staged), let r = Int64(running) else { return false }
        return s > r
    }

    /// The parked copy is offered only when it belongs to this very app and is newer than it.
    static func offer(_ staged: StagedUpdate?, runningBuild: String, bundleID: String) -> StagedUpdate? {
        guard let staged, staged.bundleID == bundleID, !staged.sha256.isEmpty,
              isNewer(staged.build, than: runningBuild) else { return nil }
        return staged
    }

    /// A newer commit detected on GitHub (`origin/<branch>`) that isn't in local `HEAD` yet.
    struct RemoteUpdate: Equatable, Sendable {
        let localSHA: String
        let remoteSHA: String
        let branch: String

        var shortRemoteSHA: String { String(remoteSHA.prefix(7)) }
    }

    /// Parses `git ls-remote origin refs/heads/<branch>` output and returns the 40-char lowercase SHA.
    static func parseLsRemoteSHA(_ output: String, branch: String = "main") -> String? {
        let expectedRef = "refs/heads/\(branch)"
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard parts.count >= 2, String(parts[1]) == expectedRef else { continue }
            let sha = String(parts[0]).lowercased()
            if isValidGitSHA(sha) { return sha }
        }
        return nil
    }

    /// The GitHub repository updates come from.
    static let updateSource = "shredcrypt/frequency-mac"

    /// From `git remote -v`: the name of the remote that is `source`, or its web address when none is.
    static func updateRemote(_ remotes: String, source: String) -> String {
        for line in remotes.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).map(String.init)
            guard parts.count >= 2 else { continue }
            var address = parts[1].lowercased()
            while address.hasSuffix("/") { address.removeLast() }
            if address.hasSuffix(".git") { address.removeLast(4) }
            let steps = address.split(whereSeparator: { $0 == "/" || $0 == ":" }).suffix(2).joined(separator: "/")
            if address.contains("github.com"), steps == source.lowercased() { return parts[0] }
        }
        return "https://github.com/\(source).git"
    }

    static func isValidGitSHA(_ sha: String) -> Bool {
        sha.count == 40 && sha.unicodeScalars.allSatisfy {
            ("0"..."9").contains($0) || ("a"..."f").contains($0)
        }
    }

    /// Offers a GitHub update only when `remoteSHA` differs from `localSHA` and isn't already in
    /// local `HEAD`'s history (so local unpushed commits never trigger a false "update available").
    static func remoteUpdate(localSHA: String, remoteSHA: String, branch: String = "main",
                             remoteAlreadyInLocalHistory: Bool) -> RemoteUpdate? {
        let local = localSHA.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let remote = remoteSHA.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard isValidGitSHA(local), isValidGitSHA(remote), local != remote, !remoteAlreadyInLocalHistory else {
            return nil
        }
        return RemoteUpdate(localSHA: local, remoteSHA: remote, branch: branch)
    }

    enum Outcome: Equatable {
        case confirmed(version: String)
        case failed(String)
    }

    /// After a restart for an update: did the new copy really open? Checks the copy that is running
    /// now (its build number, its program file and where it opened from), never only the script's word.
    static func outcome(pending: PendingUpdate, result: UpdateScriptResult?, runningBuild: String,
                        runningVersion: String, runningSHA: String?, runningPath: String,
                        expectedPath: String) -> Outcome {
        let still = "You're still on version \(runningVersion)."
        if runningPath != expectedPath {
            return .failed("The update can't be confirmed: Frequency opened from \(runningPath) instead of \(expectedPath).")
        }
        if runningBuild == pending.expectedBuild {
            guard let runningSHA else {
                return .failed("The update can't be confirmed: Frequency couldn't read its own program file to compare it with the new build.")
            }
            if runningSHA == pending.expectedSHA { return .confirmed(version: runningVersion) }
            return .failed("The update can't be confirmed: the version number is the new one, but the program file is different from the build that was installed.")
        }
        if let result, !result.ok, !result.reason.isEmpty {
            return .failed("The update didn't go in: \(result.reason) \(still)")
        }
        if result == nil {
            return .failed("The update didn't go in: the update step never finished. \(still)")
        }
        return .failed("The update didn't go in: Frequency opened on version \(runningVersion), not the new \(pending.expectedVersion).")
    }
}
