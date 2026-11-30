import Foundation

/// Response body stream over an open regular file (`pread`, bounded chunks).
///
/// The expected content length is captured at open time; if the file shrinks
/// mid-read the stream throws instead of ending early, and `HTTPConnection`
/// closes the guest connection rather than presenting a short body as success.
final class SharedFileStream: HTTPBodyStream {
    let contentLength: Int

    private var fd: Int32
    private var offset: Int64
    private var remaining: Int64
    private var closed = false

    init(fd: Int32, offset: Int64, length: Int64) {
        self.fd = fd
        self.offset = offset
        self.remaining = length
        self.contentLength = Int(min(length, Int64(Int.max)))
    }

    func read(maxBytes: Int) throws -> [UInt8]? {
        guard !closed, remaining > 0 else { return nil }
        let want = Int(min(Int64(max(1, maxBytes)), remaining))
        var buffer = [UInt8](repeating: 0, count: want)
        var got = 0
        try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { throw SharedDirectoryError.io(EIO) }
            while got < want {
                let count = pread(fd, base + got, want - got, off_t(offset + Int64(got)))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw SharedDirectoryError.io(errno)
                }
                if count == 0 {
                    // Shrank below the size advertised in Content-Length.
                    throw SharedDirectoryError.io(ENODATA)
                }
                got += count
            }
        }
        offset += Int64(got)
        remaining -= Int64(got)
        return buffer
    }

    func close() {
        guard !closed else { return }
        closed = true
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
    }

    deinit { close() }
}
