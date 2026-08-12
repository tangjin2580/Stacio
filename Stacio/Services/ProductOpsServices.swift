import AppKit
import CryptoKit
import Foundation

public enum ProductOpsError: LocalizedError, Equatable {
    case missingAPIBaseURL
    case missingFeedbackProductAPIKey
    case invalidResponseStatus(Int)
    case invalidURL
    case invalidOfflineLicenseToken
    case invalidFeedbackReport([FeedbackReportValidationError])
    case rateLimited(retryAfter: TimeInterval?, requestID: String?)
    case offline
    case timeout
    case client(message: String, requestID: String?)
    case server(message: String, requestID: String?)
    case backend(code: String, message: String, requestID: String?, statusCode: Int)
    case licenseIdentityMismatch
    case invalidSignedLicenseToken
    case licenseClaimsMismatch
    case licenseStorageUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .missingAPIBaseURL:
            return "尚未配置 Stacio 服务地址。"
        case .missingFeedbackProductAPIKey:
            return "尚未配置反馈产品公钥。"
        case .invalidResponseStatus(let statusCode):
            return "服务返回异常状态：HTTP \(statusCode)。"
        case .invalidURL:
            return "Stacio 服务地址无效。"
        case .invalidOfflineLicenseToken:
            return "离线授权 token 无效或签名校验未通过。"
        case .invalidFeedbackReport(let errors):
            return "反馈内容校验失败：\(errors.map(\.displayName).joined(separator: "、"))。"
        case .rateLimited(let retryAfter, let requestID):
            let suffix = requestID.map { " 请求 ID：\($0)。" } ?? ""
            if let retryAfter {
                return "请求过于频繁，请 \(Int(retryAfter)) 秒后重试。\(suffix)"
            }
            return "请求过于频繁，请稍后重试。\(suffix)"
        case .offline:
            return "网络不可用，请连接网络后重试。"
        case .timeout:
            return "请求超时，请稍后重试。"
        case .client(let message, let requestID):
            let suffix = requestID.map { " 请求 ID：\($0)。" } ?? ""
            return message.isEmpty ? "请求未被服务接受。\(suffix)" : "\(message)\(suffix)"
        case .server(let message, let requestID):
            let suffix = requestID.map { " 请求 ID：\($0)。" } ?? ""
            return message.isEmpty ? "服务暂时不可用。\(suffix)" : "\(message)\(suffix)"
        case .backend(_, let message, let requestID, let statusCode):
            let suffix = requestID.map { " 请求 ID：\($0)。" } ?? ""
            let fallback = (500..<600).contains(statusCode) ? "服务暂时不可用。" : "请求未被服务接受。"
            return message.isEmpty ? "\(fallback)\(suffix)" : "\(message)\(suffix)"
        case .licenseIdentityMismatch:
            return "授权信息与填写的用户名或邮箱不匹配。"
        case .invalidSignedLicenseToken:
            return "后台返回的 License 签名无效。"
        case .licenseClaimsMismatch:
            return "后台返回的 License 签名内容与授权信息不一致。"
        case .licenseStorageUnavailable(let message):
            return "License 安全存储不可用：\(message)"
        }
    }

    public static func classify(_ error: Error) -> ProductOpsError {
        if let productOpsError = error as? ProductOpsError {
            return productOpsError
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .offline
            case .timedOut:
                return .timeout
            default:
                break
            }
        }
        return .server(message: error.localizedDescription, requestID: nil)
    }

    public var backendErrorCode: String? {
        guard case .backend(let code, _, _, _) = self else { return nil }
        return code
    }

    public var backendStatusCode: Int? {
        guard case .backend(_, _, _, let statusCode) = self else { return nil }
        return statusCode
    }

    public static func responseError(data: Data, response: HTTPURLResponse) -> ProductOpsError {
        let requestID = response.value(forHTTPHeaderField: "X-Request-ID")
            ?? response.value(forHTTPHeaderField: "x-request-id")
        if response.statusCode == 429 {
            return .rateLimited(
                retryAfter: retryAfter(from: response.value(forHTTPHeaderField: "Retry-After")),
                requestID: requestID
            )
        }
        let details = serverDetails(from: data)
        let message = details.message
            ?? ((500..<600).contains(response.statusCode)
                ? "服务暂时不可用。"
                : "服务返回异常状态：HTTP \(response.statusCode)。")
        if let code = details.code?.trimmingCharacters(in: .whitespacesAndNewlines), code.isEmpty == false {
            return .backend(code: code, message: message, requestID: requestID, statusCode: response.statusCode)
        }
        if (400..<500).contains(response.statusCode) {
            return .client(message: message, requestID: requestID)
        }
        return .server(message: message, requestID: requestID)
    }

    private static func retryAfter(from value: String?) -> TimeInterval? {
        guard let value else { return nil }
        if let seconds = TimeInterval(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return seconds
        }
        return nil
    }

    private static func serverDetails(from data: Data) -> (code: String?, message: String?) {
        guard data.isEmpty == false else { return (nil, nil) }
        if let envelope = try? JSONDecoder.productOps.decode(ProductOpsServerErrorEnvelope.self, from: data) {
            return (envelope.error?.code, envelope.message ?? envelope.error?.message)
        }
        let plainText = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (nil, plainText.hasPrefix("{") ? nil : (plainText.isEmpty ? nil : plainText))
    }
}

private struct ProductOpsServerErrorEnvelope: Decodable {
    var error: ProductOpsServerErrorValue?
    var message: String?
}

private enum ProductOpsServerErrorValue: Decodable {
    case text(String)
    case details(message: String?, code: String?)

    var message: String? {
        switch self {
        case .text(let value):
            return value
        case .details(let message, let code):
            return message ?? code
        }
    }

