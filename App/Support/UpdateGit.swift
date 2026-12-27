import Foundation

/// The git half of "Update & Restart": is there a newer version on GitHub, and bringing it in without
/// losing anything the person changed in their own copy. Foundation only, so the unit tests run it on
/// real throwaway repositories (`Tests/UpdateGitTests.swift`).
///
/// Someone's own changes, committed or not, are kept: the update is merged with them. That is tried
/// out first without touching a single file (`git merge-tree`). If the two change the same lines,
/// nothing is done and the files are named. Before a merge, their exact state is also kept under
/// `refs/frequency/before-update/<time>`.
enum UpdateGit {
    enum Probe: Equatable, Sendable {
        case update(UpdateLogic.RemoteUpdate)
        case upToDate
        case failed(String)
        case signInRefused
    }

    enum PullError: Error, Equatable, Sendable {
        case statusCheckFailed
        case noBranch
        case unfinishedMerge
        /// The update and the person's own changes touch the same lines of these files.
        case conflict([String])
        /// Files that git doesn't know here have the same name as new files of the update.
        case untrackedInTheWay([String])
        case timedOut
        case pullFailed(String)

        var logDetail: String {
            switch self {
            case .statusCheckFailed: return "git status failed"
            case .noBranch: return "no branch is checked out"
            case .unfinishedMerge: return "an earlier merge isn't finished"
            case .conflict(let f): return "own changes clash with the update in \(f.count) file(s), nothing changed"
            case .untrackedInTheWay(let f): return "\(f.count) untracked file(s) in the way, nothing changed"
            case .timedOut: return "git timed out"
            case .pullFailed(let d): return d
            }
        }
    }

    struct Pulled: Equatable, Sendable {
        /// The person had their own changes, and they are still there next to the update.
        var keptOwnChanges: Bool
    }

    static let latest = "refs/frequency/latest"

    // MARK: running git

