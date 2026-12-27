import XCTest

/// "Update & Restart" when the person changed their own copy. Real git, throwaway folders.
final class UpdateGitTests: XCTestCase {
    private var root: URL!
    private var github: URL!   // what is on GitHub
    private var mine: URL!     // the person's copy

    private let body = (1...20).map { "line \($0)" }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("update-git-\(UUID().uuidString)")
        github = root.appendingPathComponent("github")
        mine = root.appendingPathComponent("my copy")
        try FileManager.default.createDirectory(at: github, withIntermediateDirectories: true)
        git(["init", "-q", "-b", "main"], github)
        identity(github)
        write("a.txt", body, github); write("b.txt", ["b"], github)
        commit("first", github)
        git(["clone", "-q", github.path, mine.path], root)
        identity(mine)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    @discardableResult private func git(_ args: [String], _ at: URL) -> String {
        let r = UpdateGit.run(args, in: at, timeout: 20)
        XCTAssertEqual(r?.status, 0, "git \(args): \(r?.stderr ?? "no answer")")
        return (r?.stdout ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private func identity(_ at: URL) { git(["config", "user.name", "Ann"], at); git(["config", "user.email", "ann@example.test"], at) }
    private func write(_ name: String, _ lines: [String], _ at: URL) {
        try! (lines.joined(separator: "\n") + "\n").write(to: at.appendingPathComponent(name), atomically: true, encoding: .utf8)
    }
    private func read(_ name: String) -> String { (try? String(contentsOf: mine.appendingPathComponent(name), encoding: .utf8)) ?? "missing" }
    private func commit(_ message: String, _ at: URL) { git(["add", "-A"], at); git(["commit", "-q", "-m", message], at) }
    private func changed(_ line: Int, _ text: String) -> [String] { var b = body; b[line - 1] = text; return b }
    private func publish(_ line: Int = 1, _ text: String = "from the update") { write("a.txt", changed(line, text), github); commit("update", github) }
    private var hasUpdate: Bool { if case .update = UpdateGit.probe(in: mine, remote: github.path) { return true }; return false }
    private func pull() -> Result<UpdateGit.Pulled, UpdateGit.PullError> { UpdateGit.pull(in: mine, remote: github.path) }

    func testUntouchedCopy() {
        XCTAssertEqual(UpdateGit.probe(in: mine, remote: github.path), .upToDate)
        publish()
        XCTAssertTrue(hasUpdate)
        XCTAssertEqual(pull(), .success(.init(keptOwnChanges: false)))
        XCTAssertTrue(read("a.txt").contains("from the update"))
        XCTAssertEqual(UpdateGit.probe(in: mine, remote: github.path), .upToDate)
        XCTAssertEqual(git(["rev-parse", "HEAD"], mine), git(["rev-parse", "HEAD"], github), "a plain update, no extra commit")
    }

    func testUncommittedChangesAreKept() {
        write("a.txt", changed(20, "mine"), mine)
        write("notes.txt", ["never added"], mine)
        publish()
        XCTAssertTrue(hasUpdate, "own changes never hide the update card")
        XCTAssertEqual(pull(), .success(.init(keptOwnChanges: true)))
        XCTAssertTrue(read("a.txt").contains("from the update") && read("a.txt").contains("mine"))
        XCTAssertEqual(read("notes.txt"), "never added\n")
        XCTAssertEqual(git(["status", "--porcelain"], mine), "M a.txt\n?? notes.txt", "still uncommitted, as before")
        XCTAssertEqual(git(["stash", "list"], mine), "")
        XCTAssertEqual(UpdateGit.probe(in: mine, remote: github.path), .upToDate)
    }

    func testOwnCommitsAndUncommittedChangesTogether() {
        write("a.txt", changed(20, "my commit"), mine); commit("mine", mine)
        write("b.txt", ["b", "my edit"], mine)
        publish()
        XCTAssertTrue(hasUpdate)
        XCTAssertEqual(pull(), .success(.init(keptOwnChanges: true)))
        XCTAssertTrue(read("a.txt").contains("from the update") && read("a.txt").contains("my commit"))
        XCTAssertTrue(read("b.txt").contains("my edit"))
        XCTAssertEqual(UpdateGit.probe(in: mine, remote: github.path), .upToDate)
        // And the next update still comes and still goes in.
        publish(10, "the next update")
        XCTAssertTrue(hasUpdate)
        XCTAssertEqual(pull(), .success(.init(keptOwnChanges: true)))
        XCTAssertTrue(read("a.txt").contains("the next update") && read("a.txt").contains("my commit") && read("b.txt").contains("my edit"))
    }

    func testOwnBranchStillGetsUpdates() {
        git(["checkout", "-q", "-b", "my-version"], mine)
        write("b.txt", ["mine"], mine); commit("mine", mine)
        publish()
        XCTAssertTrue(hasUpdate)
        XCTAssertEqual(pull(), .success(.init(keptOwnChanges: true)))
        XCTAssertEqual(git(["branch", "--show-current"], mine), "my-version")
        XCTAssertEqual(read("b.txt"), "mine\n")
        XCTAssertTrue(read("a.txt").contains("from the update"))
    }

    func testSameLinesChangeNothing() {
        // Uncommitted
        write("a.txt", changed(1, "mine"), mine)
        publish()
        let head = git(["rev-parse", "HEAD"], mine)
        XCTAssertEqual(pull(), .failure(.conflict(["a.txt"])))
        XCTAssertTrue(read("a.txt").contains("mine") && !read("a.txt").contains("<<<<"))
        XCTAssertEqual(git(["rev-parse", "HEAD"], mine), head)
        // Committed
        commit("mine", mine)
        let mineHead = git(["rev-parse", "HEAD"], mine)
        XCTAssertEqual(pull(), .failure(.conflict(["a.txt"])))
        XCTAssertEqual(git(["rev-parse", "HEAD"], mine), mineHead)
        XCTAssertEqual(git(["status", "--porcelain"], mine), "")
        XCTAssertTrue(hasUpdate, "and it is still offered")
    }

    func testANewFileWithTheSameNameIsNeverOverwritten() {
        write("new.txt", ["mine"], mine)
        write("b.txt", ["b", "my edit"], mine)
        write("new.txt", ["theirs"], github); commit("update", github)
        XCTAssertEqual(pull(), .failure(.untrackedInTheWay(["new.txt"])))
        XCTAssertEqual(read("new.txt"), "mine\n")
        XCTAssertTrue(read("b.txt").contains("my edit"), "the uncommitted change came back")
    }

    func testSafetyCopyHoldsTheStateFromBefore() {
        write("a.txt", changed(20, "mine"), mine)
        publish()
        _ = pull()
        let ref = git(["for-each-ref", "--format=%(refname)", "refs/frequency/before-update"], mine)
        XCTAssertFalse(ref.isEmpty)
        let before = git(["show", "\(ref):a.txt"], mine)
        XCTAssertTrue(before.contains("mine") && !before.contains("from the update"))
    }

    func testUnfinishedMergeIsLeftAlone() {
        write("a.txt", changed(1, "mine"), mine); commit("mine", mine)
        publish()
        git(["fetch", "-q", github.path, "main"], mine)
        _ = UpdateGit.run(["merge", "FETCH_HEAD"], in: mine, timeout: 20) // stops halfway
        XCTAssertEqual(pull(), .failure(.unfinishedMerge))
        XCTAssertTrue(read("a.txt").contains("<<<<"))
    }

    func testGitHubNotReachable() {
        let nowhere = root.appendingPathComponent("nowhere").path
        guard case .failed = UpdateGit.probe(in: mine, remote: nowhere) else { return XCTFail() }
        guard case .failure(.pullFailed) = UpdateGit.pull(in: mine, remote: nowhere) else { return XCTFail() }
    }

    func testUpdatesComeFromFrequencysOwnRepository() {
        let s = "maker/app"
        func pick(_ lines: String) -> String { UpdateLogic.updateRemote(lines, source: s) }
        XCTAssertEqual(pick("origin\thttps://github.com/maker/app.git (fetch)\norigin\thttps://github.com/maker/app.git (push)"), "origin")
        XCTAssertEqual(pick("origin\tgit@github.com:Maker/App.git (fetch)"), "origin")
        // origin is their own copy now: the maker's repository is still found.
        XCTAssertEqual(pick("origin\thttps://github.com/ann/app.git (fetch)\nupstream\thttps://user@github.com/maker/app (fetch)"), "upstream")
        XCTAssertEqual(pick("origin\thttps://github.com/ann/app.git (fetch)"), "https://github.com/maker/app.git")
        XCTAssertEqual(pick("origin\thttps://github.com/maker/app-two.git (fetch)"), "https://github.com/maker/app.git")
        XCTAssertEqual(pick(""), "https://github.com/maker/app.git")
    }
}