    var code: String? {
        switch self {
        case .text:
            return nil
        case .details(_, let code):
            return code
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            self = .text(value)
            return
        }
        let details = try container.decode(Details.self)
        self = .details(message: details.message, code: details.code)
    }

    private struct Details: Decodable {
        var code: String?
        var message: String?
    }
}

public enum ProductOpsReleaseChannel: String, Codable, Equatable, CaseIterable {
    case stable
    case beta

    public var displayName: String {
        switch self {
        case .stable:
            return "Stable"
        case .beta:
            return "Beta"
        }
    }
}

public struct ProductOpsConfiguration: Equatable {
    public var apiBaseURL: URL?
    public var feedbackProductAPIKey: String
    public var productID: String
    public var updateChannel: ProductOpsReleaseChannel
    public var betaUpdatesEnabled: Bool
    public var stableAppcastURL: URL?
    public var betaAppcastURL: URL?
    public var sparklePublicEDKey: String

    public init(
        apiBaseURL: URL? = URL(string: "https://ops.stacio.cn"),
        feedbackProductAPIKey: String = "",
        productID: String = "stacio",
        updateChannel: ProductOpsReleaseChannel = .stable,
        betaUpdatesEnabled: Bool = false,
        stableAppcastURL: URL? = URL(string: "https://ops.stacio.cn/updates/stacio/stable/appcast.xml"),
        betaAppcastURL: URL? = URL(string: "https://ops.stacio.cn/updates/stacio/beta/appcast.xml"),
        sparklePublicEDKey: String = ""
    ) {
        self.apiBaseURL = apiBaseURL
        self.feedbackProductAPIKey = feedbackProductAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        self.productID = productID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "stacio" : productID.trimmingCharacters(in: .whitespacesAndNewlines)
        self.updateChannel = updateChannel
        self.betaUpdatesEnabled = betaUpdatesEnabled
        self.stableAppcastURL = stableAppcastURL
        self.betaAppcastURL = betaAppcastURL
        self.sparklePublicEDKey = sparklePublicEDKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var effectiveUpdateChannel: ProductOpsReleaseChannel {
        betaUpdatesEnabled ? updateChannel : .stable
    }

    public var effectiveAppcastURL: URL? {
        switch effectiveUpdateChannel {
        case .stable:
            return stableAppcastURL
        case .beta:
            return betaAppcastURL ?? stableAppcastURL
        }
    }
}

public final class ProductOpsConfigurationStore {
    public enum Key {
        public static let productID = "StacioProductOpsProductID"
        public static let apiBaseURL = "Stacio.ProductOps.apiBaseURL"
        public static let updateChannel = "Stacio.ProductOps.updateChannel"
        public static let betaUpdatesEnabled = "Stacio.ProductOps.betaUpdatesEnabled"
        public static let feedbackProductAPIKey = "Stacio.ProductOps.feedbackProductAPIKey"
        public static let stableAppcastURL = "Stacio.ProductOps.stableAppcastURL"
        public static let betaAppcastURL = "Stacio.ProductOps.betaAppcastURL"
        public static let sparklePublicEDKey = "Stacio.ProductOps.sparklePublicEDKey"
    }

    private enum BundleKey {
        static let apiBaseURL = "StacioProductOpsAPIBaseURL"
        static let productID = "StacioProductOpsProductID"
        static let updateChannel = "StacioProductOpsUpdateChannel"
        static let betaUpdatesEnabled = "StacioProductOpsBetaUpdatesEnabled"
        static let feedbackProductAPIKey = "StacioFeedbackProductAPIKey"
        static let stableAppcastURL = "SUFeedURL"
        static let betaAppcastURL = "StacioSparkleBetaAppcastURL"
        static let sparklePublicEDKey = "SUPublicEDKey"
    }

    private let defaults: UserDefaults
    private let environment: [String: String]
    private let bundleInfo: [String: Any]
    private let allowsDevelopmentOverrides: Bool

    public init(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        bundleInfo: [String: Any]? = nil,
        allowsDevelopmentOverrides: Bool = false
    ) {
        self.defaults = defaults
        self.environment = environment
        self.bundleInfo = bundleInfo ?? Bundle.main.infoDictionary ?? [:]
        self.allowsDevelopmentOverrides = allowsDevelopmentOverrides
    }

    public func load() -> ProductOpsConfiguration {
        let rawBaseURL = developmentOverride("STACIO_PRODUCT_OPS_API_BASE_URL")
            ?? stringValue(for: Key.apiBaseURL)
            ?? stringValue(for: BundleKey.apiBaseURL)
            ?? "https://ops.stacio.cn"
        let rawProductID = developmentOverride("STACIO_PRODUCT_OPS_PRODUCT_ID")
            ?? stringValue(for: Key.productID)
            ?? stringValue(for: BundleKey.productID)
            ?? "stacio"
        let rawChannel = defaults.string(forKey: Key.updateChannel)
            ?? stringValue(for: Key.updateChannel)
            ?? stringValue(for: BundleKey.updateChannel)
        let rawStableAppcast = developmentOverride("STACIO_SPARKLE_STABLE_APPCAST_URL")
            ?? stringValue(for: Key.stableAppcastURL)
            ?? stringValue(for: BundleKey.stableAppcastURL)
            ?? "https://ops.stacio.cn/updates/stacio/stable/appcast.xml"
        let rawBetaAppcast = developmentOverride("STACIO_SPARKLE_BETA_APPCAST_URL")
            ?? stringValue(for: Key.betaAppcastURL)
            ?? stringValue(for: BundleKey.betaAppcastURL)
            ?? "https://ops.stacio.cn/updates/stacio/beta/appcast.xml"
        let betaEnabled = (defaults.object(forKey: Key.betaUpdatesEnabled) as? Bool)
            ?? boolValue(for: Key.betaUpdatesEnabled)
            ?? boolValue(for: BundleKey.betaUpdatesEnabled)
            ?? false

        return ProductOpsConfiguration(
            apiBaseURL: URL.stacioProductOpsURL(from: rawBaseURL),
            feedbackProductAPIKey: developmentOverride("STACIO_FEEDBACK_PRODUCT_API_KEY")
                ?? stringValue(for: Key.feedbackProductAPIKey)
                ?? stringValue(for: BundleKey.feedbackProductAPIKey)
                ?? "",
            productID: rawProductID,
            updateChannel: rawChannel.flatMap(ProductOpsReleaseChannel.init(rawValue:)) ?? .stable,
            betaUpdatesEnabled: betaEnabled,
            stableAppcastURL: URL.stacioProductOpsURL(from: rawStableAppcast),
            betaAppcastURL: URL.stacioProductOpsURL(from: rawBetaAppcast),
            sparklePublicEDKey: developmentOverride("STACIO_SPARKLE_PUBLIC_ED_KEY")
                ?? stringValue(for: Key.sparklePublicEDKey)
                ?? stringValue(for: BundleKey.sparklePublicEDKey)
                ?? "",
        )
    }

