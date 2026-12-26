import AppKit
import CryptoKit
import Foundation

/// "Restart to Update". While Frequency is open, `scripts/install.sh` can't replace it (pages go blank,
/// it can crash), so it parks the new copy in `~/Library/Application Support/Frequency/Update.noindex/`
/// (`scripts/stage-update.sh`). Frequency notices that folder change (no timer), offers one button,
/// and on a press checks the new copy, starts a small script that swaps the app once Frequency has
/// really closed, and opens it again. The copy that opens then checks itself against what was parked
/// (build number, SHA-256 of its program file, where it opened from) and says plainly whether the
/// update went in. Quitting normally while a copy is parked installs it too (checked at the next start).
@MainActor
@Observable
final class AppUpdate {
    static let shared = AppUpdate()

    enum Phase: Equatable { case idle, checking, updatingFromGitHub }

    /// A newer copy is parked and can be installed.
    private(set) var ready: StagedUpdate?
    /// Newer commits exist on GitHub `origin/main` that haven't been pulled locally yet.
    private(set) var remoteUpdate: UpdateLogic.RemoteUpdate?
    private(set) var phase: Phase = .idle
    /// What the last update came to, shown once after the restart.
    private(set) var outcome: UpdateLogic.Outcome?
    /// The parked copy can't be used (shown in the same card, with the reason).
    private(set) var problem: String?
    /// "Later" hides the card for this copy until a newer one is parked.
    private(set) var laterBuild: String?
    /// "Later" hides the GitHub update card until an even newer commit is pushed.
    private(set) var laterRemoteSHA: String?
    /// Seconds remaining before a live update auto-applies (nil when not counting down).
    private(set) var autoApplyCountdown: Int?
    /// The update check after a restart has run (the test app's check waits for it).
    private(set) var startupCheckDone = false

    @ObservationIgnored private var watcher: DispatchSourceFileSystemObject?
    @ObservationIgnored private var repoWatcher: DispatchSourceFileSystemObject?
    /// The `.frequency-rebuild-needed` note (by its date) a build was already started for.
    @ObservationIgnored private var builtNote: Date?
    @ObservationIgnored private var quietBuild: Process?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var restarting = false
    @ObservationIgnored private var poweringOff = false
    @ObservationIgnored private var autoApplyTask: Task<Void, Never>?
    @ObservationIgnored private var lastAppliedCoreSHA: String?
    @ObservationIgnored private var lastGitHubCheck: Date?
    @ObservationIgnored private var checkingGitHub = false
    @ObservationIgnored private var gitHubCheckFailed = false
    /// The build after a GitHub update failed: the card offers Try Again.
    private(set) var canRetryBuild = false
    @ObservationIgnored private var autoRestartAfterQuietBuild = false
    private static let githubCheckInterval: TimeInterval = 15 * 60

    let dir: URL = AppHome.supportURL(bundleID: AppHome.bundleID).appendingPathComponent("Update.noindex", isDirectory: true)
    private var stagedApp: URL { dir.appendingPathComponent(Bundle.main.bundleURL.lastPathComponent, isDirectory: true) }
    private var readyFile: URL { dir.appendingPathComponent("ready.json") }
    private var coreReadyFile: URL { dir.appendingPathComponent("core-ready.json") }
    private var stagedCoreBin: URL { dir.appendingPathComponent("frequency-core.new") }
    private var sessionFile: URL { dir.appendingPathComponent("session.json") }
    private var pendingFile: URL { dir.appendingPathComponent("pending.json") }
    private var resultFile: URL { dir.appendingPathComponent("result.json") }
    private var previousApp: URL { dir.appendingPathComponent("previous.app", isDirectory: true) }
    private var scriptFile: URL { dir.appendingPathComponent("apply.sh") }

