import Foundation

/// #1683 (I-313 (c), "Narrow in place; widen by re-creating"): the three in-place changes the owner may make to a job's
/// grant with `/jobs narrow`, applied with no confirm, and the refusal for anything else. Every result is a sub-grant of
/// what it came from (`isSubGrant(of:)`), so nothing here can widen what a job was granted at creation.
extension JobGrant {
    enum Narrowing: Equatable, Sendable {
        /// Drop the mount whose source is this path.
        case unmount(String)
        /// Make the read-write mount whose source is this path read-only.
        case readOnly(String)
        /// Turn the network off: the job's no-network mode, the isolated network (§0.7).
        case networkOff
    }

    /// The grant after `narrowing`, or the sentence saying why it doesn't apply. A refusal changes nothing.
    func narrowed(_ narrowing: Narrowing) -> Result<JobGrant, ToolMessage> {
        var result = self
        switch narrowing {
        case .networkOff:
            guard network else { return .failure(ToolMessage("its network is already off.")) }
            result.network = false
        case .unmount(let path):
            guard let index = mountIndex(path) else { return .failure(ToolMessage(Self.noMount(path, in: self))) }
            result.mounts.remove(at: index)
        case .readOnly(let path):
            guard let index = mountIndex(path) else { return .failure(ToolMessage(Self.noMount(path, in: self))) }
            let mount = mounts[index]
            guard !mount.readOnly else { return .failure(ToolMessage("\(mount.source) is already read-only.")) }
            result.mounts[index] = ContainerMount(source: mount.source, target: mount.target, readOnly: true)
        }
        // The creation rule (`readOnlyFirst`): the first mount is the working directory, so it's read-write whenever a
        // later one is. Reordering to keep it would change which mount sits over which, so the order to narrow in is
        // the person's: make the later read-write mounts read-only (or drop them) first.
        if let first = result.mounts.first, first.readOnly, let rw = result.mounts.first(where: { !$0.readOnly }) {
            return .failure(ToolMessage("that would leave the read-only \(first.source) first while \(rw.source) is "
                + "read-write, and the first mount is the job's working directory. Make \(rw.source) read-only or "
                + "unmount it first, then try again."))
        }
        // A nested mount: dropping the inner one leaves its path to the mount around it, on the host (its source) or in
        // the container (its target), and a read-write one there would widen the grant (the planner's #1838 review).
        guard result.isSubGrant(of: self) else {
            if case .unmount(let path) = narrowing, let index = mountIndex(path) {
                let dropped = mounts[index]
                let outer = result.mounts.first { !$0.readOnly
                    && (Self.isUnder(dropped.source, $0.source) || Self.isUnder(dropped.target, $0.target)) }
                return .failure(ToolMessage("unmounting \(dropped.source) would leave its path to "
                    + (outer.map { "the read-write \($0.source)" } ?? "a wider mount") + ", which widens the grant. "
                    + "Re-create the job with `schedule_job` in its conversation to change it."))
            }
            return .failure(ToolMessage("that would widen the grant; re-create the job with `schedule_job` in its conversation."))
        }
        return .success(result)
    }

    /// Whether `self` grants nothing `other` doesn't: every mount is one of `other`'s, same source and target, read-only
    /// wherever `other`'s is, and the network is on only if `other`'s is. Order isn't access, so it isn't compared.
    func isSubGrant(of other: JobGrant) -> Bool {
        guard !network || other.network else { return false }
        let entries = mounts.allSatisfy { mine in
            other.mounts.contains { $0.source == mine.source && $0.target == mine.target && (mine.readOnly || !$0.readOnly) }
        }
        // And per path, as a mount nests (`covering`: the innermost wins): at every path any mount of either grant names,
        // on the host (sources) and in the container (targets), this grant's access is no more than `other`'s. A widening
        // anywhere shows at one of those paths, since the innermost mount there is one of them.
        let named = mounts + other.mounts
        return entries && [\ContainerMount.source, \ContainerMount.target].allSatisfy { side in
            named.map { $0[keyPath: side] }.allSatisfy { access(at: $0, side) <= other.access(at: $0, side) }
        }
    }

    /// What a path gets from the innermost mount covering it on `side` (stored, canonical paths, compared as spelled).
    private func access(at path: String, _ side: KeyPath<ContainerMount, String>) -> Int {
        guard let inner = mounts.filter({ Self.isUnder(path, $0[keyPath: side]) })
                .max(by: { $0[keyPath: side].count < $1[keyPath: side].count }) else { return 0 }
        return inner.readOnly ? 1 : 2
    }

    private static func isUnder(_ path: String, _ root: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// The mount `path` names: its source as stored (canonical), or `path` canonicalised the way a grant's sources were.
    private func mountIndex(_ path: String) -> Int? {
        mounts.firstIndex { $0.source == path } ?? {
            let canonical = IrisPaths.canonicalPath(path)
            return mounts.firstIndex { $0.source == canonical }
        }()
    }

    static func noMount(_ path: String, in grant: JobGrant) -> String {
        let sources = grant.mounts.map(\.source)
        return "it has no mount of \(path)"
            + (sources.isEmpty ? " (it has no mounts)." : "; its mounts are \(sources.joined(separator: ", ")).")
    }

    /// What `/jobs narrow` answers for anything that isn't one of the three narrowings: every widening is a new grant,
    /// which only a re-created job gets, reviewed as one.
    static func widenRefusal(_ name: String?) -> String {
        let job = name.map { "**\($0)**" } ?? "a job"
        return "Not changed: only narrowing is applied in place, with `/jobs narrow <name> unmount <path>`, "
            + "`/jobs narrow <name> readonly <path>` or `/jobs narrow <name> network off`. Adding a mount, making one "
            + "read-write, turning the network on or changing a path widens what \(job) may do: re-create it with "
            + "`schedule_job` in its conversation, which shows the new grant for review."
    }
}