    public func save(_ configuration: ProductOpsConfiguration) {
        defaults.set(configuration.updateChannel.rawValue, forKey: Key.updateChannel)
        defaults.set(configuration.betaUpdatesEnabled, forKey: Key.betaUpdatesEnabled)
        defaults.removeObject(forKey: Key.apiBaseURL)
        defaults.removeObject(forKey: Key.productID)
        defaults.removeObject(forKey: Key.feedbackProductAPIKey)
        defaults.removeObject(forKey: Key.stableAppcastURL)
        defaults.removeObject(forKey: Key.betaAppcastURL)
        defaults.removeObject(forKey: Key.sparklePublicEDKey)
    }

    private func developmentOverride(_ key: String) -> String? {
        guard allowsDevelopmentOverrides else { return nil }
        return environment[key]
    }

    private func stringValue(for key: String) -> String? {
        bundleInfo[key] as? String
    }

    private func boolValue(for key: String) -> Bool? {
        if let value = bundleInfo[key] as? Bool {
            return value
        }
        if let value = bundleInfo[key] as? String {
            return boolValue(value)
        }
        return nil
    }

    private func boolValue(_ value: String?) -> Bool? {
        guard let value else { return nil }
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "true", "yes", "on":
            return true
        case "0", "false", "no", "off":
            return false
        default:
            return nil
        }
    }

    private func intValue(for key: String) -> Int? {
        if let value = bundleInfo[key] as? Int {
            return value
        }
        if let value = bundleInfo[key] as? NSNumber {
            return value.intValue
        }
        if let value = bundleInfo[key] as? String {
            return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }
}

private extension URL {
    static func stacioProductOpsURL(from value: String?) -> URL? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return nil }
        return URL(string: trimmed)
    }
}

public enum ProductOpsEndpointPolicy {
    public static func isAllowedAPIBaseURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              host.isEmpty == false
        else {
            return false
        }
        if scheme == "https" {
            return true
        }
        guard scheme == "http" else {
            return false
        }
        return host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    public static func validatedAPIBaseURL(_ url: URL?) throws -> URL {
        guard let url else {
            throw ProductOpsError.missingAPIBaseURL
        }
        guard isAllowedAPIBaseURL(url) else {
            throw ProductOpsError.invalidURL
        }
        return url
    }
}

public extension JSONEncoder {
    static var productOps: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

public extension JSONDecoder {
    static var productOps: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            guard let date = ProductOpsISO8601DateParser.date(from: value) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Invalid ISO-8601 date: \(value)"
                )
            }
            return date
        }
        return decoder
    }
}

private enum ProductOpsISO8601DateParser {
    static func date(from value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) {
            return date
        }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: value)
    }
}

public protocol ProductOpsHTTPClient: AnyObject {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public final class URLSessionProductOpsHTTPClient: ProductOpsHTTPClient {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProductOpsError.invalidURL
        }
        return (data, httpResponse)
    }
}

public struct ProductOpsRetryPolicy: Equatable {
    public var maxAttempts: Int
    public var delay: TimeInterval

    public init(maxAttempts: Int = 1, delay: TimeInterval = 0.25) {
        self.maxAttempts = max(1, maxAttempts)
        self.delay = max(0, delay)
    }

    public static func immediate(maxAttempts: Int) -> ProductOpsRetryPolicy {
        ProductOpsRetryPolicy(maxAttempts: maxAttempts, delay: 0)
    }

    public static let none = ProductOpsRetryPolicy(maxAttempts: 1, delay: 0)
}

public protocol FeedbackSubmitting: AnyObject {
    func submit(
        report: FeedbackReport,
        context: FeedbackDiagnosticContext,
        idempotencyKey: String
    ) async throws -> FeedbackSubmissionResult
}

public extension FeedbackSubmitting {
    func submit(
        report: FeedbackReport,
        context: FeedbackDiagnosticContext
    ) async throws -> FeedbackSubmissionResult {
        try await submit(
            report: report,
            context: context,
            idempotencyKey: UUID().uuidString
        )
    }
}

public final class AnonymousDeviceIdentifierStore {
    public static let shared = AnonymousDeviceIdentifierStore()
    public static let defaultsKey = "Stacio.ProductOps.anonymousDeviceID"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func deviceID() -> String {
        if let existing = defaults.string(forKey: Self.defaultsKey),
           existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            return existing
        }
        let generated = UUID().uuidString.lowercased()
        defaults.set(generated, forKey: Self.defaultsKey)
        return generated
    }
}

