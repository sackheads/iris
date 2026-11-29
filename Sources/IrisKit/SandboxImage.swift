import CryptoKit
import Foundation

/// #1435 slice 4: Iris's own sandbox image. Stock `ubuntu:latest` has no git, though `ContainerVMGit` runs it, and
/// sandboxed agents should get every local git with no per-option prompt. So the image is built here, from a
/// Containerfile this file holds: a pinned Ubuntu, git, and a wrapper at `/usr/local/bin/git` that forces the broker's
/// settings (`VCSMirror.forcedConfig`) and execs the real git, moved off `PATH`. No hooks, no transport, no credential:
/// everything remote is `vcs`.
///
/// Off `PATH` is a convention, not a boundary: commands in the VM run as root, which can exec the real git by its path
/// (planner, G3). The boundary is that the VM holds no credential, and the host-side checks (#658) don't depend on the
/// wrapper.
enum SandboxImage {
    /// The Settings value that means Iris's image (the default since slice 4); any other value is the person's own
    /// image, used as it is, without the wrapper.
    static let irisReference = "iris-sandbox"
    /// The old default, which a launch migrates once to `irisReference` (planner, G2).
    static let stockReference = "ubuntu:latest"
    /// Ubuntu 26.04, by its index digest. git comes from apt, which floats: the build log records its version.
    static let base = "docker.io/library/ubuntu:26.04@sha256:651ba3fe3a830441e3deaf70fafac40d808a6bd2800a6f2c43130055159f23e6"
    static let realGit = "/usr/lib/iris/git"

    static let containerfile = """
        FROM \(base)
        RUN apt-get update \\
         && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends git \\
         && rm -rf /var/lib/apt/lists/* \\
         && mkdir -p /usr/lib/iris \\
         && mv /usr/bin/git \(realGit)
        COPY iris-git /usr/local/bin/git
        RUN chmod 0755 /usr/local/bin/git && echo "iris-sandbox: $(\(realGit) --version)"

        """

    /// What the wrapper forces: the broker's own settings with no transport at all, not even a local one (a clone or
    /// fetch fails), plus `safe.directory`, since the workspace's owner isn't the VM's root.
    static var forcedConfig: [(key: String, value: String)] {
        VCSMirror.forcedConfig(network: false, localTransport: false) + [("safe.directory", "*")]
    }

