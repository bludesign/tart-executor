import Foundation
import Synchronization

public final class TartHost: Sendable {
    public let hostname: String
    public let url: URL
    public let priority: Int
    public let cpuLimit: Int?
    public let memoryLimit: Int?
    private let status = Mutex<TartHostStatus?>(nil)

    public var lastStatus: TartHostStatus? {
        get { status.withLock { $0 } }
        set { status.withLock { $0 = newValue } }
    }

    public init(hostname: String, url: URL, priority: Int, cpuLimit: Int?, memoryLimit: Int?) {
        self.hostname = hostname
        self.url = url
        self.priority = priority
        self.cpuLimit = cpuLimit
        self.memoryLimit = memoryLimit
    }
}