public enum FeedbackType: String, Codable, Equatable, CaseIterable {
    case bug
    case feature
    case question
    case crash
    case updateIssue = "update_issue"
    case licenseIssue = "license_issue"
    case other

    public var displayName: String {
        switch self {
        case .bug:
            return "Bug"
        case .feature:
            return "功能建议"
        case .question:
            return "使用问题"
        case .crash:
            return "崩溃"
        case .updateIssue:
            return "更新问题"
        case .licenseIssue:
            return "License 问题"
        case .other:
            return "其他"
        }
    }
}

public enum FeedbackReportValidationError: Equatable {
    case missingTitle
    case missingDescription
    case titleTooLong
    case descriptionTooLong
    case invalidContactEmail

    public var displayName: String {
        switch self {
        case .missingTitle:
            return "标题不能为空"
        case .missingDescription:
            return "详细描述不能为空"
        case .titleTooLong:
            return "标题不能超过 240 个字符"
        case .descriptionTooLong:
            return "详细描述不能超过 50000 个字符"
        case .invalidContactEmail:
            return "联系邮箱格式不正确"
        }
    }
}

public struct FeedbackReport: Equatable {
    public static let maximumTitleLength = 240
    public static let maximumDescriptionLength = 50_000

    public var title: String
    public var type: FeedbackType
    public var description: String
    public var contact: String?
    public var includeDiagnostics: Bool

    public init(
        title: String,
        type: FeedbackType,
        description: String,
        contact: String?,
        includeDiagnostics: Bool = false
    ) {
        self.title = title
        self.type = type
        self.description = description
        self.contact = contact
        self.includeDiagnostics = includeDiagnostics
    }

    public var normalizedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var normalizedDescription: String {
        description.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var normalizedContact: String? {
        let cleaned = contact?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return cleaned.isEmpty ? nil : cleaned
    }

    public var validationErrors: [FeedbackReportValidationError] {
        var errors: [FeedbackReportValidationError] = []
        if normalizedTitle.isEmpty {
            errors.append(.missingTitle)
        }
        if normalizedDescription.isEmpty {
            errors.append(.missingDescription)
        }
        if normalizedTitle.count > Self.maximumTitleLength {
            errors.append(.titleTooLong)
        }
        if normalizedDescription.count > Self.maximumDescriptionLength {
            errors.append(.descriptionTooLong)
        }
        if let contact = normalizedContact,
           Self.emailRegex.firstMatch(in: contact, range: NSRange(location: 0, length: (contact as NSString).length)) == nil {
            errors.append(.invalidContactEmail)
        }
        return errors
    }

    private static let emailRegex = try! NSRegularExpression(
        pattern: #"^[A-Z0-9._%+\-]+@[A-Z0-9.\-]+\.[A-Z]{2,}$"#,
        options: [.caseInsensitive]
    )
}

public protocol FeedbackIdempotencyKeyStoring: AnyObject {
    func key(for report: FeedbackReport, context: FeedbackDiagnosticContext) -> String
    func clearKey(
        for report: FeedbackReport,
        context: FeedbackDiagnosticContext,
        matching idempotencyKey: String
    )
}

public extension FeedbackIdempotencyKeyStoring {
    func key(for report: FeedbackReport) -> String {
        key(for: report, context: FeedbackDiagnosticContext(appVersion: "", build: "", osVersion: "", deviceID: ""))
    }

    func clearKey(for report: FeedbackReport, matching idempotencyKey: String) {
        clearKey(
            for: report,
            context: FeedbackDiagnosticContext(appVersion: "", build: "", osVersion: "", deviceID: ""),
            matching: idempotencyKey
        )
    }
}

public final class FeedbackIdempotencyKeyStore: FeedbackIdempotencyKeyStoring {
    public static let defaultsKey = "Stacio.ProductOps.feedbackIdempotency"

    private struct Record: Codable {
        var fingerprint: String
        var idempotencyKey: String
        var createdAt: Date
    }

    private let defaults: UserDefaults
    private let maxAge: TimeInterval
    private let now: () -> Date

    public init(
        defaults: UserDefaults = .standard,
        maxAge: TimeInterval = 7 * 24 * 60 * 60,
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.maxAge = max(0, maxAge)
        self.now = now
    }

    public func key(for report: FeedbackReport, context: FeedbackDiagnosticContext) -> String {
        let fingerprint = Self.fingerprint(for: report, context: context)
        let currentDate = now()
        if let existing = storedRecord(),
           existing.fingerprint == fingerprint {
            let age = currentDate.timeIntervalSince(existing.createdAt)
            if age >= 0, age <= maxAge {
                return existing.idempotencyKey
            }
        }

        let generated = UUID().uuidString
        let record = Record(
            fingerprint: fingerprint,
            idempotencyKey: generated,
            createdAt: currentDate
        )
        if let encoded = try? JSONEncoder.productOps.encode(record) {
            defaults.set(encoded, forKey: Self.defaultsKey)
        }
        return generated
    }

