import Foundation

/// The two sides of the root helper that keeps a closed lid awake, as NSXPC speaks it.
@objc public protocol LidHelperProtocol {
    /// Turns lid-closed awake on or off. The helper drops it by itself after `leaseSeconds` unless asked again.
    func setLidAwake(_ on: Bool, leaseSeconds: Int, reply: @escaping (Bool, String?) -> Void)
    /// Whether lid-closed awake is on, and when its lease ends.
    func status(reply: @escaping (Bool, Date?) -> Void)
}

public enum PowerIdentity {
    public static let lidHelperService = "com.rick.lidhelper"
    public static let keeperBundleID = "com.rick.keeper"
    public static let lidHelperBundleID = "com.rick.lidhelper"
    public static let appBundleID = "com.rick.app"
}