    /// The image's tag: a hash of everything this file puts in it, so a change to either rebuilds.
    static var tag: String {
        let digest = SHA256.hash(data: Data((containerfile + "\u{0}" + wrapperScript()).utf8))
        return "\(irisReference):" + digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// At the app's launch only (`IrisApp.openStore`): the old default becomes Iris's image, once; then, with a container
    /// runtime installed, its build starts in the background so the first sandboxed command or job doesn't pay for it. A
    /// use still builds it if this hasn't finished or failed.
    static func prepareAtLaunch(runtimeInstalled: Bool, config: ConfigManager = .shared) {
        if config.migrateStockSandboxImageIfNeeded() {
            print("[sandbox-image] the sandbox image setting moved from \(stockReference) to Iris's own (#1435)")
        }
        guard runtimeInstalled, config.sandboxImage == irisReference else { return }
        Task.detached(priority: .utility) {
            do { _ = try await SandboxImageBuilder.shared.ensure() } catch { print("[sandbox-image] \(error)") }
        }
    }

    /// The image a sandboxed command runs in: the person's own as set, or Iris's, built first if it isn't there. A
    /// build that fails throws `SandboxImageError` and never falls back to a stock image without the wrapper.
    static func resolve(_ setting: String, builder: SandboxImageBuilder = .shared) async throws -> String {
        setting == irisReference ? try await builder.ensure() : setting
    }

    /// The `-e` arguments that give the VM's git the account's commit identity (planner, G4): names and emails only,
    /// never a credential. None when GitHub isn't configured and matched.
    static func identityArguments(config: ConfigManager = .shared) -> [String] {
        guard config.hasGitHubToken, let login = config.githubLogin(), let id = config.githubAccountId else { return [] }
        let identity = GitHubProxyClient.commitIdentity(login: login, accountId: id)
        return ["GIT_AUTHOR_NAME", "GIT_COMMITTER_NAME"].flatMap { ["-e", "\($0)=\(identity.name)"] }
            + ["GIT_AUTHOR_EMAIL", "GIT_COMMITTER_EMAIL"].flatMap { ["-e", "\($0)=\(identity.email)"] }
    }

    /// The wrapper, a POSIX shell script (`real` is a test's own git on the host). Before the subcommand it allows only
    /// git's global options it knows (an unknown one is refused, so a new option that takes a value can't hide a `-c`
    /// behind it: dev-3, `--attr-source`), and refuses a caller's `-c` or `--config-env` naming a forced key (section
    /// and key, any subsection, any case) or an `include`/`includeIf` section, whose file would set any key at command
    /// scope (dev-3), and `--exec-path`. The refusal is the only guard there: a caller's `-c` is read after
    /// `GIT_CONFIG_COUNT`, so it would win (dev-1, measured on git 2.54). It drops every inherited `GIT_*` but the identity, forces the settings at
    /// command scope, and execs the real git. It never looks at the subcommand or its options: in the box, local git is
    /// free (#1435's reframe).
    static func wrapperScript(real: String = realGit) -> String {
        let pairs = forcedConfig
        let keys = Set(pairs.map { $0.key.lowercased() }).sorted().joined(separator: " ")
        var exports = ""
        for (i, pair) in pairs.enumerated() {
            exports += "export GIT_CONFIG_KEY_\(i)=\(quoted(pair.key)) GIT_CONFIG_VALUE_\(i)=\(quoted(pair.value))\n"
        }
        return """
            #!/bin/sh
            # Iris's git in the sandbox (#1435 slice 4): local git with no hooks, no transport and no credential.
            real=\(quoted(real))
            forced=\(quoted(keys))
            refuse() { echo "git: $1 is set by Iris in the sandbox and can't be changed here; remote work is the vcs tool" >&2; exit 128; }
            check() {
              name=$(printf '%s' "${1%%=*}" | tr '[:upper:]' '[:lower:]')
              case ${name%%.*} in include|includeif) refuse "${1%%=*}" ;; esac
              for f in $forced; do
                if [ "${f%%.*}" = "${name%%.*}" ] && [ "${f##*.}" = "${name##*.}" ]; then refuse "${1%%=*}"; fi
              done
            }
            next=
            for a in "$@"; do
              if [ -n "$next" ]; then
                case $next in -c|--config-env) check "$a" ;; esac
                next=; continue
              fi
              case $a in
                -c|--config-env|-C|--git-dir|--work-tree|--namespace|--super-prefix|--attr-source) next=$a ;;
                --config-env=*) check "${a#--config-env=}" ;;
                -c*) check "${a#-c}" ;;
                --exec-path|--exec-path=*) refuse --exec-path ;;
                --git-dir=*|--work-tree=*|--namespace=*|--super-prefix=*|--attr-source=*|--list-cmds=*) ;;
                -p|-P|--paginate|--no-pager|--bare|--no-replace-objects|--no-lazy-fetch|--no-optional-locks|--no-advice) ;;
                --literal-pathspecs|--glob-pathspecs|--noglob-pathspecs|--icase-pathspecs) ;;
                --html-path|--man-path|--info-path|--version|-v|--help|-h) ;;
                -*) echo "git: $a isn't a global option Iris's sandbox git knows; run without it" >&2; exit 128 ;;
                *) break ;;
              esac
            done
            for v in $(env | sed -n 's/^\\(GIT_[A-Za-z0-9_]*\\)=.*/\\1/p'); do
              case $v in GIT_AUTHOR_NAME|GIT_AUTHOR_EMAIL|GIT_COMMITTER_NAME|GIT_COMMITTER_EMAIL) ;; *) unset "$v" ;; esac
            done
            export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat
            export GIT_ASKPASS=/usr/bin/false SSH_ASKPASS=/usr/bin/false GIT_SSH_COMMAND=/usr/bin/false
            export GIT_CONFIG_COUNT=\(pairs.count)
            \(exports)exec "$real" "$@"

            """
    }

    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}

/// A build of Iris's image that failed: sandboxed use stops with the reason, never a stock image in its place.
struct SandboxImageError: Error, CustomStringConvertible, LocalizedError {
    let reason: String
    var description: String { "sandbox image build failed: \(reason)" }
    var errorDescription: String? { description }
}

/// Builds Iris's image once per content hash, for every caller at once: one build in flight, which each caller waits
/// on but its own cancellation ends for it alone.
final class SandboxImageBuilder: @unchecked Sendable {
    /// Under `swift test` the shared builder never spawns the real runtime: it reports the image present, so a test
    /// that reaches a sandbox site through `ConfigManager.shared`'s default gets the tag and nothing is built. A test of
    /// the build itself injects its own `launch`.
    static let shared = NSClassFromString("XCTestCase") != nil
        ? SandboxImageBuilder(launch: { _, _, _ in ("", "", 0) }) : SandboxImageBuilder()
    /// A cold build fetches the base and apt's packages: minutes, but finite.
    static let buildTimeoutSeconds = 1_200

