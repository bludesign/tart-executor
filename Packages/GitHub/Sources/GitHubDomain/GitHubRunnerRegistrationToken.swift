import Foundation

public struct GitHubRunnerRegistrationToken: Sendable {
    public let rawValue: String

    public init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}
