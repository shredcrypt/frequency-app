import AppKit
import SwiftUI

/// Test app only. `--check-update`: a newer copy of FrequencyTest must already be parked
/// (`scripts/stage-update.sh`). The check presses Restart to Update exactly like the button; the
/// script swaps the app and opens it again with `--check-update-after`, which checks that the copy now
/// running is the parked one and quits. `--check-update-refuse`: a parked copy that was tampered with
/// must be refused before Frequency closes, with the reason shown.
/// `--check-restart`: the top-right button with nothing parked closes and reopens the same copy at once.
/// `--check-quiet-build -appUpdate.repoPath <made-up folder>`: a rebuild note there runs that folder's
/// scripts/install.sh with no card; its failure (FAIL in the note) is shown.
@MainActor
enum UpdateCheck {
    static func runIfAsked() {
        guard AppHome.isTestApp(AppHome.bundleID) else { return }
        let args = CommandLine.arguments
        if args.contains("--check-update") { Task { await press(expectRefusal: false) } }
        if args.contains("--check-update-refuse") { Task { await press(expectRefusal: true) } }
        if args.contains("--check-update-after") { Task { await after() } }
        if args.contains("--check-update-quit") { Task { await quit() } }
        if args.contains("--check-restart") { Task { await pressRestart() } }
        if args.contains("--check-restart-after") { Task { await afterRestart() } }
        if args.contains("--check-quiet-build") { Task { await quietBuild() } }
    }

    private static func hideWindows() {
        for w in NSApp.windows { w.setFrameOrigin(NSPoint(x: -40_000, y: -40_000)); w.orderOut(nil) }
    }

    private static func log(_ name: String, _ ok: Bool, _ detail: String) {
        AppLog.write("check update: \(ok ? "PASS" : "FAIL") \(name) (\(detail))")
    }

    /// `--update-shot <folder>`: a picture of the card as it is now, drawn off screen.
    private static func shot(_ name: String) {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--update-shot"), args.indices.contains(i + 1) else { return }
        let r = ImageRenderer(content: UpdateCard().frame(width: 900).background(Color.white))
        r.scale = 2
        guard let img = r.nsImage, let tiff = img.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            AppLog.write("check update: card picture couldn't be drawn")
            return
        }
        let url = URL(fileURLWithPath: args[i + 1]).appendingPathComponent("update-card-\(name).png")
        try? png.write(to: url)
        AppLog.write("check update: card picture \(url.path)")
    }

    private static func finish() async {
        AppLog.write("check update: done")
        AppLog.flush()
        try? await Task.sleep(for: .milliseconds(300))
        exit(0)
    }

    private static func press(expectRefusal: Bool) async {
        hideWindows()
        let u = AppUpdate.shared
        for _ in 0..<50 where u.ready == nil {
            try? await Task.sleep(for: .milliseconds(100))
            hideWindows()
        }
        guard let ready = u.ready else {
            log("new version offered", false, "nothing parked for running build \(AppUpdate.runningBuild)")
            await finish()
            return
        }
        log("new version offered", true, "parked build \(ready.build), running \(AppUpdate.runningBuild)")
        shot("ready")
        AppLog.write("check update: pressing Restart to Update")
        u.restart(relaunchArgs: expectRefusal ? [] : ["--check-update-after"])
        // A good copy closes the app from here; this check carries on in the copy that opens next.
        for _ in 0..<300 {
            try? await Task.sleep(for: .milliseconds(100))
            hideWindows()
            if u.problem != nil { break }
        }
        if expectRefusal {
            shot("refused")
            log("tampered copy refused before closing", u.problem != nil, u.problem ?? "no reason shown")
            log("still running the old build", AppUpdate.runningBuild != ready.build, "running \(AppUpdate.runningBuild)")
        } else {
            log("app closed for the update", false, u.problem ?? "still open after 30 s")
        }
        await finish()
    }

    /// Quitting normally with a parked copy installs it (no reopen). The next start checks it.
    private static func quit() async {
        hideWindows()
        let u = AppUpdate.shared
        for _ in 0..<50 where u.ready == nil { try? await Task.sleep(for: .milliseconds(100)) }
        log("new version offered before quitting", u.ready != nil, "parked \(u.ready?.build ?? "none"), running \(AppUpdate.runningBuild)")
        AppLog.write("check update: done")
        AppLog.flush()
        NSApp.terminate(nil)
    }

    private static func pressRestart() async {
        hideWindows()
        for _ in 0..<50 where !AppUpdate.shared.startupCheckDone { try? await Task.sleep(for: .milliseconds(100)) }
        let u = AppUpdate.shared
        log("nothing parked", u.ready == nil, "ready=\(u.ready?.build ?? "none")")
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "check.restartPressed")
        u.restartNow(relaunchArgs: ["--check-restart-after"])
        try? await Task.sleep(for: .seconds(20))
        log("app closed for the restart", false, u.problem ?? "still open after 20 s")
        await finish()
    }

    private static func afterRestart() async {
        let took = Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: "check.restartPressed")
        hideWindows()
        let u = AppUpdate.shared
        for _ in 0..<50 where !u.startupCheckDone { try? await Task.sleep(for: .milliseconds(100)) }
        log("same version reopened", took < 10, String(format: "%.1f s after the press, build %@", took, AppUpdate.runningBuild))
        log("no card after a plain restart", !u.showsCard, "showsCard=\(u.showsCard)")
        await finish()
    }

    private static func quietBuild() async {
        hideWindows()
        let u = AppUpdate.shared
        let repo = URL(fileURLWithPath: UserDefaults.standard.string(forKey: "appUpdate.repoPath") ?? "/nonexistent")
        let note = repo.appendingPathComponent(".frequency-rebuild-needed")
        let ran = repo.appendingPathComponent("ran.txt")
        func runs() -> Int { ((try? String(contentsOf: ran, encoding: .utf8)) ?? "").split(separator: "\n").count }
        try? "a change".write(to: note, atomically: true, encoding: .utf8)
        var cardSeen = false
        for _ in 0..<40 { try? await Task.sleep(for: .milliseconds(100)); cardSeen = cardSeen || u.showsCard }
        log("a note builds out of sight", runs() == 1 && !cardSeen, "runs=\(runs()) card=\(cardSeen)")
        try? "FAIL".write(to: note, atomically: true, encoding: .utf8)
        for _ in 0..<60 where u.problem == nil { try? await Task.sleep(for: .milliseconds(100)) }
        log("a failed build says why", u.problem?.contains("error: made-up") == true, u.problem ?? "no card")
        try? await Task.sleep(for: .seconds(2))
        log("a failed build isn't repeated", runs() == 2, "runs=\(runs())")
        await finish()
    }

    private static func after() async {
        hideWindows()
        let u = AppUpdate.shared
        for _ in 0..<100 where !u.startupCheckDone {
            try? await Task.sleep(for: .milliseconds(100))
            hideWindows()
        }
        switch u.outcome {
        case .confirmed(let version)?:
            log("reopened on the new build and checked it", true, "version \(version) build \(AppUpdate.runningBuild)")
        case .failed(let why)?:
            log("reopened on the new build and checked it", false, why)
        case nil:
            log("reopened on the new build and checked it", false, "no update check ran after the restart")
        }
        shot("after")
        log("card shown with the result", u.showsCard, "showsCard=\(u.showsCard)")
        log("parked copy cleared", u.ready == nil, "ready=\(u.ready?.build ?? "none")")
        await finish()
    }
}
