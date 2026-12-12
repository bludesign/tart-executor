import Foundation
import GitHubDomain
import LoggingDomain
import SSHDomain

private enum GitHubActionsRunnerSSHConnectionHandlerError: LocalizedError {
    case organizationNameUnavailable
    case invalidRunnerURL
    case registrationUnconfirmed
    case monitorDisconnected

    var errorDescription: String? {
        switch self {
        case .registrationUnconfirmed:
            return "Runner registration could not be confirmed"
        case .monitorDisconnected:
            return "Runner monitor disconnected before receiving the job-start marker"
        case .organizationNameUnavailable:
            return "The organization name is unavailable"
        case .invalidRunnerURL:
            return "The runner URL is invalid. Ensure the organization name is correct"
        }
    }
}

public final class GitHubActionsRunnerSSHConnectionHandler: VirtualMachineSSHConnectionHandler {
    private let logger: Logger
    private let client: GitHubClient
    private let credentialsStore: GitHubCredentialsStore
    private let configuration: GitHubActionsRunnerConfiguration

    public init(
        logger: Logger,
        client: GitHubClient,
        credentialsStore: GitHubCredentialsStore,
        configuration: GitHubActionsRunnerConfiguration
    ) {
        self.logger = logger
        self.client = client
        self.credentialsStore = credentialsStore
        self.configuration = configuration
    }

