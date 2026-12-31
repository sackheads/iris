import Foundation

/// Talks to GitHub as Iris's own account (#966; the login is the user's setting, #1184): opens PRs,
/// comments, and approves *routine* (docs/assets) PRs, through three host-side tools. The account is
/// Iris's own contributor credential (spec §3-§4): the goal is identity separation from `@bnaylor`, not
/// hiding the credential. The token is stored under its own Keychain service and this client
/// still keeps it out of every tool result and error string, as defence in depth. Approval is
/// the one locked-down axis: `CODEOWNERS` makes her approval count only for docs and assets, and
/// `approve` refuses anything else before it submits (spec §3.3).
///
/// Every call checks the repo against the user's allowlist first and builds no request, reads no
/// token and touches no network for one that is not on it (spec §3.2). Everything returned to the
/// model goes through `sanitize`, which removes the token and bounds what GitHub said.
struct GitHubProxyClient {
    let keychain: KeychainManager
    let isRepoAllowed: @Sendable (String) -> Bool
    let transport: GitHubTransport
    /// #1914: why the token a request just read mayn't be used, or nil (`ConfigManager.gitHubTokenRefusal`). Injectable
    /// so a test passes its own config's.
    let tokenRefusal: @Sendable (String) -> String?
    /// #1908: the configured login and what the identity check last recorded for it (`ConfigManager.githubIdentity`),
    /// for `vcs whoami`. Injectable so a test passes its own.
    let identity: @Sendable () -> (login: String?, check: IdentityCheck?)

    init(keychain: KeychainManager = .shared,
         isRepoAllowed: @escaping @Sendable (String) -> Bool = { ConfigManager.shared.isGitHubRepoAllowed($0) },
         transport: GitHubTransport = URLSessionGitHubTransport(),
         tokenRefusal: @escaping @Sendable (String) -> String? = { ConfigManager.shared.gitHubTokenRefusal($0) },
         identity: @escaping @Sendable () -> (login: String?, check: IdentityCheck?) = {
             (ConfigManager.shared.githubLogin(), ConfigManager.shared.githubIdentity)
         }) {
        self.keychain = keychain
        self.isRepoAllowed = isRepoAllowed
        self.transport = transport
        self.tokenRefusal = tokenRefusal
        self.identity = identity
    }

    /// #1908: which account `vcs` acts as, from what the identity check recorded: no request, and never the token or its
    /// fingerprint. Anything short of a match is said plainly, in fixed words, so an unconfirmed login is never claimed.
    func whoami() -> String {
        let (login, check) = identity()
        guard let login else { return "No GitHub account is configured, so vcs acts as no one." }
        let shownLogin = Self.shown(login)
        switch check {
        case .match? where credentialRefusal() != nil:
            // #1914: the stored token changed since the check (`iris --set-github-token`); the refusal starts the re-check.
            return "Not verified: GitHub's token changed since Iris checked \(shownLogin)'s account; it's being re-checked, so vcs acts as no one until it is."
        case .match?:
            return "vcs acts on GitHub as \(shownLogin): verified, the token is that account's."
        case nil:
            return "Not verified yet: the identity check for \(shownLogin) hasn't finished, so vcs acts as no one until it does."
        case .mismatch(let actual)?:
            return "Mismatch: the token is \(Self.shown(actual))'s, not the configured \(shownLogin)'s, so vcs acts as no one."
        case .unverified?:
            return "Unverified: the identity check didn't confirm the token is \(shownLogin)'s (it may be wrong or revoked, or "
                + "GitHub may be unreachable), so vcs acts as no one; it's retried."
        }
    }

    /// #1914: what a request says when the stored token isn't the one the identity check verified, as when another
    /// process replaced it (`iris --set-github-token`). The check is dropped and runs again on the next turn.
    static let tokenChangedRefusal = "Refused: GitHub's token changed since Iris checked its account; re-checking it. Try again in a moment."
    /// #1914: what a request says when the stored token is the checked one but the check didn't confirm it's the configured
    /// account's (another account's, unverified, or a re-check still running).
    static let tokenUnconfirmedRefusal = "Refused: Iris hasn't confirmed GitHub's token is the configured account's, so it isn't used."


    /// #1914: the token for a role command (#1837), only as a request would use it (`ConfigManager.gitHubTokenRefusal`):
    /// not one another process swapped in since the identity check (the check runs again), and not one the check didn't
    /// match (dev-1's and dev-2's reviews). Before any check, the stored token, as before.
    static func checkedToken(keychain: KeychainManager, config: ConfigManager) -> String? {
        token(keychain: keychain).flatMap { config.gitHubTokenRefusal($0) == nil ? $0 : nil }
    }

    /// #1914 (Brian's review): `tokenRefusal` for the stored token, for the git the mirror runs, whose credential helper
    /// is another process that can't drop this one's match: checked here first, so a swapped token gets a plain refusal
    /// and its re-check, not git's own auth failure. Nil with no token (the helper sends nothing then anyway).
    func credentialRefusal() -> String? {
        Self.token(keychain: keychain).flatMap(tokenRefusal)
    }

    /// Whether the account's PAT is present. The credential gate for the three `github_*` tool
    /// declarations (Invariant 6): absent, the tools are not offered at all.
    static func hasToken(keychain: KeychainManager) -> Bool {
        token(keychain: keychain) != nil
    }

    /// The most repositories the allowed list holds: more than a person lists by hand, and a bound on
    /// what a stored list costs every call.
    static let maxAllowedRepos = 50

    enum RepoListCheck: Equatable {
        case ok([String])
        case invalid(String)
        case tooMany
    }

    /// The list a set of names would be saved as: each trimmed, `isOwnerName`, repeats dropped (first
    /// kept), at most `maxAllowedRepos`. The one definition the headless setter and the Settings pane
    /// share, so what can be stored does not depend on which of them stored it.
    static func checkRepoList(_ names: [String]) -> RepoListCheck {
        var list: [String] = []
        for raw in names {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isOwnerName(name) else { return .invalid(name) }
            if !list.contains(name) { list.append(name) }
        }
        return list.count > maxAllowedRepos ? .tooMany : .ok(list)
    }

    enum LoginCheck: Equatable {
        case ok(String)
        case empty
        case invalid
    }

