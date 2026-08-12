import Foundation

/// Features that were previously gated behind a Stacio license.
///
/// Stacio no longer requires a license; every feature is enabled. This enum and
/// the `LicenseFeatureAccessProviding` protocol are retained only so existing
/// call sites keep compiling without behavioral change.
public enum StacioLicensedFeature: CaseIterable, Sendable {
    case multiExec
    case aiAgent
    case bastionHost
    case sshTunnel
    case advancedMetrics
    case fileSync
    case proxyJump
    case sessionBulkIO

    public var entitlement: String {
        switch self {
        case .multiExec: StacioLicenseEntitlement.multiExec
        case .aiAgent: StacioLicenseEntitlement.aiAgent
        case .bastionHost: StacioLicenseEntitlement.bastionHost
        case .sshTunnel: StacioLicenseEntitlement.sshTunnel
        case .advancedMetrics: StacioLicenseEntitlement.advancedMetrics
        case .fileSync: StacioLicenseEntitlement.fileSync
        case .proxyJump: StacioLicenseEntitlement.proxyJump
        case .sessionBulkIO: StacioLicenseEntitlement.sessionBulkIO
        }
    }
}

public protocol LicenseFeatureAccessProviding {
    func isEnabled(_ feature: StacioLicensedFeature) -> Bool
}

public struct UnrestrictedLicenseFeatureAccessProvider: LicenseFeatureAccessProviding {
    public init() {}
    public func isEnabled(_ feature: StacioLicensedFeature) -> Bool { true }
}

public struct LocalLicenseFeatureAccessProvider: LicenseFeatureAccessProviding {
    public init() {}
    public func isEnabled(_ feature: StacioLicensedFeature) -> Bool { true }
}

public extension Notification.Name {
    static let stacioLicenseAuthorizationDidChange = Notification.Name(
        "Stacio.LicenseAuthorizationDidChange"
    )
}
