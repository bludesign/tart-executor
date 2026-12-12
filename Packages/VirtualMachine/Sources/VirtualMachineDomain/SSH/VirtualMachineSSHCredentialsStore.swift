public protocol VirtualMachineSSHCredentialsStore: AnyObject, Sendable {
    var username: String? { get }
    var password: String? { get }
}
