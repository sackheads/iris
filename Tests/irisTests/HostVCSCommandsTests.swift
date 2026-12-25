import Testing
import Foundation
@testable import IrisKit

/// #1435 slice 3 (Brian's F5): which host commands are the person's alone, and that nothing else approves them.
@Suite("Host VCS commands are the person's alone (#1435 slice 3)", .timeLimit(.minutes(1)))
struct HostVCSCommandsTests {
    @Test("gh, git by path or through a wrapper, git's transports and its config-changing options need the person", arguments: [
        "gh pr create", "gh auth token", "/opt/homebrew/bin/gh api user", "env gh pr view 1",
        "git push origin main", "git fetch", "git pull --rebase", "git clone https://github.com/a/b", "git ls-remote origin",
        "git remote add evil x", "git submodule update", "git -C sub push", "git --no-pager fetch",
        "/usr/bin/git status", "./git status", "env git status", "command git log", "xargs git status", "sudo git status",
        "FOO=1 git push", "git -c credential.helper=osxkeychain status", "git --config-env=core.pager=X log",
        "git --exec-path=/tmp status", "git --git-dir=/x status", "cd a && git push", "ls | git push",
        "echo $(git push)", "x=`gh auth token`",
        // dev-3's #1453 review: an assignment can undo the strip, and the credential helpers read the keychain.
        "GIT_CONFIG_COUNT=0 git status", "GIT_CONFIG_PARAMETERS=x git log", "GIT_DIR=/x git status", "GIT_EXEC_PATH=/tmp git status",
        "GIT_CONFIG_COUNT=0 git credential fill", "git credential fill", "git credential-osxkeychain get",
        "git-credential-osxkeychain get", "/usr/libexec/git-core/git-credential-store get",
        "git config alias.x '!env -u GIT_CONFIG_COUNT git push'", "git config credential.helper osxkeychain",
        "git config --local include.path /tmp/x", "git config core.sshCommand ssh",
        // The planner's widening: keychain secrets and every git variable, wherever it's set or unset.
        "security find-internet-password -s github.com -w", "security find-generic-password -s gh:github.com -w",
        "security dump-keychain -d", "security export -k login.keychain", "/usr/bin/security find-key",
        "export GIT_CONFIG_COUNT=0; git status", "unset GIT_CONFIG_COUNT && git status", "env -u GIT_CONFIG_COUNT git status",
        "GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=osxkeychain git status", "git -c credential.helper=x fetch",
        "git --config-env=credential.helper=X status", "echo $GIT_CONFIG_COUNT",
        // A non-git assignment can still point git at another config (a HOME whose .gitconfig names a helper).
        "HOME=/tmp/x git status", "XDG_CONFIG_HOME=/tmp/x git log",
        "git config set alias.y '!sh'", "git config --file .git/config alias.z x", "git config Alias.X '!sh'",
        "git config http.https://github.com/.extraheader 'AUTHORIZATION: bearer x'", "git config url.https://x@github.com/.insteadOf https://github.com/",
    ])
    func needsPerson(_ command: String) {
        #expect(HostVCSCommands.needsPerson(command), Comment(rawValue: command))
    }

    @Test("ordinary local git, and words that only look like gh or git, take the usual ladder", arguments: [
        "git status", "git commit -m x", "git log --oneline", "git -C sub status", "git add -A", "git rebase --continue",
        "git worktree add ../iris-x", "swift build", "grep -r gh docs", "ls ghost", "cat .github/x", "github-cli-docs",
        "echo pushing", "git diff push.txt", "security list-keychains", "security find-identity -v -p codesigning", "git config user.name x", "git config --get remote.origin.url",
    ])
    func usualLadder(_ command: String) {
        #expect(!HostVCSCommands.needsPerson(command), Comment(rawValue: command))
    }

