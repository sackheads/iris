import Foundation

/// What tells a store its file changed under it (`GuardTrustStore`, `GuardVerdictStore`): size,
/// modification time to the nanosecond, and inode (an atomic write is a new inode). Nil when the file isn't there.
struct FileStamp: Equatable {
    let size: Int64
    let modified: timespec
    let inode: UInt64

    init?(of url: URL) {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        size = Int64(st.st_size)
        modified = st.st_mtimespec
        inode = UInt64(st.st_ino)
    }

    static func == (a: FileStamp, b: FileStamp) -> Bool {
        a.size == b.size && a.inode == b.inode && a.modified.tv_sec == b.modified.tv_sec && a.modified.tv_nsec == b.modified.tv_nsec
    }
}