    public func clearKey(
        for report: FeedbackReport,
        context: FeedbackDiagnosticContext,
        matching idempotencyKey: String
    ) {
        guard let existing = storedRecord(),
              existing.fingerprint == Self.fingerprint(for: report, context: context),
              existing.idempotencyKey == idempotencyKey
        else {
            return
        }
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    private func storedRecord() -> Record? {
        guard let encoded = defaults.data(forKey: Self.defaultsKey) else {
            return nil
        }
        return try? JSONDecoder.productOps.decode(Record.self, from: encoded)
    }

    private static func fingerprint(for report: FeedbackReport, context: FeedbackDiagnosticContext) -> String {
        let diagnosticsFingerprint: String
        if report.includeDiagnostics {
            diagnosticsFingerprint = context.sanitizedDiagnostics
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: "\u{0}")
        } else {
            diagnosticsFingerprint = ""
        }
        let canonical = [
            report.type.rawValue,
            report.normalizedTitle,
            report.normalizedDescription,
            report.normalizedContact ?? "",
            report.includeDiagnostics ? "1" : "0",
            context.appVersion,
            context.build,
            context.osVersion,
            context.deviceID,
            diagnosticsFingerprint
        ].joined(separator: "\u{0}")
        return SHA256.hash(data: Data(canonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

public struct FeedbackDiagnosticContext: Codable, Equatable {
    public var appVersion: String
    public var build: String
    public var osVersion: String
    public var deviceID: String
    public var diagnostics: [String: String]

    public init(
        appVersion: String,
        build: String,
        osVersion: String,
        deviceID: String,
        diagnostics: [String: String] = [:]
    ) {
        self.appVersion = appVersion
        self.build = build
        self.osVersion = osVersion
        self.deviceID = deviceID
        self.diagnostics = diagnostics
    }

    public static func current(
        configuration: ProductOpsConfiguration,
        deviceIDStore: AnonymousDeviceIdentifierStore = .shared,
        bundle: Bundle = .main,
        processInfo: ProcessInfo = .processInfo,
        diagnosticTraceProvider: () -> FeedbackDiagnosticTrace = {
            FeedbackDiagnosticTraceStore.shared.snapshot()
        },
        diagnosticLogProvider: () throws -> FeedbackDiagnosticLogSnapshot = {
            FeedbackDiagnosticLogStore.shared.snapshot()
        }
    ) -> FeedbackDiagnosticContext {
        let appVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? StacioAppMetadata.displayVersion
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            ?? "dev"
        var diagnostics = [
            "productID": configuration.productID,
            "configuredUpdateChannel": configuration.effectiveUpdateChannel.rawValue,
            "betaUpdatesEnabled": configuration.betaUpdatesEnabled ? "true" : "false"
        ]
        let trace = diagnosticTraceProvider()
        if trace.events.isEmpty == false,
           let encodedTrace = trace.encodedJSONString() {
            diagnostics[FeedbackDiagnosticTraceStore.diagnosticsKey] = encodedTrace
        }
        if let diagnosticLog = try? diagnosticLogProvider(),
           diagnosticLog.events.isEmpty == false,
           let encodedLog = diagnosticLog.encodedJSONString() {
            diagnostics[FeedbackDiagnosticLogStore.diagnosticsKey] = encodedLog
        }
        return FeedbackDiagnosticContext(
            appVersion: appVersion,
            build: build,
            osVersion: processInfo.operatingSystemVersionString,
            deviceID: deviceIDStore.deviceID(),
            diagnostics: diagnostics
        )
    }

    public var sanitizedDiagnostics: [String: String] {
        ProductOpsDiagnosticSanitizer.sanitized(diagnostics)
    }

    public var visibleSummary: String {
        summaryLines(includeTraceEvents: true).joined(separator: "\n")
    }

    public var compactVisibleSummary: String {
        summaryLines(includeTraceEvents: false).joined(separator: "\n")
    }

    private func summaryLines(includeTraceEvents: Bool) -> [String] {
        var lines = [
            "App 版本：\(appVersion)",
            "Build：\(build)",
            "macOS：\(osVersion)",
            "匿名设备标识：\(deviceID)"
        ]
        var diagnostics = sanitizedDiagnostics
        let trace = diagnostics
            .removeValue(forKey: FeedbackDiagnosticTraceStore.diagnosticsKey)
            .flatMap { FeedbackDiagnosticTrace.validatedTrace(from: $0) }
        let diagnosticLog = diagnostics
            .removeValue(forKey: FeedbackDiagnosticLogStore.diagnosticsKey)
            .flatMap { FeedbackDiagnosticLogSnapshot.validatedSnapshot(from: $0) }
        if diagnostics.isEmpty == false {
            let diagnosticsLine = diagnostics
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: "；")
            lines.append("诊断上下文：\(diagnosticsLine)")
        }
        if let trace {
            lines.append("安全导入诊断轨迹：\(trace.events.count) 条")
            if includeTraceEvents {
                let formatter = ISO8601DateFormatter()
                lines.append(contentsOf: trace.events.enumerated().map { index, event in
                    let vendor = event.vendor ?? "未识别"
                    let errorCode = event.errorCode ?? "无"
                    let routes = event.routeHashes.isEmpty ? "无" : event.routeHashes.joined(separator: ",")
                    return "\(index + 1). 时间=\(formatter.string(from: event.timestamp))；阶段=\(event.stage.rawValue)；来源=\(event.sourceType.rawValue)；厂商=\(vendor)；会话=\(event.sessionCount)；冲突=\(event.conflictCount)；结果=\(event.result.rawValue)；错误码=\(errorCode)；路由哈希=\(routes)；目标元数据=\(event.hasTargetMetadata ? "有" : "无")"
                })
            }
        }
        if let diagnosticLog {
            let environment = diagnosticLog.environment
            lines.append(
                "近期安全诊断日志：\(diagnosticLog.events.count) 条；App \(environment.appVersion) (\(environment.build))；\(environment.osVersion)；\(environment.architecture)"
            )
            if includeTraceEvents {
                let formatter = ISO8601DateFormatter()
                lines.append(contentsOf: diagnosticLog.events.enumerated().map { index, event in
                    let errorCategory = event.errorCategory?.rawValue ?? "无"
                    let resources = event.resourceHashes.isEmpty ? "无" : event.resourceHashes.joined(separator: ",")
                    return "\(index + 1). 时间=\(formatter.string(from: event.timestamp))；级别=\(event.level.rawValue)；模块=\(event.subsystem.rawValue)；事件码=\(event.eventCode.rawValue)；阶段=\(event.stage.rawValue)；结果=\(event.result.rawValue)；错误类别=\(errorCategory)；资源哈希=\(resources)"
                })
            }
        }
        lines.append(Self.privacySummary)
        return lines
    }

    public static let privacySummary = "不会包含密码、Token、完整 License Key、IP、主机名、账号、路径、命令、终端内容、文件内容、SSH 配置、导入源文件内容或用户文件。"
}

public enum ProductOpsDiagnosticSanitizer {
    private static let allowedKeys: Set<String> = [
        "productID",
        "configuredUpdateChannel",
        "betaUpdatesEnabled",
        "activeWindowCount",
        FeedbackDiagnosticTraceStore.diagnosticsKey,
        FeedbackDiagnosticLogStore.diagnosticsKey
    ]

    public static func sanitized(_ diagnostics: [String: String]) -> [String: String] {
        diagnostics.reduce(into: [:]) { partial, pair in
            guard allowedKeys.contains(pair.key) else { return }
            if pair.key == FeedbackDiagnosticTraceStore.diagnosticsKey {
                guard let trace = FeedbackDiagnosticTrace.validatedJSONString(pair.value) else { return }
                partial[pair.key] = trace
                return
            }
            if pair.key == FeedbackDiagnosticLogStore.diagnosticsKey {
                guard let log = FeedbackDiagnosticLogSnapshot.validatedJSONString(pair.value) else { return }
                partial[pair.key] = log
                return
            }
            let value = redactSensitiveValue(pair.value)
            guard value.isEmpty == false,
                  isAllowedValue(value, forKey: pair.key)
            else { return }
            partial[pair.key] = value
        }
    }

    public static func redactSensitiveValue(_ value: String) -> String {
        let trimmed = String(value.prefix(1_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { return "" }
        let fullySensitivePatterns = [
            #"(?i)^basic\s+[A-Za-z0-9+/=]+$"#,
            #"(?i)^bearer\s+\S+$"#,
            #"^eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+$"#,
            #"(?i)^(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})$"#,
            #"(?s)^-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----.*$"#,
            #"\bSTACIO-[A-Z0-9\-]{8,}\b"#
        ]
        guard fullySensitivePatterns.contains(where: {
            trimmed.range(of: $0, options: [.regularExpression]) != nil
        }) == false else {
            return ""
        }

        var redacted = value
        let patterns = [
            #"(?i)(password|passwd|token|api[_-]?key|authorization|license[_ -]?key)\s*[:=]\s*\S+"#,
            #"(?i)bearer\s+[A-Za-z0-9._\-]+"#
        ]
        for pattern in patterns {
            redacted = redacted.replacingOccurrences(
                of: pattern,
                with: "$1=[redacted]",
                options: [.regularExpression]
            )
        }
        return String(redacted.prefix(1_000)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isAllowedValue(_ value: String, forKey key: String) -> Bool {
        switch key {
        case "productID":
            return value.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: [.regularExpression]) != nil
        case "configuredUpdateChannel":
            return ProductOpsReleaseChannel(rawValue: value.lowercased()) != nil
        case "betaUpdatesEnabled":
            return value == "true" || value == "false"
        case "activeWindowCount":
            return Int(value).map { $0 >= 0 && $0 <= 10_000 } ?? false
        default:
            return false
        }
    }
}

public struct FeedbackPayload: Codable, Equatable {
    public var productID: String
    public var title: String
    public var type: FeedbackType
    public var description: String
    public var contact: String?
    public var appVersion: String
    public var build: String
    public var osVersion: String
    public var deviceID: String
    public var diagnostics: [String: String]?
    public var privacySummary: String

    enum CodingKeys: String, CodingKey {
        case productID = "productId"
        case title
        case type
        case description
        case contact = "contactEmail"
        case appVersion
        case build = "buildNumber"
        case osVersion
        case deviceID = "anonymousDeviceId"
        case diagnostics = "diagnosticsSummary"
        case privacySummary
    }
}

public struct FeedbackSubmissionResult: Codable, Equatable {
    public var id: String?
    public var message: String?

    public init(id: String? = nil, message: String? = nil) {
        self.id = id
        self.message = message
    }
}

private struct FeedbackSubmissionEnvelope: Decodable {
    var ok: Bool
    var data: FeedbackSubmissionEnvelopeData?
    var message: String?
    var error: ProductOpsServerErrorValue?
}

private struct FeedbackSubmissionEnvelopeData: Decodable {
    var id: String?
}

public final class FeedbackSubmissionService {
    private let configuration: ProductOpsConfiguration
    private let httpClient: ProductOpsHTTPClient
    private let retryPolicy: ProductOpsRetryPolicy

    public init(
        configuration: ProductOpsConfiguration,
        httpClient: ProductOpsHTTPClient = URLSessionProductOpsHTTPClient(),
        retryPolicy: ProductOpsRetryPolicy = ProductOpsRetryPolicy(maxAttempts: 3)
    ) {
        self.configuration = configuration
        self.httpClient = httpClient
        self.retryPolicy = retryPolicy
    }

    public static func payload(
        report: FeedbackReport,
        context: FeedbackDiagnosticContext,
        configuration: ProductOpsConfiguration
    ) throws -> FeedbackPayload {
        guard report.validationErrors.isEmpty else {
            throw ProductOpsError.invalidFeedbackReport(report.validationErrors)
        }
        return FeedbackPayload(
            productID: configuration.productID,
            title: report.normalizedTitle,
            type: report.type,
            description: report.normalizedDescription,
            contact: report.normalizedContact,
            appVersion: context.appVersion,
            build: context.build,
            osVersion: context.osVersion,
            deviceID: context.deviceID,
            diagnostics: report.includeDiagnostics ? context.sanitizedDiagnostics : nil,
            privacySummary: FeedbackDiagnosticContext.privacySummary
        )
    }

    public static func makeRequest(
        report: FeedbackReport,
        context: FeedbackDiagnosticContext,
        configuration: ProductOpsConfiguration,
        idempotencyKey: String = UUID().uuidString
    ) throws -> URLRequest {
        let baseURL = try ProductOpsEndpointPolicy.validatedAPIBaseURL(configuration.apiBaseURL)
        guard configuration.feedbackProductAPIKey.isEmpty == false else {
            throw ProductOpsError.missingFeedbackProductAPIKey
        }
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("v1")
            .appendingPathComponent("public")
            .appendingPathComponent("products")
            .appendingPathComponent(configuration.productID)
            .appendingPathComponent("feedback")
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(configuration.feedbackProductAPIKey, forHTTPHeaderField: "x-product-api-key")
        request.setValue(idempotencyKey, forHTTPHeaderField: "X-Idempotency-Key")
        request.httpBody = try JSONEncoder.productOps.encode(payload(
            report: report,
            context: context,
            configuration: configuration
        ))
        return request
    }

    public func submit(
        report: FeedbackReport,
        context: FeedbackDiagnosticContext
    ) async throws -> FeedbackSubmissionResult {
        try await submit(report: report, context: context, idempotencyKey: UUID().uuidString)
    }

    public func submit(
        report: FeedbackReport,
        context: FeedbackDiagnosticContext,
        idempotencyKey: String
    ) async throws -> FeedbackSubmissionResult {
        let request = try Self.makeRequest(
            report: report,
            context: context,
            configuration: configuration,
            idempotencyKey: idempotencyKey
        )
        var lastError: Error?
        for attempt in 1...retryPolicy.maxAttempts {
            do {
                let (data, response) = try await httpClient.data(for: request)
                guard (200..<300).contains(response.statusCode) else {
                    throw ProductOpsError.responseError(data: data, response: response)
                }
                if data.isEmpty {
                    return FeedbackSubmissionResult(message: "ok")
                }
                let requestID = response.value(forHTTPHeaderField: "X-Request-ID")
                    ?? response.value(forHTTPHeaderField: "x-request-id")
                if let envelope = try? JSONDecoder.productOps.decode(FeedbackSubmissionEnvelope.self, from: data) {
                    guard envelope.ok else {
                        throw ProductOpsError.client(
                            message: envelope.message ?? envelope.error?.message ?? "反馈未被服务接受。",
                            requestID: requestID
                        )
                    }
                    return FeedbackSubmissionResult(id: envelope.data?.id, message: envelope.message)
                }
                if let result = try? JSONDecoder.productOps.decode(FeedbackSubmissionResult.self, from: data),
                   result.id?.isEmpty == false || result.message?.isEmpty == false {
                    return result
                }
                throw ProductOpsError.client(message: "反馈服务返回了无法识别的响应。", requestID: requestID)
            } catch {
                lastError = error
                let classified = ProductOpsError.classify(error)
                guard attempt < retryPolicy.maxAttempts, classified.isRetryable else {
                    throw classified
                }
                if retryPolicy.delay > 0 {
                    try await Task.sleep(nanoseconds: UInt64(retryPolicy.delay * 1_000_000_000))
                }
            }
        }
        throw ProductOpsError.classify(lastError ?? URLError(.unknown))
    }
}

extension FeedbackSubmissionService: FeedbackSubmitting {}

private extension ProductOpsError {
    var isRetryable: Bool {
        switch self {
        case .offline, .timeout, .server:
            return true
        case .backend(_, _, _, let statusCode) where (500..<600).contains(statusCode):
            return true
        default:
            return false
        }
    }
}

public struct UpdateInfo: Codable, Equatable {
    public var version: String
    public var build: String
    public var channel: ProductOpsReleaseChannel
    public var releaseNotes: String
    public var artifactURL: URL?
    public var publishedAt: Date?
    public var minSupportedVersion: String?
    public var packageSize: Int64?

    public init(
        version: String,
        build: String,
        channel: ProductOpsReleaseChannel,
        releaseNotes: String,
        artifactURL: URL?,
        publishedAt: Date?,
        minSupportedVersion: String?,
        packageSize: Int64? = nil
    ) {
        self.version = version
        self.build = build
        self.channel = channel
        self.releaseNotes = releaseNotes
        self.artifactURL = artifactURL
        self.publishedAt = publishedAt
        self.minSupportedVersion = minSupportedVersion
        self.packageSize = packageSize
    }
}

public enum UpdateCheckStatus: Equatable {
    case upToDate
    case updateAvailable(UpdateInfo)
    case appcastUnavailable(String)
    case noVersionInAppcast
    case signatureFailure(String)
    case downloadFailure(String)
}

public protocol UpdateChecking: AnyObject {
    func checkForUpdates() async throws -> UpdateCheckStatus
}

public enum UpdateVersionComparator {
    public static func isUpdate(
        _ update: UpdateInfo,
        newerThanVersion currentVersion: String,
        build currentBuild: String
    ) -> Bool {
        let versionComparison = compareVersions(update.version, currentVersion)
        if versionComparison != .orderedSame {
            return versionComparison == .orderedDescending
        }
        return compareBuilds(update.build, currentBuild) == .orderedDescending
    }

    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsVersion = parsedVersion(lhs)
        let rhsVersion = parsedVersion(rhs)
        let count = max(lhsVersion.numericParts.count, rhsVersion.numericParts.count)
        for index in 0..<count {
            let lhsValue = index < lhsVersion.numericParts.count ? lhsVersion.numericParts[index] : 0
            let rhsValue = index < rhsVersion.numericParts.count ? rhsVersion.numericParts[index] : 0
            if lhsValue < rhsValue {
                return .orderedAscending
            }
            if lhsValue > rhsValue {
                return .orderedDescending
            }
        }
        return comparePrerelease(lhsVersion.prereleaseParts, rhsVersion.prereleaseParts)
    }

    private static func compareBuilds(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if let lhsInt = Int(lhs), let rhsInt = Int(rhs) {
            if lhsInt < rhsInt {
                return .orderedAscending
            }
            if lhsInt > rhsInt {
                return .orderedDescending
            }
            return .orderedSame
        }
        return lhs.localizedStandardCompare(rhs)
    }

    private static func parsedVersion(_ value: String) -> ParsedVersion {
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "Stacio-", with: "", options: [.anchored, .caseInsensitive])
            .replacingOccurrences(of: "v", with: "", options: [.anchored, .caseInsensitive])
        let components = normalized.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numericParts = String(components.first ?? "")
            .split(separator: ".")
            .map { part in
                let digits = part.prefix { $0.isNumber }
                return Int(digits) ?? 0
            }
        let prereleaseParts = components.count > 1
            ? components[1].split(separator: ".").map(String.init)
            : []
        return ParsedVersion(numericParts: numericParts, prereleaseParts: prereleaseParts)
    }

    private static func comparePrerelease(_ lhs: [String], _ rhs: [String]) -> ComparisonResult {
        if lhs.isEmpty, rhs.isEmpty {
            return .orderedSame
        }
        if lhs.isEmpty {
            return .orderedDescending
        }
        if rhs.isEmpty {
            return .orderedAscending
        }
        let count = max(lhs.count, rhs.count)
        for index in 0..<count {
            guard index < lhs.count else { return .orderedAscending }
            guard index < rhs.count else { return .orderedDescending }
            let lhsPart = lhs[index]
            let rhsPart = rhs[index]
            if let lhsNumber = Int(lhsPart), let rhsNumber = Int(rhsPart) {
                if lhsNumber < rhsNumber { return .orderedAscending }
                if lhsNumber > rhsNumber { return .orderedDescending }
                continue
            }
            if Int(lhsPart) != nil { return .orderedAscending }
            if Int(rhsPart) != nil { return .orderedDescending }
            let comparison = lhsPart.caseInsensitiveCompare(rhsPart)
            if comparison != .orderedSame {
                return comparison
            }
        }
        return .orderedSame
    }

    private struct ParsedVersion {
        var numericParts: [Int]
        var prereleaseParts: [String]
    }
}

public struct SparkleUpdateConfiguration: Equatable {
    public static let scheduledCheckInterval: TimeInterval = 24 * 60 * 60

    public var feedURL: URL?
    public var publicEDKey: String
    public var automaticallyChecksForUpdates: Bool
    public var scheduledCheckInterval: TimeInterval
    public var automaticallyDownloadsUpdates: Bool

    public init(configuration: ProductOpsConfiguration) {
        self.feedURL = configuration.effectiveAppcastURL
        self.publicEDKey = configuration.sparklePublicEDKey
        self.automaticallyChecksForUpdates = true
        self.scheduledCheckInterval = Self.scheduledCheckInterval
        self.automaticallyDownloadsUpdates = false
    }
}

public final class UpdateCheckService {
    private let configuration: ProductOpsConfiguration
    private let currentVersion: String
    private let currentBuild: String
    private let httpClient: ProductOpsHTTPClient

    public init(
        configuration: ProductOpsConfiguration,
        currentVersion: String,
        currentBuild: String,
        httpClient: ProductOpsHTTPClient = URLSessionProductOpsHTTPClient()
    ) {
        self.configuration = configuration
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.httpClient = httpClient
    }

    public convenience init(
        configuration: ProductOpsConfiguration,
        bundle: Bundle = .main,
        httpClient: ProductOpsHTTPClient = URLSessionProductOpsHTTPClient()
    ) {
        self.init(
            configuration: configuration,
            currentVersion: bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                ?? StacioAppMetadata.displayVersion,
            currentBuild: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev",
            httpClient: httpClient
        )
    }

    public func checkForUpdates() async throws -> UpdateCheckStatus {
        let request = try makeRequest()
        let (data, response) = try await httpClient.data(for: request)
        guard (200..<300).contains(response.statusCode) else {
            throw ProductOpsError.responseError(data: data, response: response)
        }
        guard data.isEmpty == false else {
            return .noVersionInAppcast
        }
        let update = try JSONDecoder.productOps.decode(UpdateInfo.self, from: data)
        if UpdateVersionComparator.isUpdate(
            update,
            newerThanVersion: currentVersion,
            build: currentBuild
        ) {
            return .updateAvailable(update)
        }
        return .upToDate
    }

    public func makeRequest() throws -> URLRequest {
        let baseURL = try ProductOpsEndpointPolicy.validatedAPIBaseURL(configuration.apiBaseURL)
        let url = baseURL
            .appendingPathComponent("api")
            .appendingPathComponent("v1")
            .appendingPathComponent("public")
            .appendingPathComponent("products")
            .appendingPathComponent(configuration.productID)
            .appendingPathComponent("updates")
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw ProductOpsError.invalidURL
        }
        components.queryItems = [
            URLQueryItem(name: "channel", value: configuration.effectiveUpdateChannel.rawValue),
            URLQueryItem(name: "version", value: currentVersion),
            URLQueryItem(name: "build", value: currentBuild)
        ]
        guard let requestURL = components.url else {
            throw ProductOpsError.invalidURL
        }
        var request = URLRequest(url: requestURL, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

extension UpdateCheckService: UpdateChecking {}

@MainActor
public protocol ProductOpsURLOpening: AnyObject {
    func open(_ url: URL)
}

@MainActor
public final class WorkspaceProductOpsURLOpener: ProductOpsURLOpening {
    public init() {}

    public func open(_ url: URL) {
        NSWorkspace.shared.open(url)
    }
}