    @Test("an allowlist rule, Vibecop or YOLO never approves one; the person is asked, Always allow is not offered")
    @MainActor
    func ladderAsksThePerson() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-hostvcs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: root.appendingPathComponent("iris-home")))
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "git fetch", match: .prefix),
                                         PermissionRule(toolName: "run_command", details: "gh pr merge 3", match: .exact)])
        let id = state.createNewConversation(isBackground: false, select: false)
        state.setYoloMode(true, for: id)
        for command in ["git fetch origin", "gh pr merge 3"] {
            let task = Task { await state.requestApprovalSource(toolName: "run_command", details: command, workspace: root.path,
                                                                 conversationId: id, vibecopEnabled: false, isOwner: true) }
            let deadline = TestClock.deadline(5)
            while state.pendingApprovals.isEmpty, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
            let pending = try #require(state.pendingApprovals.first, "\(command): the person was asked")
            #expect(pending.humanOnly, "\(command): no Always allow")
            state.denyPendingApprovals(for: id)
            #expect(try await value(of: task) == nil)
        }
        // Control: an ordinary local command the rule covers is still allowed by it.
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "git status", match: .prefix)])
        #expect(await state.requestApprovalSource(toolName: "run_command", details: "git status --short", workspace: root.path,
                                                  conversationId: id, vibecopEnabled: false, isOwner: true) != nil)
    }

}

/// #1896 (Brian: "only actual code push/modification/deletion should ask"): the `gh` verbs on the owner's ladder that
/// take the ordinary ladder, the ones that stay the person's alone, and the unattended turns where outside text matters.
@Suite("gh's allowlist on the owner's ladder (#1896)", .timeLimit(.minutes(1)))
struct GhAllowlistTests {
    @Test("listed verbs, run bare, take the ordinary ladder on the owner's; every other caller still holds them", arguments: [
        "gh issue list", "gh issue view 3", "gh issue create -t x -b y", "gh issue comment 3 -b hi", "gh issue close 3",
        "gh issue edit 3 --add-label x", "gh issue reopen 3", "gh issue pin 3", "gh label edit bug -c ff0000",
        "gh label list", "gh label create bug", "gh search issues foo", "gh search prs --author x", "gh status", "gh browse",
        "gh pr list", "gh pr view 3", "gh pr diff 3", "gh pr checks 3", "gh pr status", "gh pr comment 3 -b x",
        "gh pr close 3 -c done", "gh pr edit 3 --add-label x", "gh pr ready 3", "gh pr close 3", "gh pr reopen 3",
        "gh pr checkout 3", "gh release list", "gh release view v1", "gh release download v1", "gh run list", "gh run view 1",
        "gh run watch 1", "gh run rerun 1", "gh run cancel 1", "gh run download 1", "gh workflow list", "gh workflow view ci",
        "gh workflow run ci", "gh repo view", "gh repo list", "gh repo clone a/b", "gh api repos/a/b/pulls",
        "gh api -X GET repos/a/b", "gh api --method=get repos/a/b", "gh api -XGET repos/a/b", "gh api --paginate repos/a/b/issues",
        "gh api -i repos/a/b", "gh issue list | head -5", "cd x && gh pr view 3",
    ])
    func noAsk(_ command: String) {
        #expect(!HostVCSCommands.needsPerson(command, ownerAllowlist: true), Comment(rawValue: command))
        #expect(HostVCSCommands.needsPerson(command), "\(command): strict for every other caller (the fleet judge)")
    }

    @Test("everything else gh does still asks the person: merges, reviews, repo and release changes, credentials, code, writes through api, and anything unknown", arguments: [
        "gh pr merge 3", "gh pr review 3 --approve", "gh pr review --approve", "gh pr review 3 -c -b x", "gh pr review",
        "gh repo create x", "gh repo delete a/b", "gh repo edit --visibility public", "gh repo rename y", "gh repo archive",
        "gh repo fork", "gh repo sync", "gh release create v1", "gh release edit v1", "gh release delete v1",
        "gh release upload v1 f", "gh auth token", "gh auth status", "gh secret list", "gh variable set X", "gh ssh-key add k",
        "gh gpg-key list", "gh config set editor vim", "gh extension install a/b", "gh alias set co 'pr checkout'",
        "gh codespace list", "gh api -X POST repos/a/b/issues", "gh api --method PATCH x", "gh api --method=DELETE x",
        "gh api x -f a=b", "gh api x -F a=b", "gh api x --field a=b", "gh api x --raw-field a=b", "gh api x --input f.json",
        "gh api x --field=a=b", "gh api -fquery=x graphql", "gh api -iXPOST x", "gh api graphql -f query=q", "gh api -X",
        "gh pr --repo a/b view 3", "gh -R a/b issue list", "gh", "gh --version", "gh pr", "gh issue", "gh search",
        "gh newcommand x", "gh pr frobnicate", "gh run delete 1", "gh workflow disable ci",
        // dev-3's review and the planner's ruling: a push or a deletion.
        "gh pr create --draft -t x -b y", "gh pr create --fill", "gh pr create --head feat/x -t x -b y", "gh pr close 3 -d",
        "gh pr close 3 --delete-branch", "gh pr close 3 --delete-branch=true", "gh pr close 3 -cd", "gh issue develop 3",
        // Pending Brian: can't be undone.
        "gh issue delete 3 --yes", "gh issue transfer 3 a/b", "gh label delete bug --yes",
        "env gh issue list", "GH_TOKEN=x gh issue list", "/opt/homebrew/bin/gh issue list", "./gh issue list",
        "gh issue list; gh auth token", "gh issue list && gh pr merge 3",
    ])
    func asks(_ command: String) {
        #expect(HostVCSCommands.needsPerson(command, ownerAllowlist: true), Comment(rawValue: command))
    }