    /// GitHub's rule for a username: 1 to 39 letters, digits and single hyphens, not starting or
    /// ending with one. The login goes into `git config`, a credential line and a file's contents, so
    /// the set is held strictly: nothing else can reach any of them. The one definition the pane,
    /// the headless setter and the stored value's reader share.
    static func checkLogin(_ raw: String) -> LoginCheck {
        let login = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty else { return .empty }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-")
        guard login.count <= 39, !login.hasPrefix("-"), !login.hasSuffix("-"), !login.contains("--"),
              login.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return .invalid }
        return .ok(login)
    }

    /// The stored form of a login: a one-key JSON object, so the guarded item's blob rules apply.
    static func loginBlob(_ login: String) -> String {
        (try? JSONSerialization.data(withJSONObject: ["login": login], options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// The login in a stored blob, or nil when it is empty, not that object, or not a valid login.
    static func parseLogin(_ blob: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(blob.utf8)) as? [String: Any],
              object.count == 1, let raw = object["login"] as? String,
              case .ok(let login) = checkLogin(raw), login == raw else { return nil }
        return login
    }

    /// The commit author name and email for a login: GitHub's noreply address, which attributes a
    /// commit to the account without exposing a real address. The form depends on `accountId`
    /// (#1188): GitHub only recognizes the bare `<login>@...` form for an account that enabled
    /// "Keep my email address private" before July 18, 2017 (docs.github.com/en/account-and-profile
    /// /reference/email-addresses-reference); every account created after that date -- which any
    /// account set up for this feature now is -- gets only the `<id>+<login>@...` form, so a commit
    /// using the bare form is not attributed at all. `accountId` comes from the same `GET /user`
    /// call `verifyIdentity` already makes (`verifyIdentityWithAccountId`); nil whenever there is no
    /// verified match with a readable id, in which case the bare form is used as a value that is at
    /// least well-formed. `GitIdentityEnvironment.shouldApply` gates specifically on `accountId !=
    /// nil` (#1194 review, dev-2's finding), not a separate match flag, so this fallback is never
    /// actually written to a commit: the one caller that writes a commit identity never calls this
    /// with a nil id in the first place.
    static func commitIdentity(login: String, accountId: Int?) -> (name: String, email: String) {
        let email = accountId.map { "\($0)+\(login)@users.noreply.github.com" } ?? "\(login)@users.noreply.github.com"
        return (login, email)
    }

    /// What a typed or piped token is worth saving as. The one definition the headless setter and the
    /// Settings pane share, so they cannot disagree about what a token may hold.
    enum TokenCheck: Equatable {
        case ok(String)
        case empty
        /// Interior whitespace or a control character: two pasted lines would otherwise be stored as
        /// one token with an embedded newline.
        case malformed
    }

    static func checkToken(_ raw: String) -> TokenCheck {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return .empty }
        let bad = token.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        }
        return bad ? .malformed : .ok(token)
    }

    /// The account's PAT, or nil if none is stored.
    static func token(keychain: KeychainManager) -> String? {
        let trimmed = keychain.secrets(service: KeychainManager.githubService)["token"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.flatMap { $0.isEmpty ? nil : $0 }
    }
}

// MARK: - Calls

extension GitHubProxyClient {
    private static let apiBase = "https://api.github.com"
    /// Most of what GitHub says back that the model is shown, after cleaning.
    private static let maxShown = 300

    /// `POST /repos/{repo}/pulls`: opens a PR authored by the token's identity.
    func createPR(repo: String, head: String, base: String, title: String, body: String, draft: Bool) async -> String {
        let payload: [String: Any] = ["title": title, "body": body, "head": head, "base": base, "draft": draft]
        switch await post(repo: repo, path: "pulls", payload: payload) {
        case .refused(let message): return message
        case .done(let json, _):
            let number = json["number"] as? Int
            let url = Self.githubURL(json["html_url"])
            var result = number.map { "Opened pull request #\($0)" } ?? "Opened pull request"
            if draft { result += " (draft)" }
            if let url { result += ": \(url)" }
            return sanitize(result, token: Self.token(keychain: keychain))
        }
    }