    public func didConnect(to virtualMachine: VirtualMachine, through connection: SSHConnection) async throws {
        let runnerURL = try await getRunnerURL()
        let appAccessToken = try await client.getAppAccessToken(runnerScope: configuration.runnerScope)
        let runnerToken = try await client.getRunnerRegistrationToken(
            with: appAccessToken,
            runnerScope: configuration.runnerScope
        )
        let runnerDownloadURL = try await client.getRunnerDownloadURL(
            with: appAccessToken,
            runnerScope: configuration.runnerScope
        )
        let terminator = "TART_RUNNER_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let script = setupScript(
            name: virtualMachine.name,
            labels: virtualMachine.runnerLabels ?? configuration.runnerLabels,
            url: runnerURL,
            downloadURL: runnerDownloadURL,
            token: runnerToken.rawValue
        )
        try await connection.executeCommand("""
        set -e
        umask 077
        mkdir -p "$HOME/.tartelet"
        rm -f "$HOME/.tartelet/registered" "$HOME/.tartelet/activate" "$HOME/.tartelet/busy"
        cat > "$HOME/start-runner.sh" <<'\(terminator)'
        \(script)
        \(terminator)
        chmod 700 "$HOME/start-runner.sh"
        open -a Terminal "$HOME/start-runner.sh"
        """)
        // Terminal launches asynchronously. Require a marker from successful config.sh,
        // and hold run.sh until the host has disarmed the startup deadline.
        let registration = try await connection.readCommandOutput("""
        while [ ! -f "$HOME/.tartelet/registered" ]; do sleep 1; done
        cat "$HOME/.tartelet/registered"
        """)
        guard registration == virtualMachine.name else {
            throw GitHubActionsRunnerSSHConnectionHandlerError.registrationUnconfirmed
        }
    }

    public func waitForJobStart(through connection: SSHConnection) async throws -> Bool {
        let result = try await connection.readCommandOutput("""
        set -e
        touch "$HOME/.tartelet/activate"
        while [ ! -f "$HOME/.tartelet/busy" ]; do sleep 1; done
        printf busy
        """)
        guard result == "busy" else {
            throw GitHubActionsRunnerSSHConnectionHandlerError.monitorDisconnected
        }
        return true
    }

    public func confirmIdle(of virtualMachine: VirtualMachine, through connection: SSHConnection) async throws -> Bool {
        let owner = try await connection.readCommandOutput("""
        # Runner.Worker can already be alive before the job-start hook executes.
        # Only pgrep's explicit no-match result counts. Errors are inconclusive.
        pgrep -x Runner.Worker >/dev/null
        if [ "$?" -eq 1 ] && [ -f "$HOME/.tartelet/registered" ] && [ ! -e "$HOME/.tartelet/busy" ]; then
          cat "$HOME/.tartelet/registered"
        fi
        """)
        // A stale DHCP or ARP entry might have connected us to a different VM.
        return owner == virtualMachine.name
    }

    func setupScript(name: String, labels: String, url: URL, downloadURL: URL, token: String) -> String {
        // Quote each interpolated value independently of the quoted SSH heredoc.
        func literal(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }

        return #"""
        #!/bin/zsh
        set -eo pipefail
        trap 'sudo -n shutdown -h now' EXIT
        original_umask=$(umask)
        umask 077
        state="$HOME/.tartelet"
        archive="$HOME/actions-runner.tar.gz"
        runner="$HOME/actions-runner"
        rm -f "$HOME/start-runner.sh"

        curl -fsSI --connect-timeout 5 --max-time 10 --retry 8 --retry-all-errors \
          --retry-delay 2 --retry-max-time 90 https://github.com >/dev/null
        if [ ! -x "$runner/config.sh" ] || [ ! -x "$runner/run.sh" ]; then
          if [ ! -f "$archive" ]; then
            curl -fsSL --connect-timeout 10 --max-time 120 --retry 2 \
              -o "$archive" \#(literal(downloadURL.absoluteString))
          fi
          mkdir -p "$runner"
          tar xzf "$archive" --directory "$runner"
        fi

        cat > "$state/job-started.sh" <<'JOB_STARTED'
        #!/bin/zsh
        set -e
        touch "$HOME/.tartelet/busy"
        if [ -f "$HOME/.tartelet/pre-run.sh" ]; then
          if [ -x "$HOME/.tartelet/pre-run.sh" ]; then
            exec "$HOME/.tartelet/pre-run.sh"
          fi
          exec /bin/bash "$HOME/.tartelet/pre-run.sh"
        fi
        JOB_STARTED
        chmod 700 "$state/job-started.sh"

        cd "$runner"
        ./config.sh \
          --url \#(literal(url.absoluteString)) \
          --unattended --ephemeral --replace \
          --labels \#(literal(labels)) \
          --name \#(literal(name)) \
          --runnergroup \#(literal(configuration.runnerGroup)) \
          --work "_work" \
          --token \#(literal(token)) \#(configuration.runnerDisableUpdates ? "--disableupdate" : "")

        # Preserve other runner settings from the image and the user's existing hooks.
        export ACTIONS_RUNNER_HOOK_JOB_STARTED="$state/job-started.sh"
        touch .env
        sed -i '' '/^ACTIONS_RUNNER_HOOK_JOB_STARTED=/d' .env
        printf '\nACTIONS_RUNNER_HOOK_JOB_STARTED=%s\n' "$ACTIONS_RUNNER_HOOK_JOB_STARTED" >> .env
        if [ -f "$state/post-run.sh" ]; then
          sed -i '' '/^ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/d' .env
          printf 'ACTIONS_RUNNER_HOOK_JOB_COMPLETED=%s\n' "$state/post-run.sh" >> .env
        fi

        printf '%s' \#(literal(name)) > "$state/registered.tmp"
        mv "$state/registered.tmp" "$state/registered"
        for attempt in {1..60}; do
          if [ -f "$state/activate" ]; then
            umask "$original_umask"
            ./run.sh
            exit
          fi
          sleep 1
        done
        exit 1
        """#
    }
}

private extension GitHubActionsRunnerSSHConnectionHandler {
    private func getRunnerURL() async throws -> URL {
        switch configuration.runnerScope {
        case .organization:
            let organizationName = try await getOrganizationName()
            guard let runnerURL = URL(string: "https://github.com/" + organizationName) else {
                logger.info("Invalid runner URL for organization with name \(organizationName)")
                throw GitHubActionsRunnerSSHConnectionHandlerError.invalidRunnerURL
            }
            return runnerURL
        case .repo:
            guard
                let ownerName = credentialsStore.ownerName,
                let repositoryName = credentialsStore.repositoryName,
                let runnerURL = URL(string: "https://github.com/\(ownerName)/\(repositoryName)")
            else {
                logger.info("Invalid runner URL for repository")
                throw GitHubActionsRunnerSSHConnectionHandlerError.invalidRunnerURL
            }
            return runnerURL
        }
    }

    private func getOrganizationName() async throws -> String {
        guard let organizationName = credentialsStore.organizationName else {
            logger.info("The GitHub organization name is not available")
            throw GitHubActionsRunnerSSHConnectionHandlerError.organizationNameUnavailable
        }
        return organizationName
    }
}