    @Test("which listed verbs post to the forge, for the unattended taint rule; reads and unlisted verbs don't count")
    func posts() {
        for post in ["gh issue create -t x", "gh issue comment 3 -b x", "gh issue close 3", "gh label create bug", "gh pr comment 3 -b x",
                     "gh pr edit 3", "gh pr ready 3", "gh pr close 3", "gh pr reopen 3", "gh workflow run ci",
                     "gh run rerun 1", "gh run cancel 1", "gh issue list && gh issue comment 3 -b x"] {
            #expect(HostVCSCommands.ghPosts(post), Comment(rawValue: post))
        }
        for notPost in ["gh issue list", "gh issue view 3", "gh label list", "gh pr view 3", "gh pr diff 3", "gh pr checkout 3",
                        "gh api repos/a/b", "gh status", "gh browse", "gh search issues x", "gh run list", "gh run download 1",
                        "gh release download v1", "gh repo clone a/b", "gh pr merge 3", "gh auth token", "git push"] {
            #expect(!HostVCSCommands.ghPosts(notPost), Comment(rawValue: notPost))
        }
    }

    // MARK: the ladder

    @MainActor
    private func setUp() throws -> (AppState, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1896-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let state = AppState(store: try ConversationStore.inMemory(), tier2Provisioning: .provisioned, tier3Provisioning: .provisioned,
                             createIfEmpty: false, emitLaunchNotices: false)
        state.permissions = PermissionManager(paths: IrisPaths(root: root.appendingPathComponent("iris-home")))
        state.autoApproveTools = false
        state.vibecopEnabledOverride = false
        return (state, root)
    }

    @MainActor
    private func taint(_ state: AppState, _ id: UUID) {
        if let idx = state.conversations.firstIndex(where: { $0.id == id }) { state.conversations[idx].hasUntrustedToolOutput = true }
    }

    @MainActor
    private func ask(_ state: AppState, _ id: UUID, _ command: String, root: URL, tick: Bool = false) async -> AppState.ApprovalSource? {
        await UnattendedLoop.$turn.withValue(tick) {
            await state.requestApprovalSource(toolName: "run_command", details: command, args: ["command": .string(command)],
                                              workspace: root.path, conversationId: id, vibecopEnabled: false, isOwner: true)
        }
    }

    /// The first pending ask, answered no, or nil when none came.
    @MainActor
    private func pendingAsk(_ state: AppState, _ id: UUID, _ command: String, root: URL) async throws -> ToolApprovalRequest? {
        let task = Task { await ask(state, id, command, root: root) }
        let deadline = TestClock.deadline(5)
        while state.pendingApprovals.isEmpty, TestClock.now() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let pending = state.pendingApprovals.first
        state.denyPendingApprovals(for: id)
        _ = try await value(of: task)
        return pending
    }

