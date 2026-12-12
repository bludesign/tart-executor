import Darwin
import Foundation
import Synchronization

/// Lock a separate file in the actual store. Tart takes its own lock on the directory
/// during clone and run. Keep this file in place so subsequent opens use the same inode.
final class TartStoreLock: Sendable {
    private let home: URL
    private let descriptor = Mutex<Int32?>(nil)

    init(home: URL) {
        self.home = home
    }

    deinit {
        descriptor.withLock { file in
            if let file { close(file) }
        }
    }

    func acquire() throws {
        try descriptor.withLock { descriptor in
            guard descriptor == nil else { return }
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let path = home.appendingPathComponent(".tart-executor.lock").path(percentEncoded: false)
            let file = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard file >= 0 else { throw lockError(errno) }
            guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
                let error = lockError(errno)
                close(file)
                throw error
            }
            descriptor = file
        }
    }

    private func lockError(_ code: Int32) -> NSError {
        let message = code == EWOULDBLOCK
            ? "Another executor owns the Tart store"
            : "Cannot lock the Tart store (\(String(cString: strerror(code))))"
        return NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [
            NSLocalizedDescriptionKey: "\(message) at \(home.path(percentEncoded: false))"
        ])
    }
}