    private let launch: CLIContainerRuntime.Launch
    private let startSystem: @Sendable () async -> Bool
    private let tag: String
    private let lock = NSLock()
    /// For the process: an image removed by hand meanwhile isn't noticed until the next launch rebuilds it (dev-3).
    private var built = false
    private var inFlight: Task<String, Error>?

    init(launch: @escaping CLIContainerRuntime.Launch = CLIContainerRuntime.spawnCLI,
         startSystem: @escaping @Sendable () async -> Bool = { await SandboxingManager.shared.startContainerSystem().success },
         tag: String = SandboxImage.tag) {
        self.launch = launch
        self.startSystem = startSystem
        self.tag = tag
    }

    /// The image's tag, once it exists; a failed build throws `SandboxImageError`, and the next call tries again.
    func ensure() async throws -> String {
        let task: Task<String, Error>? = lock.withLock {
            if built { return nil }
            if let inFlight { return inFlight }
            // The build itself, not a waiter, says when it's over: a waiter that times out or is cancelled leaves it
            // running, and the next caller joins it rather than starting a second (dev-3).
            let t = Task {
                do {
                    let tag = try await self.buildIfMissing()
                    self.lock.withLock { self.built = true; self.inFlight = nil }
                    return tag
                } catch {
                    self.lock.withLock { self.inFlight = nil }
                    throw error
                }
            }
            inFlight = t
            return t
        }
        guard let task else { return tag }
        do {
            return try await withTimeout(seconds: Double(Self.buildTimeoutSeconds + 60)) { try await task.value }
        } catch let error as SandboxImageError {
            throw error
        } catch is CancellationError {
            throw CancellationError()   // this caller's; the build goes on for the others
        } catch {
            throw SandboxImageError(reason: "\(error)")
        }
    }

    private func buildIfMissing() async throws -> String {
        if (try? await launch(["image", "inspect", tag], CLIContainerRuntime.housekeepingTimeoutSeconds, nil))?.exitCode == 0 {
            return tag
        }
        let context = FileManager.default.temporaryDirectory.appendingPathComponent("iris-sandbox-build-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: context) }
        do {
            try FileManager.default.createDirectory(at: context, withIntermediateDirectories: true)
            try SandboxImage.containerfile.write(to: context.appendingPathComponent("Containerfile"), atomically: true, encoding: .utf8)
            try SandboxImage.wrapperScript().write(to: context.appendingPathComponent("iris-git"), atomically: true, encoding: .utf8)
        } catch {
            throw SandboxImageError(reason: "its build folder could not be written: \(error.localizedDescription)")
        }
        let args = ["build", "--progress", "plain", "-t", tag, "-f", context.appendingPathComponent("Containerfile").path, context.path]
        var r: (stdout: String, stderr: String, exitCode: Int32)
        do {
            r = try await launch(args, Self.buildTimeoutSeconds, nil)
            if r.exitCode != 0, ToolExecutor.sandboxSetupHint(for: r.stderr + "\n" + r.stdout) != nil, await startSystem() {
                r = try await launch(args, Self.buildTimeoutSeconds, nil)
            }
        } catch {
            throw SandboxImageError(reason: "\(error)")
        }
        guard r.exitCode == 0 else {
            throw SandboxImageError(reason: CLIContainerRuntime.failure(stdout: r.stdout, stderr: r.stderr))
        }
        // apt's git floats under the pinned base, so the log says which one this build got.
        let version = (r.stdout + "\n" + r.stderr).split(whereSeparator: \.isNewline)
            .first { $0.contains("iris-sandbox: git version") }.map { $0.components(separatedBy: "iris-sandbox: ").last ?? "" }
        print("[sandbox-image] built \(tag) (\(version ?? "git version not reported"))")
        return tag
    }
}