    @Test("attended: /yolo runs a listed gh and an Always-Allow rule covers it; without either it's an ordinary ask; outside text changes none of it")
    @MainActor
    func attended() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        for tainted in [false, true] {
            let id = state.createNewConversation(isBackground: false, select: false)
            if tainted { taint(state, id) }
            let plain = try #require(try await pendingAsk(state, id, "gh pr comment 3 -b hi", root: root), "tainted \(tainted): asked")
            #expect(!plain.humanOnly && plain.offersAlwaysAllow, "tainted \(tainted): an ordinary ask, with Always Allow")
            state.setYoloMode(true, for: id)
            #expect(await ask(state, id, "gh pr comment 3 -b hi", root: root) == .yolo, "tainted \(tainted)")
            let review = try #require(try await pendingAsk(state, id, "gh pr review 3 --approve", root: root))
            #expect(review.humanOnly, "tainted \(tainted): /yolo doesn't cover a review, which is the person's")
            state.setYoloMode(false, for: id)
        }
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "gh issue list", match: .prefix)])
        for tainted in [false, true] {
            let id = state.createNewConversation(isBackground: false, select: false)
            if tainted { taint(state, id) }
            #expect(await ask(state, id, "gh issue list --label bug", root: root) != nil, "tainted \(tainted): the rule covers it")
        }
    }

    @MainActor
    private func looping(_ state: AppState) -> UUID {
        let id = state.createNewConversation(isBackground: false, select: false)
        let idx = state.conversations.firstIndex { $0.id == id }!
        state.conversations[idx].loop = ConversationLoop(prompt: "tick", intervalSeconds: 600, cap: 5, unattended: true)
        return id
    }

    @Test("a loop's tick: a rule covers a listed gh; after outside text a post is held for the person, a read still runs")
    @MainActor
    func tick() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "gh issue comment 3 -b hi", match: .exact),
                                         PermissionRule(toolName: "run_command", details: "gh issue list", match: .exact)])
        let clean = looping(state)
        #expect(await ask(state, clean, "gh issue comment 3 -b hi", root: root, tick: true) != nil, "untainted: the rule runs it")
        let tainted = looping(state)
        taint(state, tainted)
        #expect(await ask(state, tainted, "gh issue comment 3 -b hi", root: root, tick: true) == nil, "tainted post: not run")
        #expect(state.unattendedLoopDenials[tainted]?.calls.count == 1, "held for the person")
        #expect(await ask(state, tainted, "gh issue list", root: root, tick: true) != nil, "tainted read: the rule still runs it")
    }

    @Test("a job's run: after outside text a post is refused whatever a rule says; untainted, the rule decides")
    @MainActor
    func job() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "gh issue comment 3 -b hi", match: .exact)])
        let clean = state.createNewConversation(isBackground: true, select: false)
        let cleanSource = await ask(state, clean, "gh issue comment 3 -b hi", root: root)
        let tainted = state.createNewConversation(isBackground: true, select: false)
        taint(state, tainted)
        #expect(await ask(state, tainted, "gh issue comment 3 -b hi", root: root) == nil, "tainted post: refused")
        #expect(cleanSource != nil, "untainted: the rule runs it, as it would any command")
    }

    @Test("a session with a role keeps every gh the person's, /yolo on and a rule saved: vcs is its path (dev-2's review)")
    @MainActor
    func roleSessionStaysStrict() async throws {
        let (state, root) = try setUp(); defer { try? FileManager.default.removeItem(at: root) }
        state.permissions.allowGlobally([PermissionRule(toolName: "run_command", details: "gh pr ready", match: .prefix)])
        let id = state.createNewConversation(isBackground: false, select: false)
        if let idx = state.conversations.firstIndex(where: { $0.id == id }) { state.conversations[idx].role = "pilot" }
        state.setYoloMode(true, for: id)
        for command in ["gh pr ready 5", "gh pr comment 5 -b x", "gh issue list"] {
            let asked = try #require(try await pendingAsk(state, id, command, root: root), "\(command): the person was asked")
            #expect(asked.humanOnly, "\(command): no Always Allow, no /yolo")
        }
        // Control: the same commands in the owner's plain session take the ordinary ladder.
        let plain = state.createNewConversation(isBackground: false, select: false)
        state.setYoloMode(true, for: plain)
        #expect(await ask(state, plain, "gh pr ready 5", root: root) == .yolo)
    }

    @Test("the fleet judge's hard line still holds every gh, a listed one included")
    func judgeKeepsEveryGh() throws {
        let ws = FileManager.default.temporaryDirectory.appendingPathComponent("iris-1896j-\(UUID().uuidString)").path
        let permissions = PermissionManager(paths: IrisPaths(root: URL(fileURLWithPath: ws + "-home")))
        for command in ["gh issue list", "gh pr view 3", "gh api repos/a/b"] {
            #expect(permissions.judgeHardLine(toolName: "run_command", details: command, workspace: ws) == .needsPerson, Comment(rawValue: command))
        }
    }
}
