import Foundation
import Testing
@testable import IrisKit

@Suite("A secret-shaped substring blocks Always-Allow from saving it (#1140)")
struct SecretLikeDetectorTests {
    // MARK: - Must fire, one fixture per named pattern, isolated from every other pattern
    //
    // Each fixture is built so deleting the ONE pattern it targets reds its test, and only that
    // test: no "Authorization"/"token"/"password"/etc. keyword appears near a fixture unless that
    // keyword IS the thing under test, and no fixture's value is long/mixed enough to also trip
    // `hasGenericMixedCaseToken` (round 2, dev-2's finding: the old fixtures, wrapped in an
    // "Authorization: Bearer"/"token" context for realism, were each caught by TWO patterns, so
    // deleting either alone left the suite green).

    @Test("an OAuth bearer header fires, and a Bearer value that is a $VAR reference does not, quoted or not")
    func bearerHeaderFires() {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'Authorization: Bearer shortvalue123' https://x"))
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("curl -H 'Authorization: Bearer $GITHUB_TOKEN' https://x"),
                "a shell-variable reference is a placeholder, not a literal secret")
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("curl -H 'Authorization: Bearer ${GITHUB_TOKEN}' https://x"))
        // round 2, dev-2's finding: the quote is the first char after the separator, not `$`.
        #expect(!SecretLikeDetector.containsSecretLikeSubstring(#"curl -H 'Authorization: Bearer "$GITHUB_TOKEN"' https://x"#))
    }

    @Test("a JWT fires, isolated from the Authorization-header and generic patterns")
    func jwtFires() {
        // No "Authorization" wording nearby, and the last segment kept under 40 chars so the
        // generic fallback can't also claim this fixture.
        let jwt = "eyJhbGciOiJIUzI1NiJ9" + "." + "eyJzdWIiOiIxMjM0NTY3ODkwIn0" + "." + "dGVzdHNpZ25hdHVyZTEyMw"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -d 'jwt=\(jwt)' https://x"))
    }

    @Test("an OpenAI/Anthropic sk- key fires, isolated from the named-flag pattern")
    func openAIOrAnthropicKeyFires() {
        let key = "sk-ant-api03-" + "abcdefghijklmnopqrstuvwxyz"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'x-request-id: \(key)' https://x"))
    }

    @Test("a GitHub token fires, isolated from the named-flag pattern")
    func githubTokenFires() {
        let token = "ghp_" + "abcdefghijklmnopqrstuvwxyz"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'x-request-id: \(token)' https://x"))
    }

    @Test("an AWS access key id fires, both the standing and temporary (ASIA) prefix")
    func awsAccessKeyIdFires() {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("aws configure set aws_access_key_id " + "AKIA" + "ABCDEFGHIJKLMNOP"))
        #expect(SecretLikeDetector.containsSecretLikeSubstring("aws configure set aws_access_key_id " + "ASIA" + "ABCDEFGHIJKLMNOP"))
    }

    @Test("a Slack token fires, isolated from the Authorization-header pattern")
    func slackTokenFires() {
        let token = "xoxb-" + "NOTAREALSLACKTOKEN-fixtureonly"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'x-request-id: \(token)' https://x"))
    }

    @Test("a Google API key fires, isolated from the generic pattern")
    func googleAPIKeyFires() {
        // The real shape is exactly 39 chars total ("AIza" + 35) — under the generic fallback's
        // 40-char floor, so this fixture only trips the dedicated pattern, not both (round 3,
        // dev-2's finding: a 41-char version here was ALSO caught by the generic scan, so
        // ablating this pattern alone left the suite green).
        let suffix = String((0..<35).map { i in Array("abcdefghij0123456789")[i % 20] })
        let key = "AIza" + suffix
        #expect(key.count == 39)
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'x-request-id: \(key)' https://x"))
    }

    @Test("a Stripe live key fires")
    func stripeKeyFires() {
        let key = "sk_live_" + "abcdefghijklmnop"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'x-request-id: \(key)' https://x"))
    }

    @Test("a Hugging Face token fires")
    func huggingFaceTokenFires() {
        let token = "hf_" + "abcdefghijklmnopqrstuvwxyz"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'x-request-id: \(token)' https://x"))
    }

    @Test("a GitLab personal access token fires")
    func gitlabTokenFires() {
        let token = "glpat-" + "abcdefghijklmnopqrstuvwxyz"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -H 'x-request-id: \(token)' https://x"))
    }

    @Test("an npm auth token fires")
    func npmAuthTokenFires() {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("echo '_authToken=" + "npm_abcdefghijklmnop" + "' >> .npmrc"))
    }

    @Test("an uppercase env-var assignment fires, and a $VAR-referencing one does not", arguments: [
        "NPM_TOKEN", "DB_PASSWORD", "GITHUB_TOKEN", "AWS_SECRET_ACCESS_KEY",
    ])
    func envVarAssignmentFires(_ name: String) {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("export \(name)=shortvalue123"))
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("export \(name)=$SOME_OTHER_VAR"))
    }

    @Test("a named CLI flag with an opaque value fires, hyphenated or not, space or = separated", arguments: [
        "mytool --apikey abcdefghijklmnop",
        "mytool --api-key abcdefghijklmnop",
        "mytool --access_token=abcdefghijklmnop",
        "mytool --password=SuperSecret1",
        "mysql --password hunter2x",
        "mytool --private-key abcdefghijklmnop",
        "mytool --private_key=abcdefghijklmnop",
    ])
    func namedFlagOpaqueValueFires(_ command: String) {
        #expect(SecretLikeDetector.containsSecretLikeSubstring(command))
    }

    @Test("a lowercase compound env-style assignment fires (#1156), and a DB column name does not", arguments: [
        "client_secret", "db_password", "oauth_token",
    ])
    func lowercaseEnvStyleAssignmentFires(_ name: String) {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("\(name)=shortvalue123"))
    }

    @Test("a multi-segment lowercase name fires on both sides of the suffix word (#1156 round 2)")
    func multiSegmentLowercaseAssignmentFires() {
        // round 2, dev-2/dev-3's finding: the first cut stopped at the first underscore before
        // the suffix word (missing "my_client_secret=") and required the suffix word to be
        // immediately followed by "=" (missing "aws_secret_access_key=", which has "access_key"
        // after "secret"). The planner's ruling: the latter is a fix, not an accepted gap —
        // "aws_secret_access_key" contains a whole "_secret_" segment, squarely in scope.
        #expect(SecretLikeDetector.containsSecretLikeSubstring("export my_client_secret=shortvalue123"))
        #expect(SecretLikeDetector.containsSecretLikeSubstring("export aws_secret_access_key=shortvalue123"))
        #expect(SecretLikeDetector.containsSecretLikeSubstring("export slack_bot_token=shortvalue123"))
    }

    @Test("primary_key= and foreign_key= do not fire: a bare '_key=' is a common, non-secret DB column argument (#1156)")
    func dbColumnKeyArgumentsDoNotFire() {
        // Values at or above the 4-char floor (\S{4,}) — a value under the floor would pass this
        // test even if "key" were (wrongly) added to the pattern's alternation, proving nothing.
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("UPDATE users SET primary_key=12345 WHERE id=2"))
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("SELECT * FROM orders WHERE foreign_key=67890"))
    }

    @Test("a PEM or PGP private-key block marker fires, with or without a key-type word (#1156)", arguments: [
        "-----BEGIN PRIVATE KEY-----",
        "-----BEGIN RSA PRIVATE KEY-----",
        "-----BEGIN OPENSSH PRIVATE KEY-----",
        "-----BEGIN PGP PRIVATE KEY BLOCK-----",
    ])
    func pemPrivateKeyMarkerFires(_ marker: String) {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("echo '\(marker)' > key.pem"))
    }

    @Test("credentials embedded in a URL's userinfo fire")
    func urlUserinfoFires() {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("git clone https://bob:hunter2hunter2@github.com/org/repo.git"))
    }

    @Test("curl's -u basic-auth flag fires, and a $VAR-referencing one does not")
    func curlBasicAuthFlagFires() {
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -u bob:hunter2hunter2 https://x"))
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("curl -u $USER:$PASS https://x"))
    }

    @Test("an unlabeled mixed-case base64-shaped token of 40+ chars fires")
    func unlabeledMixedCaseTokenFires() {
        let token = "aZ3kP9mQ7vX2nR8wT1yU4bC6dE0fG5hJ8kL2mN7pQ9r"
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -d 'auth=\(token)' https://x"))
    }

    @Test("the generic fallback's 40-char threshold is exact: 39 does not fire, 40 does")
    func genericThresholdIsExact() {
        // "aA0" repeated gives a mixed-case+digit run of any length, built programmatically so the
        // 39-vs-40 boundary is exact rather than hand-counted.
        let run39 = String(repeating: "aA0", count: 13) // 39 chars
        let run40 = run39 + "a" // 40 chars
        #expect(run39.count == 39 && run40.count == 40)
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("curl -d 'auth=\(run39)' https://x"),
                "a 39-char run must not fire — the threshold should be a hard 40, not a lower survivor")
        #expect(SecretLikeDetector.containsSecretLikeSubstring("curl -d 'auth=\(run40)' https://x"))
    }

    // MARK: - Must NOT fire (the false-positive guard)

    @Test("a 40-hex git SHA does not fire")
    func gitSHADoesNotFire() {
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("git checkout 1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b"))
    }

    @Test("a longer lowercase-hex checksum (e.g. a SHA-256) does not fire")
    func sha256ChecksumDoesNotFire() {
        #expect(!SecretLikeDetector.containsSecretLikeSubstring(
            "shasum -a 256 -c <<< '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd file.tar'"))
    }

    @Test("a UUID does not fire, lowercase or Foundation's own uppercase spelling")
    func uuidDoesNotFire() {
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("mytool --session-id 550e8400-e29b-41d4-a716-446655440000"))
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("mytool --session-id 550E8400-E29B-41D4-A716-446655440000"))
    }

    @Test("a lowercase word hyphenated onto an uppercase UUID does not fire (#1140 round 1 regression)")
    func hyphenatedWordPlusUUIDDoesNotFire() {
        // UUID().uuidString is uppercase hex; "ordinary-" + "-" + UUID used to form one run that
        // had lowercase, uppercase and a digit, all in the pre-fix charset that allowed `-`.
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("make ordinary-E4B5A1C2-9F3D-4A6B-8C7E-1D2F3A4B5C6D"))
    }

    @Test("a temp-directory path with an embedded UUID does not fire (#1140 round 1 regression)")
    func tempPathWithUUIDDoesNotFire() {
        #expect(!SecretLikeDetector.containsSecretLikeSubstring(
            "/private/var/folders/xx/yy/T/iris-256-E4B5A1C2-9F3D-4A6B-8C7E-1D2F3A4B5C6D/workspace/out.txt"))
    }

    @Test("a short, ordinary flag value does not fire")
    func shortFlagValueDoesNotFire() {
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("mytool --name foo"))
    }

    @Test("a password value under the length floor does not fire")
    func shortPasswordDoesNotFire() {
        #expect(!SecretLikeDetector.containsSecretLikeSubstring("mytool --password=x"))
    }

    @Test("an ordinary read-only command with no secret shape does not fire", arguments: [
        "git status", "swift test", "ls -la", "rg --files", "git log --oneline -20",
    ])
    func ordinaryCommandsDoNotFire(_ command: String) {
        #expect(!SecretLikeDetector.containsSecretLikeSubstring(command))
    }

    // MARK: - Bounded time (#1140 rounds 2 and 3: the generic scan, then a fold-added pattern,
    // each independently went quadratic; every adversarial fixture here runs the WHOLE detector,
    // not one branch, so a quadratic pattern added later trips this file without a new test.)

    /// Linear, not merely fast (#1469's queue ejection: the url-userinfo row took 1.044 s against a fixed 1.0 s on a
    /// busy runner). The detector runs on the input at full size and at an eighth of it, best of three each. A linear
    /// scan grows about 8x and a quadratic one about 64x, so a 24x bound catches the regression this guards with room
    /// on both sides, on any machine: both sizes are timed on the same one, a moment apart. `make(scale)` builds the
    /// input with each repeated piece's count multiplied by `scale`. TestClock, not Date() (#605).
    /// Keep the inputs this size: with the 1 ms floor on the small run, a quadratic shows only once the full-size run
    /// takes over 24 ms, which the real regressions this guards (seconds, #1140) do and a shrunk input might not.
    /// A loose ceiling (10 s, ten times the old fixed bound) still catches a change that is linear but far too slow.
    private func assertLinear(_ label: String, _ make: (Double) -> String, sourceLocation: SourceLocation = #_sourceLocation) {
        func best(_ text: String) -> Double {
            (0..<3).map { _ in
                let start = TestClock.now()
                _ = SecretLikeDetector.containsSecretLikeSubstring(text)
                return TestClock.seconds(since: start)
            }.min() ?? 0
        }
        let small = make(0.125), large = make(1)
        let (tSmall, tLarge) = (best(small), best(large))
        // A floor, so a scan too quick to time doesn't make the ratio noise.
        let ratio = tLarge / max(tSmall, 0.001)
        #expect(ratio < 24, "\(label): \(tSmall)s over \(small.count) chars, \(tLarge)s over \(large.count) (x\(ratio)): must grow linearly",
                sourceLocation: sourceLocation)
        #expect(tLarge < 10, "\(label): \(tLarge)s over \(large.count) chars, linear but far too slow", sourceLocation: sourceLocation)
    }

    private func repeated(_ piece: String, _ count: Int) -> (Double) -> String {
        { scale in String(repeating: piece, count: Int(Double(count) * scale)) }
    }

    @Test("an adversarial run of 100,000 alternating characters grows linearly with its length")
    func adversarialAlternatingCharsIsBoundedTime() {
        assertLinear("generic-scan adversarial (a+a+...)", repeated("a+", 50_000))
    }

    @Test("an adversarial URL-userinfo-shaped run with no closing '@' grows linearly with its length (#1140 round 3)")
    func adversarialUserinfoIsBoundedTime() {
        // The exact shape dev-3's round 3 measured: "://a:b" repeated, never reaching an "@" that
        // would let the match succeed, which is what made the unbounded quantifiers backtrack.
        assertLinear("url-userinfo adversarial (://a:b repeated, no @)", repeated("://a:b", 20_000))
    }

    @Test("an adversarial run of 'eyJ...' prefixes with no closing dots grows linearly with its length (#1140 round 3)")
    func adversarialJWTPrefixIsBoundedTime() {
        // dev-2's round-3 finding: three chained {5,}-then-"." groups took 26s on 99,000 chars of
        // this exact shape before the per-segment cap.
        assertLinear("jwt adversarial (eyJabcdef repeated, no dots)", repeated("eyJabcdef", 11_000))
    }

    @Test("an adversarial run of recurring lowercase-env-style anchors with no '=' grows linearly with its length (#1158 round 3)", arguments: [
        "a_secret_", "token_",
    ])
    func adversarialLowercaseEnvStyleIsBoundedTime(_ anchor: String) {
        // dev-2's round-3 finding: the unbounded prefix (`[a-z0-9_]*`) and the unbounded trailing-
        // segment repetition (`(_[a-z0-9]+)*`) backtracked together at every recurrence of the
        // anchor in a long run with no `=` — "a_secret_" x4000 (36,000 chars) took 1.6s, "token_"
        // x7000 (42,000 chars) took 3.1s, before both groups were capped.
        assertLinear("lowercase-env-style adversarial (\(anchor) repeated, no =)", repeated(anchor, 7000))
    }

    @Test("an adversarial run of bare uppercase letters (no separator) grows linearly with its length")
    func adversarialUppercaseRunIsBoundedTime() {
        // The shape that would expose a `[A-Z0-9_]*_` -style quantifier backtracking if one were
        // ever added without a literal to anchor it early: all-uppercase, no `_`, no `=`.
        assertLinear("all-uppercase adversarial (no separator)", repeated("A", 100_000))
    }

    @Test("the whole detector grows linearly over a combined, 300,000+ char adversarial stress input (#1158 round 3)")
    func combinedAdversarialStressIsBoundedTime() {
        // The planner's steer after this class recurred twice (#1154 round 2's url-userinfo,
        // #1158 round 2's lowercase-env-style): a per-pattern probe only guards the shape someone
        // happened to think of when they wrote it. This one runs the WHOLE detector — every
        // pattern plus the generic scan — over one large input combining every adversarial shape
        // found so far, so a newly added pattern that goes quadratic on ANY of these (or their
        // combination) trips this test without anyone writing a new one for it. Well over the
        // planner's 160,000-char floor.
        let parts: [(String, Int)] = [
            ("a_secret_", 4000),   // lowercase-env-style's class (#1158)
            ("a+", 20_000),        // the generic scan's class (#1140 r2)
            ("://a:b", 10_000),    // url-userinfo's class (#1140 r3)
            ("eyJabcdef", 10_000), // jwt's class (#1140 r3)
            ("A", 50_000),         // a long non-matching run
            ("token_", 7_000),     // the other lowercase-env-style anchor
        ]
        let stress: (Double) -> String = { scale in parts.map { repeated($0.0, $0.1)(scale) }.joined(separator: " ") }
        #expect(stress(1).count > 300_000)
        assertLinear("combined adversarial stress input", stress)
    }
}
