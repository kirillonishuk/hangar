import Foundation

/// Replaces `url` with `data`: temp file next to it → `flush` → rename. A failure at any step leaves the old file as it
/// was and removes the temp. Own temp instead of `Data.write(.atomic)`, which renames before the data is on disk.
func writeDurably(_ data: Data, to url: URL, flush: (Int32) throws -> Void = { try flushToDisk($0) }) throws {
    var st = stat()
    let mode = stat(url.path, &st) == 0 ? st.st_mode & 0o777 : nil
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, mode ?? 0o644)
    guard fd >= 0 else { throw lastPOSIXError() }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
        if let mode, fchmod(fd, mode) != 0 { throw lastPOSIXError() }  // open's mode is masked by umask
        try handle.write(contentsOf: data)
        try flush(fd)
        try handle.close()
        guard rename(tmp.path, url.path) == 0 else { throw lastPOSIXError() }
    } catch {
        unlink(tmp.path)
        throw error
    }
}

/// Everything written to `fd` reaches the disk before any later write (the rename): a barrier, much cheaper than
/// F_FULLFSYNC; `fsync` only where the file system has no barrier: after a real error `fsync` may succeed on lost data.
/// `barrier` is a test seam.
func flushToDisk(_ fd: Int32, barrier: (Int32) -> Int32 = { fcntl($0, F_BARRIERFSYNC) }) throws {
    if barrier(fd) == 0 { return }
    guard [ENOTSUP, EINVAL, ENOTTY].contains(errno) else { throw lastPOSIXError() }
    guard fsync(fd) == 0 else { throw lastPOSIXError() }
}

private func lastPOSIXError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