    private final class PipeBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()
        func set(_ data: Data) { lock.withLock { storage = data } }
        func get() -> Data { lock.withLock { storage } }
    }

    static func run(_ args: [String], in repo: URL, timeout: TimeInterval) -> (status: Int32, stdout: String, stderr: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = repo
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C" // its words are read below
        p.environment = env
        let out = Pipe()
        let err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let exitSem = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exitSem.signal() }
        do { try p.run() } catch { return nil }
        // Drain stdout and stderr concurrently so large outputs can never deadlock the 64 KB pipe buffer.
        let group = DispatchGroup()
        let outBuf = PipeBuffer()
        let errBuf = PipeBuffer()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outBuf.set(out.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBuf.set(err.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        if exitSem.wait(timeout: .now() + timeout) == .timedOut {
            p.terminate()
            if exitSem.wait(timeout: .now() + 0.3) == .timedOut {
                let pid = p.processIdentifier
                if pid > 0 {
                    kill(pid, SIGKILL)
                    _ = exitSem.wait(timeout: .now() + 0.5)
                }
            }
            _ = group.wait(timeout: .now() + 1.0)
            return nil
        }
        _ = group.wait(timeout: .now() + 2.0)
        let stdout = String(data: outBuf.get(), encoding: .utf8) ?? ""
        let stderr = String(data: errBuf.get(), encoding: .utf8) ?? ""
        return (p.terminationStatus, stdout, stderr)
    }

    /// The one line git printed, or nil when it failed.
    private static func line(_ args: [String], in repo: URL, timeout: TimeInterval = 10) -> String? {
        guard let r = run(args, in: repo, timeout: timeout), r.status == 0 else { return nil }
        let s = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// Where updates come from: the remote that is Frequency's own repository, whatever it is called
    /// here, or its address. Someone who made `origin` their own copy still gets updates.
    static func remote(in repo: URL) -> String {
        UpdateLogic.updateRemote(run(["remote", "-v"], in: repo, timeout: 4)?.stdout ?? "", source: UpdateLogic.updateSource)
    }

    // MARK: is there something newer?

    static func probe(in repo: URL, remote: String? = nil) -> Probe {
        guard let localSHA = line(["rev-parse", "HEAD"], in: repo, timeout: 4) else { return .failed("the local version couldn't be read") }
        let from = remote ?? self.remote(in: repo)
        guard let ls = run(["ls-remote", from, "refs/heads/main"], in: repo, timeout: 8) else { return .failed("no answer in 8 seconds") }
        guard ls.status == 0, let remoteSHA = UpdateLogic.parseLsRemoteSHA(ls.stdout, branch: "main") else {
            // Only the kind of problem: git's own words can hold the address of the repo.
            let words = ls.stderr.lowercased()
            let signIn = ["authentication failed", "could not read username", "permission denied"].contains(where: words.contains)
                || (words.contains("repository") && words.contains("not found"))
            return signIn ? .signInRefused : .failed("git ended with status \(ls.status)")
        }
        let alreadyInHistory: Bool
        if localSHA == remoteSHA {
            alreadyInHistory = true
        } else {
            // If merge-base times out or hits an unexpected git error, bail out rather than risking a false update banner.
            // Exit 0 = already in HEAD; exit 1 = not ancestor; exit 128 = remote commit not fetched locally yet.
            guard let anc = run(["merge-base", "--is-ancestor", remoteSHA, "HEAD"], in: repo, timeout: 4),
                  anc.status == 0 || anc.status == 1 || anc.status == 128 else { return .failed("the two versions couldn't be compared") }
            alreadyInHistory = (anc.status == 0)
        }
        if let update = UpdateLogic.remoteUpdate(localSHA: localSHA, remoteSHA: remoteSHA, branch: "main",
                                                 remoteAlreadyInLocalHistory: alreadyInHistory) {
            return .update(update)
        }
        return .upToDate
    }

    // MARK: bringing it in

    static func pull(in repo: URL, remote: String? = nil) -> Result<Pulled, PullError> {
        guard let head = line(["rev-parse", "HEAD"], in: repo),
              let status = run(["status", "--porcelain", "--untracked-files=no"], in: repo, timeout: 20), status.status == 0,
              let unmerged = run(["ls-files", "-u"], in: repo, timeout: 10), unmerged.status == 0 else {
            return .failure(.statusCheckFailed)
        }
        guard line(["symbolic-ref", "-q", "HEAD"], in: repo) != nil else {
            // In the middle of a rebase there is no branch either; that has its own words.
            return .failure(inProgress(repo) ? .unfinishedMerge : .noBranch)
        }
        guard unmerged.stdout.isEmpty, !inProgress(repo) else { return .failure(.unfinishedMerge) }
        let dirty = !status.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        guard let fetch = run(["fetch", "--no-tags", remote ?? self.remote(in: repo), "+refs/heads/main:\(latest)"], in: repo, timeout: 120) else {
            return .failure(.timedOut)
        }
        guard fetch.status == 0 else { return .failure(.pullFailed(firstLine(fetch.stderr, status: fetch.status))) }
        guard let behind = run(["merge-base", "--is-ancestor", "HEAD", latest], in: repo, timeout: 10),
              behind.status == 0 || behind.status == 1 else { return .failure(.statusCheckFailed) }
        let ownCommits = behind.status == 1

        // Merging needs a name on this Mac; someone who never set one up still gets the update.
        var who = ["-c", "commit.gpgsign=false", "-c", "core.quotePath=false"]
        if line(["config", "user.email"], in: repo) == nil || line(["config", "user.name"], in: repo) == nil {
            who += ["-c", "user.name=Frequency update", "-c", "user.email=frequency@localhost"]
        }

        if ownCommits || dirty {
            // 1. Try it out. Nothing in the folder changes until both answers are "no clash".
            var merged = latest
            if ownCommits {
                switch tryMerge(["HEAD", latest], who: who, in: repo) {
                case .failure(let e): return .failure(e)
                case .success(let tree):
                    guard let commit = line(who + ["commit-tree", tree, "-p", "HEAD", "-p", latest, "-m", "try"], in: repo) else {
                        return .failure(.pullFailed("the update couldn't be tried out"))
                    }
                    merged = commit
                }
            }
            var mine = head
            if dirty {
                guard let edits = line(who + ["stash", "create"], in: repo, timeout: 30) else {
                    return .failure(.pullFailed("your changes couldn't be set aside"))
                }
                mine = edits
                if case .failure(let e) = tryMerge([merged, edits], who: who, in: repo) { return .failure(e) }
            }
            // 2. Keep the exact state from before, whatever happens next.
            guard run(["update-ref", "refs/frequency/before-update/\(Int(Date().timeIntervalSince1970))", mine], in: repo, timeout: 10)?.status == 0 else {
                return .failure(.pullFailed("a safety copy of your changes couldn't be made"))
            }
        }

        // 3. Do it. Local work only, so a long wait means a very slow disk, not a lost connection.
        guard let merge = run(who + ["merge", "--ff", "--autostash", "--no-verify", "-m", "Update Frequency, keeping this copy's own changes", latest],
                              in: repo, timeout: 180) else { return .failure(.timedOut) }
        guard merge.status == 0 else {
            let words = merge.stderr + "\n" + merge.stdout
            if words.contains("untracked working tree files") {
                let files = words.split(separator: "\n").filter { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }
                return .failure(.untrackedInTheWay(files))
            }
            return .failure(.pullFailed(firstLine(merge.stderr, status: merge.status)))
        }
        if (merge.stderr + merge.stdout).contains("Applying autostash resulted in conflicts") {
            return .failure(.pullFailed("the update is in, but your uncommitted changes are waiting in git stash"))
        }
        return .success(Pulled(keptOwnChanges: ownCommits || dirty))
    }

    private static func inProgress(_ repo: URL) -> Bool {
        ["MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "rebase-merge", "rebase-apply"].contains { name in
            guard let path = line(["rev-parse", "--git-path", name], in: repo) else { return false }
            return FileManager.default.fileExists(atPath: URL(fileURLWithPath: path, relativeTo: repo).path)
        }
    }

    /// Merges without touching the folder. The new tree, or the files that clash.
    private static func tryMerge(_ sides: [String], who: [String], in repo: URL) -> Result<String, PullError> {
        guard let r = run(who + ["merge-tree", "--write-tree", "--name-only", "--no-messages"] + sides, in: repo, timeout: 60) else {
            return .failure(.timedOut)
        }
        let lines = r.stdout.split(separator: "\n").map(String.init)
        switch r.status {
        case 0:
            guard let tree = lines.first else { return .failure(.pullFailed("the update couldn't be tried out")) }
            return .success(tree)
        case 1:
            return .failure(.conflict(Array(lines.dropFirst())))
        default:
            return .failure(.pullFailed(firstLine(r.stderr, status: r.status)))
        }
    }

    private static func firstLine(_ words: String, status: Int32) -> String {
        // Git's words can hold an address, and an address can hold a sign-in.
        (words.split(separator: "\n").first.map(String.init) ?? "status \(status)")
            .replacingOccurrences(of: "[a-zA-Z+]+://[^ ']+", with: "GitHub", options: .regularExpression)
    }
}