    /// `POST /repos/{repo}/issues/{pr}/comments`: a PR conversation comment.
    func comment(repo: String, pr: Int, body: String) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        return await postComment(repo: repo, number: pr, body: body)
    }

    /// #1862: the same endpoint for an issue's comment.
    func commentIssue(repo: String, issue: Int, body: String) async -> String {
        guard issue > 0 else { return "Refused: an issue number must be positive." }
        return await postComment(repo: repo, number: issue, body: body)
    }

    private func postComment(repo: String, number: Int, body: String) async -> String {
        switch await post(repo: repo, path: "issues/\(number)/comments", payload: ["body": body]) {
        case .refused(let message): return message
        case .done(let json, _):
            let url = Self.githubURL(json["html_url"])
            return sanitize(url.map { "Posted comment: \($0)" } ?? "Posted comment.",
                            token: Self.token(keychain: keychain))
        }
    }

    /// #1435: whether `repo` passes the allowlist and the owner/name shape, as every call here checks first. `vcs`'s
    /// fetch and push ask before the mirror's git touches the network.
    func allows(_ repo: String) -> Bool { isRepoAllowed(repo) && Self.isOwnerName(repo) }

    /// #1435: the files `head` changes against `base` (`GET /compare/{base}...{head}`), every rename's source
    /// included, or why they couldn't all be listed. Branch names reach the path only after `VCSTool.isBranchName`.
    func changedFiles(repo: String, base: String, head: String) async -> Result<[String], CompareRefusal> {
        guard VCSTool.isBranchName(base), VCSTool.isBranchName(head) else { return .failure(.init("Refused: not a branch name vcs accepts.")) }
        switch await perform(method: "GET", repo: repo, path: "compare/\(base)...\(head)", query: "per_page=\(Self.filePageSize)") {
        case .refused(let message): return .failure(.init(message))
        case .done(let json, let link):
            guard let files = json["files"] as? [[String: Any]] else {
                return .failure(.init("Refused: GitHub did not list the branch's changed files, so none were checked."))
            }
            guard files.count < Self.filePageSize, !Self.hasNextPage(link) else {
                return .failure(.init("Refused: the branch changes too many files for me to check them all."))
            }
            return .success(files.flatMap { file in [file["filename"], file["previous_filename"]].compactMap { $0 as? String } })
        }
    }

    struct CompareRefusal: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// #1435 F4 (Brian): marks a draft PR ready for review, which arms its auto-merge, so only one `mayReady` accepts:
    /// the head branch decides (every agent's PR is the same account's, so its author can't), and whether it's in this
    /// repository or a fork (#1559). REST has no endpoint for this; it is the GraphQL `markPullRequestReadyForReview` on
    /// the PR's node id from `GET /pulls/{pr}`.
    func ready(repo: String, pr: Int, mayReady: (_ head: String, _ sameRepo: Bool) -> String?) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        let nodeId: String
        switch await perform(method: "GET", repo: repo, path: "pulls/\(pr)") {
        case .refused(let message): return message
        case .done(let json, _):
            guard (json["state"] as? String) == "open" else { return "Refused: pull request #\(pr) is not open." }
            guard json["draft"] as? Bool == true else { return "Pull request #\(pr) is already ready for review." }
            let head = ((json["head"] as? [String: Any])?["ref"] as? String) ?? ""
            if let refusal = mayReady(head, Self.headIsSameRepo(json, repo: repo)) { return refusal }
            guard let id = json["node_id"] as? String, !id.isEmpty, id.utf8.count <= 100,
                  id.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-" }) else {
                return "Refused: GitHub did not report the pull request's id in a form I can use."
            }
            nodeId = id
        }
        let query = "mutation($id: ID!) { markPullRequestReadyForReview(input: {pullRequestId: $id}) { pullRequest { isDraft } } }"
        switch await graphQL(repo: repo, query: query, variables: ["id": nodeId]) {
        case .refused(let message): return message
        case .done(let json, _):
            if let errors = json["errors"] as? [[String: Any]], let first = errors.first?["message"] as? String {
                return sanitize("Refused: GitHub said: \(first)", token: Self.token(keychain: keychain))
            }
            return "Marked pull request #\(pr) ready for review."
        }
    }

    /// `POST /graphql`, behind the same allowlist, shape and token checks as every other call: `repo` is the one the
    /// query acts on, checked first.
    private func graphQL(repo: String, query: String, variables: [String: Any]) async -> Outcome {
        guard isRepoAllowed(repo) else {
            return .refused("Refused: repository \"\(Self.shown(repo))\" is not allowed for the GitHub tools.")
        }
        guard Self.isOwnerName(repo) else { return .refused("Refused: \"\(Self.shown(repo))\" is not an owner/name repository.") }
        guard let token = Self.token(keychain: keychain) else { return .refused("GitHub is not configured: no token is set.") }
        if let refusal = tokenRefusal(token) { return .refused(refusal) }
        guard let url = URL(string: "\(Self.apiBase)/graphql"),
              let data = try? JSONSerialization.data(withJSONObject: ["query": query, "variables": variables], options: [.sortedKeys]) else {
            return .refused("Refused: the request could not be built.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("iris", forHTTPHeaderField: "User-Agent")
        do {
            let (responseData, response) = try await transport.send(request, bearer: token)
            let json = (try? JSONSerialization.jsonObject(with: responseData)) as? [String: Any] ?? [:]
            guard (200..<300).contains(response.statusCode) else {
                return .refused(sanitize("GitHub returned HTTP \(response.statusCode)", token: token))
            }
            return .done(json, link: nil)
        } catch is CancellationError {
            return .refused("The GitHub request was cancelled.")
        } catch {
            return .refused(sanitize("The GitHub request failed: \(error.localizedDescription)", token: token))
        }
    }

    static let maxPRBodyShown = 4_000

    /// #1435: `GET /pulls/{pr}`: number, state, branches, title and the description (others' words: the caller
    /// taints the conversation with it). Only the description keeps its line breaks.
    func viewPR(repo: String, pr: Int) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        switch await perform(method: "GET", repo: repo, path: "pulls/\(pr)") {
        case .refused(let message): return message
        case .done(let json, _):
            let token = Self.token(keychain: keychain)
            let head = ((json["head"] as? [String: Any])?["ref"] as? String) ?? "?"
            let base = ((json["base"] as? [String: Any])?["ref"] as? String) ?? "?"
            let state = (json["draft"] as? Bool == true ? "draft, " : "") + ((json["merged"] as? Bool == true) ? "merged" : (json["state"] as? String ?? "?"))
            var lines = ["#\(pr) \(json["title"] as? String ?? "") [\(state)] \(head) -> \(base)"]
            if let url = Self.githubURL(json["html_url"]) { lines.append(url) }
            let header = sanitize(lines.joined(separator: " "), token: token)
            let body = SecretScrub.scrub(json["body"] as? String ?? "", token.map { [$0] } ?? [])
            let capped = body.count > Self.maxPRBodyShown ? String(body.prefix(Self.maxPRBodyShown)) + "\n[description cut]" : body
            return body.isEmpty ? header : header + "\n\n" + capped
        }
    }

    /// #1435: the check runs on a PR's head commit (`GET /commits/{sha}/check-runs`), one line each.
    func checks(repo: String, pr: Int) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        let head: String
        switch await perform(method: "GET", repo: repo, path: "pulls/\(pr)") {
        case .refused(let message): return message
        case .done(let json, _):
            guard let sha = Self.commitSHA(json, side: "head") else { return "Refused: GitHub did not report the pull request's head commit." }
            head = sha
        }
        switch await perform(method: "GET", repo: repo, path: "commits/\(head)/check-runs", query: "per_page=100") {
        case .refused(let message): return message
        case .done(let json, _):
            let runs = json["check-runs"] as? [[String: Any]] ?? []
            guard !runs.isEmpty else { return "#\(pr) at \(head.prefix(7)): no checks have reported." }
            let token = Self.token(keychain: keychain)
            let lines = runs.prefix(50).map { run in
                sanitize("\(run["name"] as? String ?? "?"): \(run["conclusion"] as? String ?? (run["status"] as? String ?? "?"))", token: token)
            }
            return "#\(pr) at \(head.prefix(7)):\n" + lines.joined(separator: "\n")
        }
    }

    /// Where `perform` keeps a list endpoint's array.
    static let itemsKey = "_items"
    static let maxIssueBodyShown = 4_000
    static let maxCommentShown = 1_500
    static let issueCommentsShown = 10
    static let issuesListed = 50

    /// Every line of someone's text with `> ` in front, so the only unquoted lines are Iris's own: a body can't forge
    /// a `--- author date` line that reads as another person's comment (dev-2's #1463 review).
    /// Split on every newline a reader could see, `\r`, `\r\n` and U+2028 included, so none starts an unquoted line.
    /// Iris's own markers (`[comment cut]`) go after the quoted text, unquoted.
    static func quoted(_ text: String) -> String {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { "> " + $0 }.joined(separator: "\n")
    }

    /// A label `issue_list` filters by: what GitHub's own labels use, sent percent-encoded.
    static func isLabel(_ label: String) -> Bool {
        (1...50).contains(label.count) && label.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || " ._:-".unicodeScalars.contains($0)
        } && label.unicodeScalars.allSatisfy(\.isASCII)
    }

    /// #1420: `GET /issues/{n}` and its latest comments: number, title, state, labels, the description and up to
    /// `issueCommentsShown` comments, each capped. All of it is others' words: the caller taints the conversation.
    func viewIssue(repo: String, issue: Int) async -> String {
        guard issue > 0 else { return "Refused: an issue number must be positive." }
        let token = Self.token(keychain: keychain)
        var text: String
        switch await perform(method: "GET", repo: repo, path: "issues/\(issue)") {
        case .refused(let message): return message
        case .done(let json, _):
            let kind = json["pull_request"] != nil ? "pull request, " : ""
            let labels = (json["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            var lines = ["#\(issue) \(json["title"] as? String ?? "") [\(kind)\(json["state"] as? String ?? "?")]"]
            if !labels.isEmpty { lines.append("labels: " + labels.joined(separator: ", ")) }
            if let url = Self.githubURL(json["html_url"]) { lines.append(url) }
            text = sanitize(lines.joined(separator: " "), token: token)
            let body = SecretScrub.scrub(json["body"] as? String ?? "", token.map { [$0] } ?? [])
            if !body.isEmpty {
                let cut = body.count > Self.maxIssueBodyShown
                text += "\n\n" + Self.quoted(cut ? String(body.prefix(Self.maxIssueBodyShown)) : body) + (cut ? "\n[description cut]" : "")
            }
            guard (json["comments"] as? Int ?? 0) > 0 else { return text }
        }
        // The latest comments, newest last: REST lists them oldest first, so GraphQL's `last:` instead.
        let parts = repo.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return text }
        let query = "query($owner: String!, $name: String!, $n: Int!) { repository(owner: $owner, name: $name) { issueOrPullRequest(number: $n) { ... on Issue { comments(last: \(Self.issueCommentsShown)) { totalCount nodes { author { login } createdAt body } } } ... on PullRequest { comments(last: \(Self.issueCommentsShown)) { totalCount nodes { author { login } createdAt body } } } } } }"
        switch await graphQL(repo: repo, query: query, variables: ["owner": parts[0], "name": parts[1], "n": issue]) {
        case .refused(let message): return text + "\n\n[comments not read: \(message)]"
        case .done(let json, _):
            let item = ((json["data"] as? [String: Any])?["repository"] as? [String: Any])?["issueOrPullRequest"] as? [String: Any]
            guard let comments = item?["comments"] as? [String: Any], let nodes = comments["nodes"] as? [[String: Any]] else {
                return text + "\n\n[comments not read: GitHub did not list them]"
            }
            let total = comments["totalCount"] as? Int ?? nodes.count
            if total > nodes.count { text += "\n\n[\(total - nodes.count) earlier comments not shown]" }
            for comment in nodes {
                let author = ((comment["author"] as? [String: Any])?["login"] as? String) ?? "?"
                let date = (comment["createdAt"] as? String).map { String($0.prefix(10)) } ?? ""
                let body = SecretScrub.scrub(comment["body"] as? String ?? "", token.map { [$0] } ?? [])
                let cut = body.count > Self.maxCommentShown
                text += "\n\n--- " + sanitize("\(author) \(date)", token: token) + "\n"
                    + Self.quoted(cut ? String(body.prefix(Self.maxCommentShown)) : body) + (cut ? "\n[comment cut]" : "")
            }
            return text
        }
    }

    /// #1862: `POST /issues`: a new issue, as Iris's account.
    func createIssue(repo: String, title: String, body: String) async -> String {
        switch await post(repo: repo, path: "issues", payload: ["title": title, "body": body]) {
        case .refused(let message): return message
        case .done(let json, _):
            let number = (json["number"] as? Int).map { " #\($0)" } ?? ""
            let url = Self.githubURL(json["html_url"])
            return sanitize("Opened issue\(number)" + (url.map { ": \($0)" } ?? "."), token: Self.token(keychain: keychain))
        }
    }

    static let prsListed = 50
    static let maxDiffShown = 30_000
    static let diffFilesRead = 100

    /// #1862: `GET /pulls`, one line each: number, title, draft, head and base. At most `limit`, newest first.
    func listPRs(repo: String, state: String, limit: Int) async -> String {
        guard ["open", "closed", "all"].contains(state), (1...Self.prsListed).contains(limit) else {
            return "Refused: not a state and limit pr_list accepts."
        }
        switch await perform(method: "GET", repo: repo, path: "pulls", query: "state=\(state)&per_page=\(limit)") {
        case .refused(let message): return message
        case .done(let json, let link):
            let token = Self.token(keychain: keychain)
            let prs = json[Self.itemsKey] as? [[String: Any]] ?? []
            guard !prs.isEmpty else { return "No \(state == "all" ? "" : state + " ")pull requests." }
            let lines = prs.map { pr -> String in
                let head = ((pr["head"] as? [String: Any])?["ref"] as? String) ?? "?"
                let base = ((pr["base"] as? [String: Any])?["ref"] as? String) ?? "?"
                let draft = pr["draft"] as? Bool == true ? " [draft]" : ""
                return sanitize("#\(pr["number"] as? Int ?? 0) \(pr["title"] as? String ?? "")\(draft) \(head) -> \(base)", token: token)
            }
            return lines.joined(separator: "\n") + (Self.hasNextPage(link) ? "\n[more pull requests: this lists the newest \(limit)]" : "")
        }
    }

    /// #1862: `GET /pulls/{pr}/files`: each changed file's name, status and counts, then its patch, every patch line
    /// quoted (`quoted`) so a line in it can't read as another file's header. Others' words: the caller taints. Patches
    /// stop at `maxDiffShown` characters: the one that crosses it is cut to the room left, and every file after it is
    /// still named, header only (the minder's review). GitHub lists at most `diffFilesRead` here, so a longer PR says so.
    /// (`changedFiles` compares two branches of this repository, which a fork's PR head isn't, so it doesn't fit.)
    func diffPR(repo: String, pr: Int) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        switch await perform(method: "GET", repo: repo, path: "pulls/\(pr)/files", query: "per_page=\(Self.diffFilesRead)") {
        case .refused(let message): return message
        case .done(let json, let link):
            let token = Self.token(keychain: keychain)
            let files = json[Self.itemsKey] as? [[String: Any]] ?? []
            guard !files.isEmpty else { return "#\(pr) changes no files." }
            let more = files.count >= Self.diffFilesRead || Self.hasNextPage(link)
            var text = "#\(pr): \(files.count)\(more ? "+" : "") files changed"
            var cut = false
            for file in files {
                let name = file["filename"] as? String ?? "?"
                let renamed = (file["previous_filename"] as? String).map { " (from \($0))" } ?? ""
                let header = sanitize("--- \(name)\(renamed) [\(file["status"] as? String ?? "?"), +\(file["additions"] as? Int ?? 0) -\(file["deletions"] as? Int ?? 0)]", token: token)
                if cut { text += "\n" + header; continue }
                let patch = (file["patch"] as? String).map { Self.quoted(SecretScrub.scrub($0, token.map { [$0] } ?? [])) }
                    ?? "[no patch: GitHub shows none for a binary or very large file]"
                let next = "\n\n" + header + "\n" + patch
                guard text.count + next.count > Self.maxDiffShown else { text += next; continue }
                // The patch that crosses the bound is cut at a line, and the files after it are named without theirs.
                let room = Self.maxDiffShown - text.count - header.count - 2
                let kept = patch.prefix(max(0, room)).split(separator: "\n", omittingEmptySubsequences: false).dropLast().joined(separator: "\n")
                text += "\n\n" + header + (kept.isEmpty ? "" : "\n" + kept) + "\n[patch cut: the diff stops at \(Self.maxDiffShown) characters; the files after this show their names only]\n"
                cut = true
            }
            return text + (more ? "\n\n[more files: GitHub lists the first \(Self.diffFilesRead) here]" : "")
        }
    }

    static let reviewItemsRead = 100

    /// #1908: a PR's reviews (`GET /pulls/{pr}/reviews`), its inline review comments (`/pulls/{pr}/comments`) and its
    /// conversation comments (`/issues/{pr}/comments`), each oldest first, so a review loop needn't fall back to
    /// `gh api`. Each item's header is Iris's own line (author, state or path and line, its commit's first 8
    /// characters, a timestamp); its body is quoted (`quoted`), each capped at `maxCommentShown`. The whole stops at
    /// `maxDiffShown` characters, and says what it left out. Others' words: the caller taints.
    func reviewsPR(repo: String, pr: Int) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        let token = Self.token(keychain: keychain)
        let query = "per_page=\(Self.reviewItemsRead)"
        func list(_ path: String) async -> Result<(items: [[String: Any]], more: Bool), ToolMessage> {
            switch await perform(method: "GET", repo: repo, path: path, query: query) {
            case .refused(let message): return .failure(ToolMessage(message))
            case .done(let json, let link):
                let items = json[Self.itemsKey] as? [[String: Any]] ?? []
                return .success((items, items.count >= Self.reviewItemsRead || Self.hasNextPage(link)))
            }
        }
        func login(_ item: [String: Any]) -> String { ((item["user"] as? [String: Any])?["login"] as? String) ?? "?" }
        func commit(_ item: [String: Any]) -> String { (item["commit_id"] as? String).map { " at " + String($0.prefix(8)) } ?? "" }
        func body(_ item: [String: Any]) -> String {
            let text = SecretScrub.scrub(item["body"] as? String ?? "", token.map { [$0] } ?? [])
            guard !text.isEmpty else { return "(no text)" }
            let cut = text.count > Self.maxCommentShown
            return Self.quoted(cut ? String(text.prefix(Self.maxCommentShown)) : text) + (cut ? "\n[comment cut]" : "")
        }
        var sections: [(title: String, items: [[String: Any]], more: Bool, header: ([String: Any]) -> String)] = []
        for (title, path, header) in [
            ("reviews", "pulls/\(pr)/reviews", { (r: [String: Any]) in
                "\(login(r)) \(r["state"] as? String ?? "?")\(commit(r)) \(r["submitted_at"] as? String ?? "")" }),
            ("inline review comments", "pulls/\(pr)/comments", { (c: [String: Any]) in
                let line = (c["line"] as? Int ?? c["original_line"] as? Int).map { ":\($0)" } ?? ""
                let reply = c["in_reply_to_id"] != nil ? " (reply)" : ""
                return "\(c["path"] as? String ?? "?")\(line) \(login(c))\(reply)\(commit(c)) \(c["created_at"] as? String ?? "")" }),
            ("conversation comments", "issues/\(pr)/comments", { (c: [String: Any]) in
                "\(login(c)) \(c["created_at"] as? String ?? "")" }),
        ] as [(String, String, ([String: Any]) -> String)] {
            switch await list(path) {
            case .failure(let message): return message.text
            case .success(let read): sections.append((title, read.items, read.more, header))
            }
        }
        var text = "#\(pr): " + sections.map { "\($0.items.count)\($0.more ? "+" : "") \($0.title)" }.joined(separator: ", ")
        var left = 0, length = text.count
        for section in sections {
            let title = "\n\n== \(section.title)" + (section.items.isEmpty ? ": none" : "")
            text += title
            length += title.count
            for item in section.items {
                guard left == 0 else { left += 1; continue }
                let next = "\n--- " + sanitize(section.header(item), token: token) + "\n" + body(item)
                let nextLength = next.count
                guard length + nextLength <= Self.maxDiffShown else { left += 1; continue }
                text += next
                length += nextLength
            }
            if section.more { text += "\n[more \(section.title): GitHub lists the first \(Self.reviewItemsRead) here]" }
        }
        return text + (left > 0 ? "\n\n[cut: this stops at \(Self.maxDiffShown) characters; \(left) later item\(left == 1 ? "" : "s") not shown]" : "")
    }

    /// #1908: a line of a file with every other line break in it (`\r`, U+2028, U+0085, VT, FF) shown as an escape, so it
    /// can't start a line that isn't numbered and pose as Iris's header, while the numbers stay `nl -ba`'s (dev-3's review).
    static func lineBreaksShown<S: StringProtocol>(_ line: S) -> String {
        var shown = ""
        for scalar in line.unicodeScalars {
            switch scalar.value {
            case 0x0D: shown += "\\r"
            case 0x0A, 0x0B, 0x0C, 0x85, 0x2028, 0x2029: shown += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            default: shown.unicodeScalars.append(scalar)
            }
        }
        return shown
    }

    /// #1908: why `path` isn't a file path in a repository `pr_file` reads, or nil. A segment that is exactly `.` or `..`
    /// is refused; a name that starts with a dot (`.github/workflows/test.yml`) is not (planner).
    static func filePathRefusal(_ path: String) -> String? {
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        let bad = path.isEmpty || path.utf8.count > 1_024 || path.contains("\\")
            || path.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f || $0.properties.generalCategory == .format
                || $0.properties.generalCategory == .lineSeparator || $0.properties.generalCategory == .paragraphSeparator }
            || segments.contains { $0.isEmpty || $0 == "." || $0 == ".." }
        return bad ? "Refused: \"\(shown(path))\" is not a path inside the repository (no leading or doubled /, no . or .. "
            + "segment, no backslash or control character)." : nil
    }

    /// #1908: one file at a PR's head commit, through the API (`GET /contents/{path}?ref={sha}` on the PR's own repository,
    /// a fork's head included), so an unbound session with no fetch reads it. Each line is numbered as `nl -ba` numbers it,
    /// so a review can cite one and no line of the file can pose as Iris's header. The first line names the repository,
    /// PR, the full 40-character sha, the path and the range, so what was read can be cited after the head moves. Refused,
    /// each saying which: a path outside the repository, a directory, a binary file, one GitHub won't inline, a missing one.
    func fileAtHead(repo: String, pr: Int, path: String, range: LineRange?) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        if let refusal = Self.filePathRefusal(path) { return refusal }
        let sha: String
        switch await perform(method: "GET", repo: repo, path: "pulls/\(pr)") {
        case .refused(let message): return message
        case .done(let json, _):
            guard let head = Self.commitSHA(json, side: "head") else { return "Refused: GitHub did not report the pull request's head commit." }
            sha = head
        }
        return await file(repo: repo, sha: sha, at: "#\(pr)'s head", heading: "\(repo) #\(pr) at \(sha)", action: "pr_file",
                          tooLarge: "in a bound workspace, vcs fetch the PR and read it with git show origin/pr/\(pr):<path>; a session with no workspace can't read it", path: path, range: range)
    }

    /// #1908: one file at `ref`, a branch, tag or commit, or the repository's default branch (GitHub's `default_branch`,
    /// never a spelled "main") when there is none, read as `fileAtHead` reads a PR's (`file`), so a review can read the
    /// base of a file a PR deleted or code no PR touches. The ref is resolved to its full sha first, and the first line
    /// names both.
    func fileAtRef(repo: String, ref: String?, path: String, range: LineRange?) async -> String {
        if let refusal = Self.filePathRefusal(path) { return refusal }
        let name: String
        if let ref {
            name = ref
        } else {
            switch await perform(method: "GET", repo: repo, path: "") {
            case .refused(let message): return message
            case .done(let json, _):
                guard let branch = json["default_branch"] as? String else { return "Refused: GitHub did not report the repository's default branch." }
                name = branch
            }
        }
        if let refusal = Self.refRefusal(name) { return refusal }
        let shownRef = Self.shown(name)
        let sha: String
        // One segment, `/` as %2F: unencoded, `main/status` is `commits/main` + its `/status` sub-route, which answers with
        // main's sha (Iris's dogfood review, checked on the API); a commit's answer always carries a `commit` object.
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        guard let segment = name.addingPercentEncoding(withAllowedCharacters: unreserved) else { return "Refused: the request could not be built." }
        switch await perform(method: "GET", repo: repo, path: "commits/" + segment) {
        case .refused(let message):
            return message.hasPrefix("GitHub returned HTTP 404") || message.hasPrefix("GitHub returned HTTP 422")
                ? "Refused: \(shownRef) isn't a branch, tag or commit in \(Self.shown(repo))." : message
        case .done(let json, _):
            guard let resolved = json["sha"] as? String, Self.isFullSHA(resolved), json["commit"] is [String: Any] else {
                return "Refused: GitHub did not report the commit \(shownRef) names."
            }
            sha = resolved
        }
        return await file(repo: repo, sha: sha, at: shownRef, heading: "\(repo) \(name) at \(sha)", action: "repo_file",
                          tooLarge: "in a bound workspace, vcs fetch its branch and read it with git show origin/<branch>:<path>; a session with no workspace can't read it", path: path, range: range)
    }

    /// #1908: why `ref` isn't a branch, tag or commit name `repo_file` reads at, or nil: git's own name rules, narrowed.
    static func refRefusal(_ ref: String) -> String? {
        let segments = ref.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = ref.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-/".unicodeScalars.contains($0)) }
        let bad = ref.isEmpty || ref.utf8.count > 255 || !allowed || ref.hasPrefix("-") || ref.contains("..")
            || segments.contains { $0.isEmpty || $0.hasPrefix(".") || $0.hasSuffix(".lock") } || ref.hasSuffix(".")
        return bad ? "Refused: \"\(shown(ref))\" is not a branch, tag or commit name (letters, digits, . _ - and /, no .. or leading -)." : nil
    }

    private static func isFullSHA(_ sha: String) -> Bool {
        sha.utf8.count == 40 && sha.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    /// Each `/`-separated part percent-encoded, the slashes kept.
    private static func pathEncoded(_ path: String) -> String {
        let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return path.split(separator: "/").compactMap { String($0).addingPercentEncoding(withAllowedCharacters: unreserved) }.joined(separator: "/")
    }

    /// `pr_file`'s and `repo_file`'s one reader: `path` at the full `sha`, numbered, capped and refused alike. `at` says
    /// where in a refusal ("#9's head", "main"); `heading` starts the first line.
    private func file(repo: String, sha: String, at: String, heading: String, action: String, tooLarge: String,
                      path: String, range: LineRange?) async -> String {
        let shownPath = Self.shown(path)
        switch await perform(method: "GET", repo: repo, path: "contents/" + Self.pathEncoded(path), query: "ref=\(sha)") {
        case .refused(let message):
            return message.hasPrefix("GitHub returned HTTP 404")
                ? "Refused: \(shownPath) doesn't exist at \(at) \(sha)." : message
        case .done(let json, _):
            if json[Self.itemsKey] != nil { return "Refused: \(shownPath) is a directory at \(at); \(action) reads one file." }
            guard json["type"] as? String == "file" else {
                return "Refused: \(shownPath) is a \(Self.shown(json["type"] as? String ?? "?")) at \(at), not a file."
            }
            guard json["encoding"] as? String == "base64", let content = json["content"] as? String,
                  let data = Data(base64Encoded: content, options: .ignoreUnknownCharacters),
                  data.count == (json["size"] as? Int ?? data.count) else {
                return "Refused: \(shownPath) is too large for GitHub to send through this read (over 1 MB); \(tooLarge)."
            }
            guard !data.contains(0), let whole = String(data: data, encoding: .utf8) else {
                return "Refused: \(shownPath) is a binary file; \(action) reads text."
            }
            let token = Self.token(keychain: keychain)
            let file = SecretScrub.scrub(whole, token.map { [$0] } ?? [])
            // "\r\n" is one Character, so a CRLF file splits on it too (dev-2's review); a file ending in a break has no line after it.
            var lines = file.isEmpty ? [] : file.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
            if lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
            let total = lines.count
            let first = range?.start ?? 1
            guard total > 0 else { return "\(heading): \(shownPath) (empty file)" }
            guard first <= total else {
                return "Error: start_line \(first) is past the end of the file, which has \(total) line\(total == 1 ? "" : "s")."
            }
            let last = range?.count.map { min(total, first - 1 + $0) } ?? total
            let width = String(last).count
            var body = "", length = 0
            var shownLast = first - 1
            for n in first...last {
                let number = String(n)
                let prefix = String(repeating: " ", count: width - number.count) + number + "\t"
                let line = Self.lineBreaksShown(lines[n - 1])
                let rowLength = prefix.count + line.count + 1
                guard length + rowLength <= Self.maxDiffShown else {
                    // A line longer than the bound by itself is shown cut, so every call moves on (dev-3's review).
                    if shownLast < first {
                        let kept = Self.maxDiffShown - prefix.count - 80
                        body += prefix + String(line.prefix(kept)) + "\n[line \(n) cut at \(kept) of its \(line.count) characters]\n"
                        shownLast = n
                    }
                    break
                }
                body += prefix + line + "\n"
                length += rowLength
                shownLast = n
            }
            let header = sanitize("\(heading): \(path) (lines \(first)-\(shownLast) of \(total))", token: token)
            let cut = shownLast < last
                ? "[cut at line \(shownLast) of \(total): this stops at \(Self.maxDiffShown) characters; read on with start_line \(shownLast + 1)]\n" : ""
            return header + "\n" + body + cut
        }
    }

    /// #1420: `GET /issues`, one line each: number, title and labels, pull requests left out. At most `issuesListed`.
    func listIssues(repo: String, state: String, label: String?) async -> String {
        var query = "state=\(state)&per_page=\(Self.issuesListed)"
        if let label {
            guard Self.isLabel(label), let encoded = label.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
                return "Refused: not a label issue_list accepts."
            }
            query += "&labels=\(encoded)"
        }
        switch await perform(method: "GET", repo: repo, path: "issues", query: query) {
        case .refused(let message): return message
        case .done(let json, let link):
            let token = Self.token(keychain: keychain)
            let issues = (json[Self.itemsKey] as? [[String: Any]] ?? []).filter { $0["pull_request"] == nil }
            // GitHub lists pull requests here too, so a page of only them leaves nothing, though issues may follow
            // (dev-3's #1463 review): say so rather than "none".
            guard !issues.isEmpty else {
                let what = "\(state == "all" ? "" : state + " ")issues\(label.map { " labelled \($0)" } ?? "")"
                return Self.hasNextPage(link)
                    ? "No \(what) among the newest \(Self.issuesListed) items, which were all pull requests; older issues may exist (narrow it with a label)."
                    : "No \(what)."
            }
            let lines = issues.map { issue -> String in
                let labels = (issue["labels"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                let suffix = labels.isEmpty ? "" : " [" + labels.joined(separator: ", ") + "]"
                return sanitize("#\(issue["number"] as? Int ?? 0) \(issue["title"] as? String ?? "")\(suffix)", token: token)
            }
            return lines.joined(separator: "\n") + (Self.hasNextPage(link) ? "\n[more issues: this lists the newest \(Self.issuesListed)]" : "")
        }
    }

    /// #1420: a PR's head branch and whether it lives in the base repository itself (not a fork), from
    /// `GET /pulls/{pr}`. Nil when GitHub doesn't say, which the caller treats as not a fleet PR.
    func prHead(repo: String, pr: Int) async -> (ref: String, sameRepo: Bool)? {
        guard pr > 0, case .done(let json, _) = await perform(method: "GET", repo: repo, path: "pulls/\(pr)") else { return nil }
        let head = json["head"] as? [String: Any], base = json["base"] as? [String: Any]
        guard let ref = head?["ref"] as? String, (head?["repo"] as? [String: Any])?["full_name"] is String,
              (base?["repo"] as? [String: Any])?["full_name"] is String else { return nil }
        return (ref, Self.headIsSameRepo(json, repo: repo))
    }

    /// Whether a pull request's head branch lives in `repo` itself, not a fork: GitHub's `head.repo` and `base.repo`
    /// both name it. A fork may call its branch anything, `agent/<role>/…` included, so a branch name alone says nothing
    /// about whose it is. A head repository GitHub doesn't name (a deleted fork) counts as a fork.
    static func headIsSameRepo(_ json: [String: Any], repo: String) -> Bool {
        guard let headRepo = ((json["head"] as? [String: Any])?["repo"] as? [String: Any])?["full_name"] as? String,
              let baseRepo = ((json["base"] as? [String: Any])?["repo"] as? [String: Any])?["full_name"] as? String else { return false }
        return headRepo.lowercased() == baseRepo.lowercased() && baseRepo.lowercased() == repo.lowercased()
    }

    enum IdentityCheck: Equatable, Sendable {
        /// The token belongs to the configured login.
        case match
        /// The token belongs to another account, named here (a login is public, not a secret).
        case mismatch(actual: String)
        /// GitHub could not say: no token, a refusal, or the network. Not a match, not a mismatch.
        case unverified(String)
    }

    /// `GET /user`: whose token this is, compared with the login the user configured (case-blind, as
    /// GitHub is). A mismatch keeps the tools off (`GitHubIdentityMonitor`): commits would be signed as one
    /// account while the token acts as another. A failure to ask is `.unverified`, never a mismatch. Sends nothing without a token and reads nothing else.
    ///
    /// Thin wrapper over `verifyIdentityWithAccountId`, dropping the id, for every caller that only
    /// needs the check itself.
    func verifyIdentity(expectedLogin: String) async -> IdentityCheck {
        await verifyIdentityWithAccountId(expectedLogin: expectedLogin).check
    }

    /// `verifyIdentity`, plus the account's numeric id on a match (#1188): `commitIdentity` needs it
    /// for the noreply address GitHub actually attributes to an account created after July 18, 2017.
    /// The id comes from the same `GET /user` response already fetched for the login comparison --
    /// no second request.
    func verifyIdentityWithAccountId(expectedLogin: String) async -> (check: IdentityCheck, accountId: Int?) {
        let checked = await verifyIdentityForCheck(expectedLogin: expectedLogin)
        return (checked.check, checked.accountId)
    }

    /// `verifyIdentityWithAccountId`, plus the SHA-256 of the token it sent (#1914), so the check's answer is recorded
    /// as being about that token and no other (`ConfigManager.finishGitHubIdentityCheck`). nil with no token.
    func verifyIdentityForCheck(expectedLogin: String) async -> (check: IdentityCheck, accountId: Int?, tokenFingerprint: Data?) {
        guard let token = Self.token(keychain: keychain) else { return (.unverified("no token is set"), nil, nil) }
        let (check, accountId) = await verifyIdentity(token: token, expectedLogin: expectedLogin)
        return (check, accountId, ConfigManager.gitHubTokenFingerprint(token))
    }

    private func verifyIdentity(token: String, expectedLogin: String) async -> (check: IdentityCheck, accountId: Int?) {
        guard let url = URL(string: "\(Self.apiBase)/user") else { return (.unverified("the request could not be built"), nil) }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("iris", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await transport.send(request, bearer: token)
            guard (200..<300).contains(response.statusCode) else {
                return (.unverified("GitHub returned HTTP \(response.statusCode)"), nil)
            }
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            guard let actual = json?["login"] as? String, case .ok = Self.checkLogin(actual) else {
                return (.unverified("GitHub did not name the account"), nil)
            }
            guard actual.lowercased() == expectedLogin.lowercased() else { return (.mismatch(actual: actual), nil) }
            // A match with no readable id is a GitHub response shape surprise, not a reason to call
            // it unverified or a mismatch: the login matched, so the check itself stands; git
            // identity is simply left off until a real id is seen (`shouldApply`'s own gate on
            // `accountId != nil`, #1194 review). The `!(idValue is Bool)` check comes first because
            // `as? Int` on a JSON boolean bridges it through `NSNumber` to `1`/`0` (dev-2's finding)
            // -- checked before the cast, not after, since a bridged `true` is already `1` and
            // would pass a bare `> 0` check. `id > 0` on top of that is cheap insurance against a
            // zero or negative value being mistaken for a real GitHub user id.
            let idValue = json?["id"]
            let rawId = (idValue is Bool) ? nil : idValue as? Int
            return (.match, (rawId.map { $0 > 0 } ?? false) ? rawId : nil)
        } catch is CancellationError {
            return (.unverified("the check was cancelled"), nil)
        } catch {
            return (.unverified(sanitize("the request failed: \(error.localizedDescription)", token: token)), nil)
        }
    }

    private enum Outcome {
        case refused(String)
        /// The decoded JSON object, and the response's `Link` header (pagination).
        case done([String: Any], link: String?)
    }

    /// The one request path. Order matters: allowlist, repo shape, then the token, and only then a
    /// request, so a refused call has read nothing and sent nothing.
    private func post(repo: String, path: String, payload: [String: Any]) async -> Outcome {
        await perform(method: "POST", repo: repo, path: path, payload: payload)
    }

    private func perform(method: String, repo: String, path: String, query: String? = nil,
                         payload: [String: Any]? = nil) async -> Outcome {
        guard isRepoAllowed(repo) else {
            return .refused("Refused: repository \"\(Self.shown(repo))\" is not allowed for the GitHub tools. "
                            + "The user adds repositories to the allowed list; it is empty until they do.")
        }
        guard Self.isOwnerName(repo) else {
            return .refused("Refused: \"\(Self.shown(repo))\" is not an owner/name repository.")
        }
        guard let token = Self.token(keychain: keychain) else {
            return .refused("GitHub is not configured: no token is set.")
        }
        if let refusal = tokenRefusal(token) { return .refused(refusal) }
        let suffix = query.map { "?\($0)" } ?? ""
        let data = payload.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        // An empty path is the repository itself (`repo_file`'s default branch).
        guard let url = URL(string: "\(Self.apiBase)/repos/\(repo)\(path.isEmpty ? "" : "/" + path)\(suffix)"),
              payload == nil || data != nil else {
            return .refused("Refused: the request could not be built.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = data
        request.timeoutInterval = 30
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if data != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue("iris", forHTTPHeaderField: "User-Agent")

        do {
            let (responseData, response) = try await transport.send(request, bearer: token)
            let decoded = try? JSONSerialization.jsonObject(with: responseData)
            // A list endpoint answers with an array (#1420's issue_list); it is kept under `Self.itemsKey`.
            let json = decoded as? [String: Any] ?? (decoded as? [Any]).map { [Self.itemsKey: $0] } ?? [:]
            guard (200..<300).contains(response.statusCode) else {
                let message = (json["message"] as? String).map { ": \($0)" } ?? ""
                return .refused(sanitize("GitHub returned HTTP \(response.statusCode)\(message)", token: token))
            }
            return .done(json, link: response.value(forHTTPHeaderField: "Link"))
        } catch is CancellationError {
            return .refused("The GitHub request was cancelled.")
        } catch {
            return .refused(sanitize("The GitHub request failed: \(error.localizedDescription)", token: token))
        }
    }

    /// Text for the model: the token and any bearer value removed, control characters and line
    /// breaks flattened, and the length bounded. GitHub's own words are untrusted text, so only a
    /// short, plain line of them is ever shown.
    /// What a one-line field can't keep: control characters, and every line break, U+2028 and U+2029 included, which
    /// `controlCharacters` lacks, so a title can't start a line that reads as another author's (dev-2's #1463 review).
    static let flattened = CharacterSet.controlCharacters.union(.newlines)

    func sanitize(_ text: String, token: String?) -> String {
        var cleaned = SecretScrub.scrub(text, token.map { [$0] } ?? [])
        cleaned = cleaned.replacingOccurrences(of: #"(?i)\bbearer\s+\S+"#, with: "Bearer [redacted]",
                                               options: .regularExpression)
        let flat = String(String.UnicodeScalarView(cleaned.unicodeScalars.map {
            Self.flattened.contains($0) ? " " : $0
        }))
        return flat.count > Self.maxShown ? String(flat.prefix(Self.maxShown)) + "..." : flat
    }

    /// A model-supplied repo string as shown back in a refusal: short and on one line.
    private static func shown(_ repo: String) -> String {
        String(String.UnicodeScalarView(repo.unicodeScalars.prefix(100).map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        }))
    }

    /// Exactly `owner/name`, each part letters, digits, `.`, `_` or `-`, never `.`/`..`: nothing
    /// that could change the path or add a query when spliced into the API URL.
    static func isOwnerName(_ repo: String) -> Bool {
        let parts = repo.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        return parts.allSatisfy { part in
            !part.isEmpty && part.count <= 100 && part != "." && part != ".."
                && part.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }

    /// A GitHub-hosted url from a response, or nil: the model is not handed an arbitrary link.
    private static func githubURL(_ value: Any?) -> String? {
        guard let text = value as? String, text.hasPrefix("https://github.com/") else { return nil }
        return text
    }
}

// MARK: - Approve (the routine-file gate, spec section 3.3)

extension GitHubProxyClient {
    /// The most changed files one approval will look at. GitHub pages a file list at this size;
    /// a PR that fills a page may have more on the next, so it is refused rather than guessed at.
    static let filePageSize = 100
    /// The only top-level folders whose changes `github_approve` will approve.
    static let routineRoots: Set<String> = ["docs", "assets"]
    /// Folders under `docs/`, at any depth, that agents read as instructions and execute (plans and
    /// specs: `docs/plans`, `docs/specs`, `docs/superpowers/plans`). A change there is not routine:
    /// a poisoned one would merge with no human and no CI run (a docs-only PR skips the build), then
    /// steer the next session that reads it. They stay `@bnaylor`'s to approve (the `/docs/**/plans/` and
    /// `/docs/**/specs/` CODEOWNERS lines, spec section 2), and this refuses them too.
    static let agentInstructionFolders: Set<String> = ["plans", "specs"]

    /// `POST /repos/{repo}/pulls/{pr}/reviews` with `APPROVE`, only for an open PR whose every
    /// changed file is routine, and bound to the exact commit that was checked.
    ///
    /// 1. Resolve `head.sha` and `base.sha` from `GET /pulls/{pr}`.
    /// 2. Fetch the changed files keyed to those two SHAs (`GET /compare/{base}...{head}`), not
    ///    `GET /pulls/{pr}/files`, which follows whatever the head is when it is asked.
    /// 3. Refuse unless every file, and every rename source, is routine; refuse a full page or a
    ///    `rel="next"` link; refuse an empty list (nothing was verified).
    /// 4. Re-read the head: refuse if it moved during the check.
    /// 5. Submit the review with `commit_id = head`, so a push after step 4 cannot ride it.
    /// 6. Read the head once more: a push that landed before the review existed is reported, not
    ///    called an approval.
    ///
    /// `base.sha` can lag the base branch. The three-dot compare starts at the merge base of that
    /// SHA and the head, which can only add files to the list (never hide one), so a stale base
    /// refuses more, not less.
    func approve(repo: String, pr: Int) async -> String {
        guard pr > 0 else { return "Refused: a pull request number must be positive." }
        let first = await perform(method: "GET", repo: repo, path: "pulls/\(pr)")
        let head: String, base: String
        switch first {
        case .refused(let message): return message
        case .done(let json, _):
            guard (json["state"] as? String) == "open" else {
                return "Refused: pull request #\(pr) is not open."
            }
            guard let headSHA = Self.commitSHA(json, side: "head"), let baseSHA = Self.commitSHA(json, side: "base") else {
                return "Refused: GitHub did not report the pull request's commits in a form I can check."
            }
            head = headSHA
            base = baseSHA
        }

        switch await perform(method: "GET", repo: repo, path: "compare/\(base)...\(head)",
                             query: "per_page=\(Self.filePageSize)") {
        case .refused(let message): return message
        case .done(let json, let link):
            guard let files = json["files"] as? [[String: Any]] else {
                return "Refused: GitHub did not list the changed files, so none were checked."
            }
            guard !files.isEmpty else { return "Refused: the pull request lists no changed files, so there is nothing to check." }
            guard files.count < Self.filePageSize, !Self.hasNextPage(link) else {
                return "Refused: the pull request changes too many files for me to check them all."
            }
            if let offending = files.first(where: { !Self.isRoutineChange($0) }) {
                let name = (offending["filename"] as? String).map(Self.shown) ?? "(unnamed)"
                return "Refused: \(name) is not a routine docs/assets change, so I will not approve this pull request."
            }
        }

        switch await perform(method: "GET", repo: repo, path: "pulls/\(pr)") {
        case .refused(let message): return message
        case .done(let json, _):
            guard Self.commitSHA(json, side: "head") == head else {
                return "Refused: the pull request was updated while I checked it. Ask me to look again."
            }
        }

        switch await post(repo: repo, path: "pulls/\(pr)/reviews", payload: ["event": "APPROVE", "commit_id": head]) {
        case .refused(let message): return message
        case .done: break
        }

        // A push can land between the head re-read above and this review. `commit_id` keeps the
        // review on the checked commit, but a stale-approval rule fires at push time, before the
        // review exists, so that approval can still count. Read the head once more and say so.
        let short = head.prefix(7)
        switch await perform(method: "GET", repo: repo, path: "pulls/\(pr)") {
        case .refused:
            return sanitize("Submitted an approval of pull request #\(pr) at \(short), but could not confirm the head did not move afterwards. Treat it as unconfirmed and check the pull request.",
                            token: Self.token(keychain: keychain))
        case .done(let json, _):
            guard Self.commitSHA(json, side: "head") == head else {
                return sanitize("Submitted an approval of pull request #\(pr) at \(short), but the pull request moved while I did it. Treat it as NOT approved: the new commits were not checked, and the approval may need dismissing.",
                                token: Self.token(keychain: keychain))
            }
        }
        return sanitize("Approved pull request #\(pr) at \(short).", token: Self.token(keychain: keychain))
    }

    /// `side`'s commit SHA from a pull request object, only if it is 40 lowercase hex digits: it is
    /// spliced into a URL path, and nothing else may go there.
    private static func commitSHA(_ pull: [String: Any], side: String) -> String? {
        guard let sha = (pull[side] as? [String: Any])?["sha"] as? String, isFullSHA(sha) else { return nil }
        return sha
    }

    /// Whether a `Link` header advertises a further page.
    private static func hasNextPage(_ link: String?) -> Bool {
        link?.range(of: #"rel\s*=\s*"?next"?"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// A changed file is routine only if its path, and its previous path when it was renamed or
    /// copied, are both routine. A `previous_filename` that is present but not a string fails.
    static func isRoutineChange(_ file: [String: Any]) -> Bool {
        guard let name = file["filename"] as? String, isRoutinePath(name) else { return false }
        guard let previous = file["previous_filename"], !(previous is NSNull) else { return true }
        guard let previousName = previous as? String else { return false }
        return isRoutinePath(previousName)
    }

    /// A repo-relative path inside `docs/` or `assets/`: at least one segment below the folder, no
    /// empty, `.` or `..` segment, no backslash or control character. A leading slash is refused
    /// by the same rules: it makes the first segment empty, which is neither root. Under `docs/`, a
    /// directory named `plans` or `specs` at any depth is refused, compared case-insensitively
    /// because the Mac checkout agents read from is (`docs/Plans` is `docs/plans` there).
    static func isRoutinePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.unicodeScalars.contains(where: { $0 == "\\" || CharacterSet.controlCharacters.contains($0) }) else { return false }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 2, routineRoots.contains(String(segments[0])) else { return false }
        guard segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return false }
        if segments[0] == "docs",
           segments.dropFirst().dropLast().contains(where: { agentInstructionFolders.contains($0.lowercased()) }) {
            return false
        }
        return true
    }
}

// MARK: - Transport

/// What `GitHubProxyClient` sends through. A seam so no test reaches the network, and so the one
/// place that puts the bearer on a request is small and separate.
protocol GitHubTransport: Sendable {
    func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse)
}

/// The real transport. It uses the session that refuses redirects: a redirect would replay the
/// `Authorization` header to wherever it points, and the API has no reason to send one.
struct URLSessionGitHubTransport: GitHubTransport {
    let session: URLSession

    init(session: URLSession = NoRedirectSessionDelegate.session) { self.session = session }

    func send(_ request: URLRequest, bearer: String) async throws -> (Data, HTTPURLResponse) {
        var request = request
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}