    static var runningBuild: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }
    static var runningVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "" }

    var showsCard: Bool {
        outcome != nil || problem != nil || phase == .updatingFromGitHub
            || (ready != nil && ready?.build != laterBuild)
            || (remoteUpdate != nil && remoteUpdate?.remoteSHA != laterRemoteSHA)
    }

    func start() {
        guard !started else { return }
        started = true
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppUpdate.shared.poweringOff = true }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppUpdate.shared.installOnQuit() }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppUpdate.shared.refresh() }
        }
        Task { await checkAfterRestart() }
        refresh()
        watch()
    }

    // MARK: - Parked copy

    /// Reads the parked note again (plus any zero-restart Go core update or repo rebuild trigger). Cheap: one small file.
    func refresh() {
        checkLiveCoreUpdate()
        buildQuietlyIfAsked()
        checkGitHubIfDue()
        let staged = (try? Data(contentsOf: readyFile)).flatMap { try? JSONDecoder().decode(StagedUpdate.self, from: $0) }
        let offer = UpdateLogic.offer(staged, runningBuild: Self.runningBuild, bundleID: AppHome.bundleID)
        if let offer, FileManager.default.fileExists(atPath: stagedApp.path) {
            if ready != offer {
                ready = offer
                problem = nil
                AppLog.write("update: new version ready version=\(offer.version) build=\(offer.build) running=\(Self.runningBuild) auto=\(offer.autoApply == true)")
                if offer.autoApply == true && laterBuild != offer.build {
                    scheduleAutoApply(for: offer)
                }
            }
            return
        }
        if ready != nil { AppLog.write("update: parked copy gone") }
        cancelAutoApply()
        ready = nil
        // A parked copy that isn't newer (already installed, or older) only takes disk space.
        if let staged, !restarting, !UpdateLogic.isNewer(staged.build, than: Self.runningBuild) {
            AppLog.write("update: removed a parked copy that isn't newer (build=\(staged.build) running=\(Self.runningBuild))")
            try? FileManager.default.removeItem(at: readyFile)
            try? FileManager.default.removeItem(at: stagedApp)
        }
    }

    /// Zero-restart hot-reload for `frequency-core` when `scripts/hot-reload-core.sh` stages a binary.
    private func checkLiveCoreUpdate() {
        guard let data = try? Data(contentsOf: coreReadyFile),
              let coreUpdate = try? JSONDecoder().decode(StagedCoreUpdate.self, from: data),
              coreUpdate.bundleID == AppHome.bundleID,
              !coreUpdate.sha256.isEmpty,
              coreUpdate.sha256 != lastAppliedCoreSHA,
              FileManager.default.fileExists(atPath: stagedCoreBin.path) else { return }
        guard Self.sha256(stagedCoreBin) == coreUpdate.sha256 else {
            AppLog.write("update: staged core SHA mismatch, skipping hot-reload")
            return
        }
        lastAppliedCoreSHA = coreUpdate.sha256
        do {
            try AppModel.shared.core.hotReload(from: stagedCoreBin)
            try? FileManager.default.removeItem(at: coreReadyFile)
            try? FileManager.default.removeItem(at: stagedCoreBin)
            AppModel.shared.notice = "Frequency engine updated live (no restart needed)."
            AppLog.write("update: live core hot-reload applied build=\(coreUpdate.build)")
        } catch {
            problem = "Couldn't live-reload the engine: \(error.localizedDescription)"
            AppLog.write("update: live core hot-reload failed: \(error.localizedDescription)")
        }
    }

    private func scheduleAutoApply(for offer: StagedUpdate) {
        cancelAutoApply()
        autoApplyCountdown = 3
        autoApplyTask = Task { @MainActor [weak self] in
            for remaining in stride(from: 3, through: 1, by: -1) {
                guard let self, !Task.isCancelled else { return }
                self.autoApplyCountdown = remaining
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, !Task.isCancelled, self.ready == offer, self.phase == .idle else { return }
            while WhatsAppCalls.shared.incoming != nil && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled, self.ready == offer, self.phase == .idle else { return }
            self.autoApplyCountdown = nil
            self.restart()
        }
    }

    func cancelAutoApply() {
        autoApplyTask?.cancel()
        autoApplyTask = nil
        autoApplyCountdown = nil
    }

    private func locateRepo() -> URL? {
        let home = NSHomeDirectory()
        let candidates = [
            ready?.repo,
            Bundle.main.object(forInfoDictionaryKey: "FQRepoPath") as? String, // the folder it was built from
            UserDefaults.standard.string(forKey: "appUpdate.repoPath"),
            home + "/Claude/Frequency",
            home + "/Frequency",
            home + "/Developer/Frequency",
            home + "/Code/Frequency",
            home + "/Projects/Frequency",
            home + "/Desktop/Frequency",
        ].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let fm = FileManager.default
        return candidates
            .first(where: { fm.fileExists(atPath: $0 + "/scripts/install.sh") })
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    /// Non-blocking, throttled check against GitHub `origin/main` so pushing a commit automatically
    /// surfaces the Update & Restart button on any teammate's Mac cloned from the repo.
    func checkGitHubIfDue(force: Bool = false) {
        guard !AppHome.isTestApp(AppHome.bundleID) else { return }
        guard ready == nil, phase == .idle, quietBuild == nil, !checkingGitHub else { return }
        guard let repo = locateRepo(),
              FileManager.default.fileExists(atPath: repo.appendingPathComponent(".git").path) else { return }
        if !force, let last = lastGitHubCheck, Date().timeIntervalSince(last) < Self.githubCheckInterval { return }
        checkingGitHub = true
        lastGitHubCheck = Date()
        Task {
            let result = await Task.detached(priority: .utility) { Self.probeGitHubUpdate(in: repo) }.value
            checkingGitHub = false
            let signInText = AppLanguageManager.shared.tr("Frequency can't check for updates: GitHub didn't accept this Mac's saved sign-in. Sign in to GitHub again on this Mac, for example with GitHub Desktop.")
            if case .signInRefused = result {
                // Told once each time Frequency is open: it doesn't fix itself, unlike being offline.
                if !signInRefusedShown {
                    signInRefusedShown = true
                    problem = signInText
                    AppLog.write("update: GitHub didn't accept the saved sign-in, so updates can't be checked")
                }
            } else if case .failed(let why) = result {
                if !gitHubCheckFailed { AppLog.write("update: couldn't check GitHub for a newer version: \(why)") } // once, not every try
                gitHubCheckFailed = true
            } else {
                gitHubCheckFailed = false
                signInRefusedShown = false
                if problem == signInText { problem = nil }
            }
            switch result {
            case .update(let found):
                if remoteUpdate != found {
                    remoteUpdate = found
                    AppLog.write("update: GitHub origin/main has a newer commit (\(found.shortRemoteSHA))")
                }
            case .upToDate:
                remoteUpdate = nil
            case .signInRefused:
                break // looked at again after the usual wait
            case .failed:
                // Transient offline/timeout error: preserve any existing update banner and retry sooner (2 min).
                lastGitHubCheck = Date().addingTimeInterval(-(Self.githubCheckInterval - 120))
            }
        }
    }

    private var signInRefusedShown = false

    /// Pulls `origin/main` fast-forward only, builds quietly via `scripts/install.sh`, and restarts.
    func updateFromGitHub() {
        guard phase == .idle, quietBuild == nil, let remote = remoteUpdate, let repo = locateRepo() else { return }
        phase = .updatingFromGitHub
        problem = nil
        outcome = nil
        AppLog.write("update: pulling GitHub update \(remote.shortRemoteSHA) from \(repo.path)")
        Task {
            let pullError = await Task.detached(priority: .userInitiated) { Self.pullMainFastForward(in: repo) }.value
            if let pullError {
                phase = .idle
                let msg = pullError.localizedMessage
                problem = msg
                AppLog.write("update: GitHub pull failed: \(pullError.logDetail)")
                return
            }
            remoteUpdate = nil
            laterRemoteSHA = nil
            let note = repo.appendingPathComponent(".frequency-rebuild-needed")
            do {
                try Self.gitHubNote.write(to: note, options: .atomic)
            } catch {
                phase = .idle
                problem = String(format: AppLanguageManager.shared.tr("Pulled the update, but couldn't start the build: %@"), error.localizedDescription)
                AppLog.write("update: couldn't write rebuild note: \(error.localizedDescription)")
                return
            }
            buildPulledUpdate()
        }
    }

    /// What the note says when it is a GitHub update, so a failed build still says so after Frequency is reopened.
    private static let gitHubNote = Data("github-update\n".utf8)
    private var buildingGitHubUpdate = false

    private func buildPulledUpdate() {
        autoRestartAfterQuietBuild = true
        buildQuietlyIfAsked()
        if quietBuild == nil {
            autoRestartAfterQuietBuild = false
            phase = .idle
            if problem == nil {
                problem = AppLanguageManager.shared.tr("Pulled the update, but the build didn't start. Try restarting Frequency.")
            }
        }
    }

    /// Try Again on the card, after the build of a GitHub update failed. The code is already here, so it only builds.
    func retryBuild() {
        guard canRetryBuild, phase == .idle, quietBuild == nil, let repo = locateRepo() else { return }
        canRetryBuild = false
        problem = nil
        do {
            try Self.gitHubNote.write(to: repo.appendingPathComponent(".frequency-rebuild-needed"), options: .atomic)
        } catch {
            problem = String(format: AppLanguageManager.shared.tr("Pulled the update, but couldn't start the build: %@"), error.localizedDescription)
            AppLog.write("update: couldn't write rebuild note: \(error.localizedDescription)")
            return
        }
        phase = .updatingFromGitHub
        builtNote = nil
        AppLog.write("update: Try Again pressed after a failed build")
        buildPulledUpdate()
    }

    private final class PipeBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func set(_ data: Data) {
            lock.lock()
            storage = data
            lock.unlock()
        }

        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    nonisolated private static func runGit(_ args: [String], in repo: URL, timeout: TimeInterval) -> (status: Int32, stdout: String, stderr: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = repo
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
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

    private enum GitHubProbeResult: Sendable {
        case update(UpdateLogic.RemoteUpdate)
        case upToDate
        case failed(String)
        case signInRefused
    }

    private enum GitPullError: Sendable {
        case statusCheckFailed
        case notOnMain(String)
        case dirtyWorkingTree
        case timedOut
        case pullFailed(String)

        var logDetail: String {
            switch self {
            case .statusCheckFailed: return "git status failed"
            case .notOnMain(let b): return "active branch is \(b), not main"
            case .dirtyWorkingTree: return "dirty working tree"
            case .timedOut: return "git pull timed out"
            case .pullFailed(let d): return d
            }
        }

        @MainActor var localizedMessage: String {
            let lang = AppLanguageManager.shared
            switch self {
            case .statusCheckFailed:
                return lang.tr("Couldn't check your local Frequency folder. Nothing was changed.")
            case .notOnMain(let branch):
                return String(format: lang.tr("Frequency is currently on branch “%@”, not main. Switch back to main before auto-updating."), branch)
            case .dirtyWorkingTree:
                return lang.tr("You have local code edits in Frequency, so auto-update stopped to keep them safe. Pull manually when ready.")
            case .timedOut:
                return lang.tr("GitHub took too long to respond. Try again when your connection is steady.")
            case .pullFailed(let detail):
                return String(format: lang.tr("Couldn't pull the update from GitHub (%@). Nothing was changed."), detail)
            }
        }
    }

    nonisolated private static func probeGitHubUpdate(in repo: URL) -> GitHubProbeResult {
        guard let branchRes = runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: repo, timeout: 4), branchRes.status == 0 else { return .failed("the branch couldn't be read") }
        let activeBranch = branchRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only advertise main-branch GitHub updates when the local repo is actually checked out on main.
        guard activeBranch == "main" else { return .upToDate }
        guard let localRes = runGit(["rev-parse", "HEAD"], in: repo, timeout: 4), localRes.status == 0 else { return .failed("the local version couldn't be read") }
        let localSHA = localRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let lsRes = runGit(["ls-remote", "origin", "refs/heads/main"], in: repo, timeout: 8) else { return .failed("no answer in 8 seconds") }
        guard lsRes.status == 0, let remoteSHA = UpdateLogic.parseLsRemoteSHA(lsRes.stdout, branch: "main") else {
            // Only the kind of problem: git's own words can hold the address of the repo.
            let words = lsRes.stderr.lowercased()
            let signIn = ["authentication failed", "could not read username", "permission denied"].contains(where: words.contains)
                || (words.contains("repository") && words.contains("not found"))
            return signIn ? .signInRefused : .failed("git ended with status \(lsRes.status)")
        }
        let alreadyInHistory: Bool
        if localSHA == remoteSHA {
            alreadyInHistory = true
        } else {
            // If merge-base times out or hits an unexpected git error, bail out rather than risking a false update banner.
            // Exit 0 = already in HEAD; exit 1 = not ancestor; exit 128 = remote commit not fetched locally yet.
            guard let anc = runGit(["merge-base", "--is-ancestor", remoteSHA, "HEAD"], in: repo, timeout: 4),
                  anc.status == 0 || anc.status == 1 || anc.status == 128 else { return .failed("the two versions couldn't be compared") }
            alreadyInHistory = (anc.status == 0)
        }
        if let update = UpdateLogic.remoteUpdate(localSHA: localSHA, remoteSHA: remoteSHA, branch: "main",
                                                 remoteAlreadyInLocalHistory: alreadyInHistory) {
            return .update(update)
        }
        return .upToDate
    }

    nonisolated private static func pullMainFastForward(in repo: URL) -> GitPullError? {
        guard let branchRes = runGit(["rev-parse", "--abbrev-ref", "HEAD"], in: repo, timeout: 4),
              branchRes.status == 0 else {
            return .statusCheckFailed
        }
        let activeBranch = branchRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard activeBranch == "main" else {
            return .notOnMain(activeBranch)
        }
        guard let statusRes = runGit(["status", "--porcelain", "--untracked-files=no"], in: repo, timeout: 5),
              statusRes.status == 0 else {
            return .statusCheckFailed
        }
        if !statusRes.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .dirtyWorkingTree
        }
        guard let pullRes = runGit(["pull", "--ff-only", "origin", "main"], in: repo, timeout: 25) else {
            return .timedOut
        }
        guard pullRes.status == 0 else {
            let detail = pullRes.stderr.split(separator: "\n").first.map(String.init) ?? "status \(pullRes.status)"
            return .pullFailed(detail)
        }
        return nil
    }

    /// An AI tool that can't build leaves `<repo>/.frequency-rebuild-needed`. Frequency then builds the new
    /// version out of sight; the only thing the person sees is "Restart to Update" once it is ready.
    private func buildQuietlyIfAsked() {
        // The test app shares the source folder and must never build the real app; only its own check gets here.
        if AppHome.isTestApp(AppHome.bundleID), !CommandLine.arguments.contains("--check-quiet-build") { return }
        guard quietBuild == nil, let repo = locateRepo() else { return }
        let note = repo.appendingPathComponent(".frequency-rebuild-needed")
        guard let written = (try? FileManager.default.attributesOfItem(atPath: note.path)[.modificationDate]) as? Date,
              written != builtNote else { return }
        builtNote = written
        buildingGitHubUpdate = (try? Data(contentsOf: note)) == Self.gitHubNote

        let log = dir.appendingPathComponent("build.log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["scripts/install.sh"]
        p.currentDirectoryURL = repo
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        // Only ever park the result, also when Frequency is restarted while this runs.
        env["FQ_QUIET_BUILD"] = "1"
        p.environment = env
        // A file, not a pipe: the build carries on when Frequency is restarted in the middle of it.
        if let out = try? FileHandle(forWritingTo: log) {
            p.standardOutput = out
            p.standardError = out
        }
        p.terminationHandler = { done in
            let status = done.terminationStatus
            Task { @MainActor in AppUpdate.shared.quietBuildEnded(status: status, log: log) }
        }
        do {
            try p.run()
            quietBuild = p
            AppLog.write("update: building the new version out of sight from \(repo.path)")
        } catch {
            problem = String(format: AppLanguageManager.shared.tr("The new version couldn't be built: %@ You're still on the version that works."), error.localizedDescription)
            AppLog.write("update: quiet build couldn't start: \(error.localizedDescription)")
        }
    }

    private func quietBuildEnded(status: Int32, log: URL) {
        quietBuild = nil
        let shouldAutoRestart = autoRestartAfterQuietBuild
        autoRestartAfterQuietBuild = false
        if phase == .updatingFromGitHub { phase = .idle }
        if status == 0 {
            AppLog.write("update: quiet build finished")
        } else {
            let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            let why = lines.first { $0.contains("error:") } ?? lines.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? "status \(status)"
            canRetryBuild = buildingGitHubUpdate
            problem = String(format: AppLanguageManager.shared.tr(buildingGitHubUpdate
                ? "The update was downloaded but couldn't be built, so you're still on the version that works. Try again. If it fails again, send this to the person who gave you Frequency: %@"
                : "The new version couldn't be built, so you're still on the version that works. Ask the AI that made the change to fix this: %@"), why)
            AppLog.write("update: quiet build failed status=\(status) \(why)")
        }
        refresh() // the parked copy, or a newer note written while this build ran
        if status == 0 && shouldAutoRestart && phase == .idle {
            if ready != nil {
                cancelAutoApply()
                restart()
            } else {
                problem = AppLanguageManager.shared.tr("Pulled the latest code, but no newer build was staged to install. Try restarting Frequency.")
                AppLog.write("update: quiet build exited 0 after GitHub pull but no newer staged copy was found")
            }
        }
    }

    /// The folder changes when install.sh parks a copy (and the repo folder changes when `.frequency-rebuild-needed` is written): zero timers, zero idle cost.
    private func watch() {
        let fd = open(dir.path, O_EVTONLY)
        if fd >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { AppUpdate.shared.refresh() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            watcher = source
        } else {
            AppLog.write("update: can't watch \(dir.path) (errno \(errno)); a new version shows when Frequency is next in front")
        }
        if let repo = locateRepo() {
            let rfd = open(repo.path, O_EVTONLY)
            if rfd >= 0 {
                let rsource = DispatchSource.makeFileSystemObjectSource(fileDescriptor: rfd, eventMask: [.write, .rename, .delete], queue: .main)
                rsource.setEventHandler {
                    MainActor.assumeIsolated { AppUpdate.shared.refresh() }
                }
                rsource.setCancelHandler { close(rfd) }
                rsource.resume()
                repoWatcher = rsource
            }
        }
    }

    func later() {
        if let ready {
            cancelAutoApply()
            laterBuild = ready.build
            AppLog.write("update: Later pressed for build=\(ready.build)")
            return
        }
        if let remote = remoteUpdate {
            laterRemoteSHA = remote.remoteSHA
            AppLog.write("update: Later pressed for GitHub commit \(remote.shortRemoteSHA)")
        }
    }

    func dismissOutcome() {
        outcome = nil
        problem = nil
        canRetryBuild = false
    }

    // MARK: - The restart button

    /// The button at the top right. Always acts at once: into the new version when one is ready,
    /// otherwise this same version closes and opens again. It never builds and never waits for a build.
    func restartNow(relaunchArgs: [String] = []) {
        guard phase == .idle else { return }
        cancelAutoApply()
        refresh()
        if ready != nil {
            restart(relaunchArgs: relaunchArgs)
        } else {
            reopenSameVersion(relaunchArgs: relaunchArgs)
        }
    }

    private func reopenSameVersion(relaunchArgs: [String]) {
        phase = .checking
        problem = nil
        outcome = nil
        AppLog.write("update: restart pressed, no new version waiting; reopening build=\(Self.runningBuild)")
        saveSessionState()
        let isTest = AppHome.isTestApp(AppHome.bundleID)
        var env = ProcessInfo.processInfo.environment
        env["FQ_DEST"] = Bundle.main.bundleURL.path
        env["FQ_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        env["FQ_LOG"] = dir.appendingPathComponent("update.log").path
        env["FQ_OPEN_ARGS"] = isTest ? "-g -n" : ""
        env["FQ_RELAUNCH_ARGS"] = relaunchArgs.joined(separator: " ")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Detached (`&!`): it must outlive Frequency, which is about to close.
        p.arguments = ["-c", "nohup /bin/zsh -c \"$0\" >/dev/null 2>&1 &!", Self.reopenScript]
        p.environment = env
        do {
            try p.run()
        } catch {
            phase = .idle
            try? FileManager.default.removeItem(at: sessionFile)
            problem = String(format: AppLanguageManager.shared.tr("Frequency couldn't restart: %@ Nothing was changed."), error.localizedDescription)
            AppLog.write("update: couldn't start the restart step: \(error.localizedDescription)")
            return
        }
        p.waitUntilExit()
        restarting = true
        AppLog.write("update: closing Frequency to reopen it")
        AppLog.flush()
        NSApp.terminate(nil)
        // Still here: something stopped Frequency from closing.
        Task {
            try? await Task.sleep(for: .seconds(35))
            restarting = false
            phase = .idle
            try? FileManager.default.removeItem(at: sessionFile)
            problem = AppLanguageManager.shared.tr("Frequency didn't close, so it wasn't restarted. Press the restart button again, or quit Frequency yourself.")
            AppLog.write("update: still open 35 s after asking to close for a restart")
        }
    }

    /// Waits for Frequency (and its helpers) to close, then opens it again. Changes nothing on disk.
    private static let reopenScript = #"""
    log() { print -r -- "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> "$FQ_LOG" }
    inside() { ps -axo comm= | awk -v p="$FQ_DEST/Contents/" 'index($0, p) == 1 { n++ } END { exit !n }' }
    for i in {1..300}; do kill -0 "$FQ_PID" 2>/dev/null || break; sleep 0.1; done
    if kill -0 "$FQ_PID" 2>/dev/null; then log "restart: Frequency didn't close in 30 s, nothing done"; exit 0; fi
    for i in {1..50}; do inside || break; sleep 0.1; done
    log "restart: reopening $FQ_DEST"
    for i in 1 2 3; do
      if [[ -n $FQ_RELAUNCH_ARGS ]]; then /usr/bin/open ${=FQ_OPEN_ARGS} "$FQ_DEST" --args ${=FQ_RELAUNCH_ARGS} >> "$FQ_LOG" 2>&1 && exit 0
      else /usr/bin/open ${=FQ_OPEN_ARGS} "$FQ_DEST" >> "$FQ_LOG" 2>&1 && exit 0; fi
      log "restart: open failed (try $i)"; sleep 1
    done
    """#

    // MARK: - Restart

    /// The button. Checks the parked copy first; closes Frequency only if it's good.
    func restart(relaunchArgs: [String] = []) {
        guard phase == .idle, let staged = ready else { return }
        phase = .checking
        problem = nil
        outcome = nil
        AppLog.write("update: Restart to Update pressed build=\(staged.build)")
        let app = stagedApp
        Task {
            let failure = await Task.detached { Self.verifyParked(app, staged) }.value
            if let failure {
                phase = .idle
                problem = String(format: AppLanguageManager.shared.tr("The new version can't be installed: %@ Nothing was changed. Run the install again to park a fresh copy."), failure)
                AppLog.write("update: parked copy refused: \(failure)")
                return
            }
            do {
                try launchSwap(staged, relaunch: true, relaunchArgs: relaunchArgs)
            } catch {
                phase = .idle
                problem = String(format: AppLanguageManager.shared.tr("The update couldn't start: %@ Nothing was changed."), error.localizedDescription)
                AppLog.write("update: couldn't start the update step: \(error.localizedDescription)")
                return
            }
            AppLog.write("update: closing Frequency for the update")
            AppLog.flush()
            NSApp.terminate(nil)
            // Still here: something stopped Frequency from closing. The script gives up after a minute
            // without changing anything; say so instead of leaving the button spinning.
            try? await Task.sleep(for: .seconds(70))
            let result = (try? Data(contentsOf: resultFile)).flatMap { try? JSONDecoder().decode(UpdateScriptResult.self, from: $0) }
            restarting = false
            phase = .idle
            try? FileManager.default.removeItem(at: pendingFile)
            problem = String(format: AppLanguageManager.shared.tr("The update didn't go in: %@ Press Restart to Update again, or quit Frequency yourself."), result?.reason ?? AppLanguageManager.shared.tr("Frequency didn't close."))
            AppLog.write("update: still open 70 s after asking to close; \(result?.reason ?? "no result")")
        }
    }

    /// Quitting normally while a copy is parked installs it; the next start checks it. Not while the
    /// Mac is shutting down or logging out (the swap could be cut off halfway).
    private func installOnQuit() {
        guard !restarting, !poweringOff, let staged = ready else { return }
        // The test app is installed in place by install-test.sh; only its own check uses this path.
        if AppHome.isTestApp(AppHome.bundleID), !CommandLine.arguments.contains("--check-update-quit") { return }
        do {
            try launchSwap(staged, relaunch: false, relaunchArgs: [])
            AppLog.write("update: installing build=\(staged.build) now that Frequency is closing")
        } catch {
            AppLog.write("update: couldn't install on quit: \(error.localizedDescription)")
        }
        AppLog.flush()
    }

    /// Same checks the script repeats: right app, right build, intact signature, same program file.
    nonisolated private static func verifyParked(_ app: URL, _ staged: StagedUpdate) -> String? {
        guard let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) else {
            return "the new copy is missing or incomplete."
        }
        if info["CFBundleIdentifier"] as? String != staged.bundleID || staged.bundleID != Bundle.main.bundleIdentifier {
            return "the new copy belongs to a different app."
        }
        if info["CFBundleVersion"] as? String != staged.build {
            return "the new copy's version number doesn't match its note."
        }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        check.arguments = ["--verify", "--deep", "--strict", app.path]
        let err = Pipe()
        check.standardError = err
        check.standardOutput = FileHandle.nullDevice
        do { try check.run() } catch { return "its signature couldn't be checked (\(error.localizedDescription))." }
        let errText = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        check.waitUntilExit()
        if check.terminationStatus != 0 {
            // codesign starts with the path ("/…/Frequency.app: a sealed resource is missing"); keep the reason.
            let line = errText.split(separator: "\n").first.map(String.init) ?? ""
            let reason = line.components(separatedBy: ".app: ").last ?? line
            let first = reason.isEmpty ? "status \(check.terminationStatus)" : reason
            return "its signature check failed (\(first))."
        }
        let exeName = info["CFBundleExecutable"] as? String ?? ""
        guard let sha = sha256(app.appendingPathComponent("Contents/MacOS/\(exeName)")) else {
            return "its program file couldn't be read."
        }
        if sha != staged.sha256 { return "its program file isn't the one install.sh parked." }
        return nil
    }

    private func saveSessionState() {
        let model = AppModel.shared
        let state = UpdateSessionState(
            filterKey: StudioMode.filterKey(model.filter),
            splitFilterKey: StudioMode.shared.splitFilter.map(StudioMode.filterKey),
            selectedChatID: model.selectedChatID
        )
        if let data = try? JSONEncoder().encode(state) {
            try? data.write(to: sessionFile, options: .atomic)
        }
    }

    /// Restores the exact active tab, Split View, and chat saved right before a live update swap.
    func restoreSessionIfNeeded() {
        guard let data = try? Data(contentsOf: sessionFile),
              let state = try? JSONDecoder().decode(UpdateSessionState.self, from: data) else { return }
        try? FileManager.default.removeItem(at: sessionFile)
        let model = AppModel.shared
        if let f = StudioMode.filter(fromKey: state.filterKey) {
            model.filter = f
        }
        if let splitKey = state.splitFilterKey, let sf = StudioMode.filter(fromKey: splitKey) {
            StudioMode.shared.openSplit(sf, via: "restore")
        }
        if let chatID = state.selectedChatID {
            model.selectedChatID = chatID
        }
        AppLog.write("update: restored session filter=\(state.filterKey) split=\(state.splitFilterKey ?? "none")")
    }

    private func launchSwap(_ staged: StagedUpdate, relaunch: Bool, relaunchArgs: [String]) throws {
        saveSessionState()
        let pending = PendingUpdate(expectedBuild: staged.build, expectedVersion: staged.version, expectedSHA: staged.sha256,
                                    oldBuild: Self.runningBuild, oldVersion: Self.runningVersion,
                                    appPath: Bundle.main.bundleURL.path, requestedAt: Date().timeIntervalSince1970)
        try? FileManager.default.removeItem(at: resultFile)
        try JSONEncoder().encode(pending).write(to: pendingFile, options: .atomic)
        try Self.script.write(to: scriptFile, atomically: true, encoding: .utf8)
        let isTest = AppHome.isTestApp(AppHome.bundleID)
        var env = ProcessInfo.processInfo.environment
        env["FQ_DIR"] = dir.path
        env["FQ_DEST"] = Bundle.main.bundleURL.path
        env["FQ_STAGED"] = stagedApp.path
        env["FQ_PID"] = String(ProcessInfo.processInfo.processIdentifier)
        env["FQ_BUILD"] = staged.build
        env["FQ_BUNDLE_ID"] = staged.bundleID
        env["FQ_REOPEN"] = relaunch ? "1" : "0"
        // The test app reopens in the background, as a new copy, so a check never takes the screen.
        env["FQ_OPEN_ARGS"] = isTest ? "-g -n" : ""
        env["FQ_RELAUNCH_ARGS"] = relaunchArgs.joined(separator: " ")
        env["FQ_REPO"] = staged.repo ?? ""
        env["FQ_REAL_APP"] = isTest ? "0" : "1"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // Detached (`&!`): the script must outlive Frequency, which is about to close.
        p.arguments = ["-c", "nohup /bin/zsh \"$0\" >/dev/null 2>&1 &!", scriptFile.path]
        p.environment = env
        try p.run()
        p.waitUntilExit()
        restarting = true
    }

    // MARK: - After the restart

    private func checkAfterRestart() async {
        defer { startupCheckDone = true }
        guard let data = try? Data(contentsOf: pendingFile),
              let pending = try? JSONDecoder().decode(PendingUpdate.self, from: data) else { return }
        let result = (try? Data(contentsOf: resultFile)).flatMap { try? JSONDecoder().decode(UpdateScriptResult.self, from: $0) }
        let exe = Bundle.main.executableURL
        let sha = await Task.detached { exe.flatMap { Self.sha256($0) } }.value
        let out = UpdateLogic.outcome(pending: pending, result: result, runningBuild: Self.runningBuild,
                                      runningVersion: Self.runningVersion, runningSHA: sha,
                                      runningPath: Bundle.main.bundleURL.path,
                                      expectedPath: pending.appPath)
        outcome = out
        try? FileManager.default.removeItem(at: pendingFile)
        try? FileManager.default.removeItem(at: resultFile)
        switch out {
        case .confirmed(let version):
            AppLog.write("update: confirmed version=\(version) build=\(Self.runningBuild) sha=\(String(sha?.prefix(12) ?? "")) (was \(pending.oldVersion))")
            // The old copy was kept only until this check passed.
            if FileManager.default.fileExists(atPath: previousApp.path) {
                Self.unregister(previousApp)
                try? FileManager.default.removeItem(at: previousApp)
            }
        case .failed(let why):
            AppLog.write("update: FAILED \(why) script=\(result.map { "ok=\($0.ok) \($0.reason)" } ?? "no result")")
        }
    }

    nonisolated private static func unregister(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
        p.arguments = ["-u", app.path]
        try? p.run()
    }

    nonisolated static func sha256(_ file: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? h.close() }
        var hasher = SHA256()
        do {
            // read(upToCount:) answers nil (not empty data) at the end of the file.
            while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Runs after Frequency has closed. Never touches the app while any part of it is still running;
    /// checks the new copy before and after the swap, puts the old one back if anything is wrong, and
    /// always opens Frequency again (when asked to). Every step goes to update.log in the same folder.
    static let script = #"""
    #!/bin/zsh
    D=$FQ_DIR; DEST=$FQ_DEST; NEW=$FQ_STAGED; PREV=$D/previous.app
    LSREG=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    log() { print -r -- "$(date -u +%Y-%m-%dT%H:%M:%SZ) $*" >> $D/update.log }
    esc() { print -r -- "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n' }
    finish() {
      print -r -- "{\"ok\": $1, \"reason\": \"$(esc "$2")\", \"installedBuild\": \"$(esc "$3")\"}" > $D/result.json.tmp && mv -f $D/result.json.tmp $D/result.json
      log "result ok=$1 build=$3 $2"
    }
    reopen() {
      [[ $FQ_REOPEN == 1 ]] || return 0
      log "opening $DEST"
      if [[ -n $FQ_RELAUNCH_ARGS ]]; then /usr/bin/open ${=FQ_OPEN_ARGS} "$DEST" --args ${=FQ_RELAUNCH_ARGS} >> $D/update.log 2>&1
      else /usr/bin/open ${=FQ_OPEN_ARGS} "$DEST" >> $D/update.log 2>&1; fi || log "open failed"
    }
    fail() { finish false "$1" ""; reopen; exit 0 }
    pids_inside() { ps -axo pid=,comm= | awk -v p="$DEST/Contents/" '{ pid = $1; sub(/^ *[0-9]+ /, ""); if (index($0, p) == 1) print pid }' }
    build_of() { /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$1/Contents/Info.plist" 2>/dev/null }
    id_of() { /usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$1/Contents/Info.plist" 2>/dev/null }

    log "update to build $FQ_BUILD: waiting for pid $FQ_PID to close"
    for i in {1..120}; do kill -0 $FQ_PID 2>/dev/null || break; sleep 0.5; done
    if kill -0 $FQ_PID 2>/dev/null; then finish false "Frequency didn't close within a minute, so nothing was changed." ""; exit 0; fi
    # The engine and the iMessage helper run from inside the app too: wait for them, then ask them to stop.
    for i in {1..30}; do [[ -z "$(pids_inside)" ]] && break; sleep 0.5; done
    if [[ -n "$(pids_inside)" ]]; then
      log "helpers still running after Frequency closed: $(pids_inside | tr '\n' ' ')- stopping them"
      pids_inside | xargs kill -TERM 2>/dev/null; sleep 3
      pids_inside | xargs kill -KILL 2>/dev/null; sleep 1
    fi
    [[ -z "$(pids_inside)" ]] || fail "part of Frequency kept running, so nothing was changed."

    [[ -d $NEW ]] || fail "the new copy was no longer there, so nothing was changed."
    [[ "$(id_of $NEW)" == "$FQ_BUNDLE_ID" ]] || fail "the new copy belongs to a different app, so nothing was changed."
    [[ "$(build_of $NEW)" == "$FQ_BUILD" ]] || fail "the new copy's version number changed, so nothing was changed."
    /usr/bin/codesign --verify --deep --strict "$NEW" >> $D/update.log 2>&1 || fail "the new copy's signature check failed, so nothing was changed."

    rm -rf "$PREV"
    mv "$DEST" "$PREV" 2>> $D/update.log || fail "macOS didn't let the old copy be moved aside, so nothing was changed."
    if ! mv "$NEW" "$DEST" 2>> $D/update.log; then
      mv "$PREV" "$DEST"; fail "macOS didn't let the new copy into Applications; the old one is back."
    fi
    if [[ "$(build_of $DEST)" != "$FQ_BUILD" ]] || ! /usr/bin/codesign --verify --deep --strict "$DEST" >> $D/update.log 2>&1; then
      rm -rf "$DEST"; mv "$PREV" "$DEST"; fail "the copy in Applications didn't check out after the swap; the old one is back."
    fi
    rm -f $D/ready.json
    log "swapped: $DEST is build $(build_of $DEST)"
    # The same logo steps install.sh runs (macOS caches the icon per build).
    touch "$DEST"; $LSREG -f "$DEST"; $LSREG -u "$PREV" 2>/dev/null
    /usr/bin/mdimport "$DEST" 2>/dev/null
    if [[ -n $FQ_REPO && -x $FQ_REPO/build/warm-icon ]]; then $FQ_REPO/build/warm-icon "$FQ_BUNDLE_ID" >/dev/null 2>&1; fi
    [[ $FQ_REAL_APP == 1 ]] && killall usernoted NotificationCenter 2>/dev/null
    if [[ -n $FQ_REPO && -x $FQ_REPO/scripts/refresh-dock.sh ]]; then $FQ_REPO/scripts/refresh-dock.sh "$DEST" >> $D/update.log 2>&1; fi
    finish true "" "$FQ_BUILD"
    reopen
    """#
}
