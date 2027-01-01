import Foundation

/// Reads a picked file only when it is an ordinary file of a sensible size.
enum BoundedFileRead: Equatable {
    case ok(Data)
    case tooLarge
    case unreadable

    /// Opens with O_RDONLY | O_NOFOLLOW | O_NONBLOCK and verifies S_ISREG via fstat on the open descriptor
    /// so oversized or special files (FIFOs, devices, swapped symlinks) can never blow RAM or block.
    static func read(_ url: URL, maxBytes: Int) -> BoundedFileRead {
        guard maxBytes > 0, maxBytes < Int.max, url.isFileURL else { return .unreadable }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return .unreadable }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return .unreadable
        }
        if st.st_size > Int64(maxBytes) {
            Darwin.close(fd)
            return .tooLarge
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard let data = try? handle.read(upToCount: maxBytes + 1), !data.isEmpty else { return .unreadable }
        if data.count > maxBytes { return .tooLarge }
        return .ok(data)
    }
}
