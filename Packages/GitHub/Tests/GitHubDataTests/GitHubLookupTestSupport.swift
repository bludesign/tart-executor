import Foundation
@testable import GitHubData
import GitHubDomain
import LoggingDomain
import Synchronization

func makeScanner(
    client: LookupGitHubClient = LookupGitHubClient(),
    scanConfiguration: GitHubScanConfiguration = .default
) -> GitHubActionsScanner {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [JobURLProtocol.self]
    return GitHubActionsScanner(
        client: client,
        credentialsStore: LookupCredentials(),
        runnerScope: .organization,
        configuration: scanConfiguration,
        logger: LookupLogger(),
        session: URLSession(configuration: configuration)
    )
}

final class LookupGitHubClient: GitHubClient {
    private let calls = Mutex(0)
    var tokenCalls: Int { calls.withLock { $0 } }

    func getAppAccessToken(runnerScope _: GitHubRunnerScope) async throws -> GitHubAppAccessToken {
        calls.withLock { $0 += 1 }
        return GitHubAppAccessToken("installation-token")
    }

    func getRunnerRegistrationToken(
        with _: GitHubAppAccessToken,
        runnerScope _: GitHubRunnerScope
    ) async throws -> GitHubRunnerRegistrationToken {
        throw GitHubJobLookupError.unsupported
    }

    func getRunnerDownloadURL(with _: GitHubAppAccessToken, runnerScope _: GitHubRunnerScope) async throws -> URL {
        throw GitHubJobLookupError.unsupported
    }
}

private final class LookupCredentials: GitHubCredentialsStore {
    let organizationName: String? = "owner"
    let repositoryName: String? = nil
    let ownerName: String? = nil
    let appId: String? = nil
    let privateKey: Data? = nil
}

private final class LookupLogger: Logger {
    func info(_: String, parameters _: [String: String]?) {}
    func error(_: String, parameters _: [String: String]?) {}
}

final class JobURLProtocol: URLProtocol {
    private struct StubResponse {
        let status: Int
        let body: String
        let headers: [String: String]
    }

    private struct State {
        var responses = [StubResponse]()
        var capturedRequests = [URLRequest]()
    }

    private static let state = Mutex(State())

    static var requests: [URLRequest] {
        state.withLock { $0.capturedRequests }
    }

    static func reset() {
        state.withLock { $0 = State() }
    }

    static func enqueue(status: Int, body: String, headers: [String: String] = [:]) {
        state.withLock { $0.responses.append(StubResponse(status: status, body: body, headers: headers)) }
    }

    override static func canInit(with _: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = Self.state.withLock { state in
            state.capturedRequests.append(request)
            return state.responses.isEmpty ? nil : state.responses.removeFirst()
        }
        guard let response, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let httpResponse = HTTPURLResponse(
            url: url,
            statusCode: response.status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json", "ETag": "lookup-response"].merging(response.headers) { _, new in new }
        )!
        client?.urlProtocol(self, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(response.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
