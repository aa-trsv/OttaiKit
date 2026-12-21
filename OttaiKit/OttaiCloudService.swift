import Foundation

/// The cloud region for an Ottai / Syai account: which server and which sign-in flow.
public enum OttaiRegion: String, CaseIterable, Identifiable {
    case china = "China"
    case global = "Global"
    case syai = "Syai"

    public var id: String { rawValue }

    var apiBase: String {
        switch self {
        case .china: return OttaiConstants.apiBase
        case .global: return OttaiConstants.apiBaseGlobal
        case .syai: return OttaiConstants.apiBaseSyai
        }
    }

    var webBase: String? {
        switch self {
        case .china: return nil
        case .global: return OttaiConstants.webBaseOttai
        case .syai: return OttaiConstants.webBaseSyai
        }
    }

    /// China accounts sign in with phone + SMS code, the others with email + password.
    public var usesSms: Bool { self == .china }

    static func from(apiBase: String) -> OttaiRegion {
        OttaiRegion.allCases.first { $0.apiBase == OttaiRegistry.normalizeApiBase(apiBase) } ?? .syai
    }
}

/// A sensor found on the signed-in Ottai / Syai account.
public struct OttaiAccountSensorInfo: Equatable, Identifiable {
    public var id: String { mac }
    public let mac: String
    public let serialNumber: String
    public let firmware: String
    public let boundToAccount: Bool
    public let activatedAt: Date?
}

/// The result of getting the sensor's Bluetooth keys ("materials") from the cloud.
public enum OttaiMaterialsResult: Equatable {
    /// Keys fetched and saved — the sensor can be connected over Bluetooth.
    case saved
    /// Brand-new sensor: the keys arrive with the bind after the server-assisted activation.
    case readyForServerActivation
    case failed(reason: String)
}

public enum OttaiCloudService {
    // MARK: - region

    public static var region: OttaiRegion {
        get { OttaiRegion.from(apiBase: OttaiRegistry.loadApiBase()) }
        set { OttaiRegistry.saveApiBase(newValue.apiBase) }
    }

    // MARK: - sign-in

    public static var isSignedIn: Bool { OttaiCloudClient.isSignedIn }

    /// The account name (email/phone) of the current session, empty when signed out.
    public static var accountLogin: String { OttaiRegistry.loadAccountLogin() }

    public static var lastError: String { OttaiCloudClient.lastError }

    /// China only: sends the SMS code. Returns the request id for `smsLogin`.
    public static func requestSmsCode(phone: String) -> Result<String, Error> {
        if let requestId = OttaiCloudClient.requestSmsCode(phone: phone) {
            return .success(requestId)
        }
        return .failure(OttaiServiceError(
            text: OttaiCloudClient.lastError
                .isEmpty ? "Could not send the SMS code." : OttaiCloudClient.lastError
        ))
    }

    /// China only: signs in with the SMS code.
    public static func smsLogin(phone: String, code: String, requestId: String) -> Result<Void, Error> {
        if OttaiCloudClient.smsLogin(phone: phone, code: code, requestId: requestId)?.ok == true {
            OttaiRegistry.saveAccountLogin(phone)
            return .success(())
        }
        return .failure(OttaiServiceError(
            text: OttaiCloudClient.lastError.isEmpty ? "Sign-in failed." : OttaiCloudClient
                .lastError
        ))
    }

    /// Global / Syai: signs in with email and password.
    public static func mailLogin(email: String, password: String) -> Result<Void, Error> {
        guard let webBase = region.webBase else {
            return .failure(OttaiServiceError(text: "Email sign-in is not used for the China region."))
        }
        if webBase != OttaiConstants.webBaseOttai { OttaiRegistry.saveAccountLogin(email) }
        if OttaiCloudClient.mailLogin(email: email, password: password, webBase: webBase)?.ok == true {
            if webBase == OttaiConstants.webBaseOttai { OttaiRegistry.saveAccountLogin(email) }
            return .success(())
        }
        // The Global server answers a nonexistent account (or a wrong password) with the
        // misleading business code User_InvalidParams. Say what it really means.
        if webBase == OttaiConstants.webBaseOttai, OttaiCloudClient.lastError.contains("User_InvalidParams") {
            return .failure(OttaiServiceError(
                text: "The Global server does not accept this account (User_InvalidParams). " +
                    "Check the email and password, and make sure the region matches the app " +
                    "the account was created in: Syai Tag → Syai, Ottai Global → Global."
            ))
        }
        return .failure(OttaiServiceError(
            text: OttaiCloudClient.lastError.isEmpty ? "Sign-in failed." : OttaiCloudClient
                .lastError
        ))
    }

    public static func logout() {
        OttaiCloudClient.logout()
    }

    // MARK: - sensor id

    /// True when the value looks like an Ottai cloud id (12 hex characters).
    public static func isValidCloudId(_ value: String) -> Bool {
        OttaiConstants.looksLikeMac(value)
    }

    public static func canonicalCloudId(_ value: String) -> String {
        OttaiConstants.canonicalSensorId(value)
    }

    /// Accept the printed ID or the serial field of a GS1 box label.
    public static func sensorIdFromBox(_ value: String) -> String? {
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if isValidCloudId(label) { return canonicalCloudId(label) }
        // GS1 AI 01 is the product GTIN. AI 21 identifies the individual sensor.
        let pattern = #"(?:^|\x1D|(?:^|\]d2|\]Q3)01[0-9]{14})21([A-Fa-f0-9]{12})(?=$|\x1D)|\(21\)([A-Fa-f0-9]{12})(?=$|\(|\x1D)"#
        guard let range = label.range(of: pattern, options: .regularExpression) else { return nil }
        return String(label[range].suffix(12)).uppercased()
    }

    /// A box may also show product codes, or the same serial in several formats.
    public enum BoxScan: Equatable {
        case searching
        case unrecognized
        case multiple
        case sensor(String)

        public init(labels: [String]) {
            let ids = Set(labels.compactMap(OttaiCloudService.sensorIdFromBox))
            if ids.count > 1 { self = .multiple }
            else if let id = ids.first { self = .sensor(id) }
            else { self = labels.isEmpty ? .searching : .unrecognized }
        }
    }

    public struct PreviousBinding {
        public let previousId: String
        public let newId: String
        fileprivate let context: OttaiAccountContext

        public func release() -> Result<Void, Error> {
            let result = OttaiCloudClient.perform {
                OttaiCloudClient.releasePreviousGlobalBinding(oldMac: previousId, newMac: newId, requestedContext: context)
            }
            switch result.value {
            case .released, .alreadyUnbound: return .success(())
            default: return .failure(OttaiServiceError(text: result.errorText.isEmpty
                ? "Could not confirm the previous sensor was unlinked. Check the account again." : result.errorText))
            }
        }
    }

    public enum NewSensorCheck {
        case ready
        case previousBinding(PreviousBinding)
        case failed(String)
    }

    public static func checkNewGlobalSensor(_ id: String) -> NewSensorCheck {
        let context = OttaiRegistry.accountContext()
        guard context.apiBase == OttaiConstants.apiBaseGlobal, isSignedIn, isValidCloudId(id) else {
            return .failed("Select Global, sign in and enter the sensor ID from its box.")
        }
        let result = OttaiCloudClient.perform {
            OttaiCloudClient.checkActivationBootstrap(mac: id, requestedContext: context)
        }
        if result.value { return .ready }
        if result.failure?.code.caseInsensitiveCompare(OttaiCloudClient.bizAlreadyBinding) == .orderedSame,
           case let .bound(previous) = OttaiCloudClient.currentGlobalBinding(requestedContext: context),
           previous != canonicalCloudId(id) {
            return .previousBinding(PreviousBinding(previousId: previous, newId: canonicalCloudId(id), context: context))
        }
        return .failed(result.errorText.isEmpty ? "Could not verify this new sensor." : result.errorText)
    }

    // MARK: - materials (Bluetooth keys)

    /// True when the Bluetooth keys for this sensor are already saved locally.
    public static func hasMaterials(cloudId: String) -> Bool {
        let canonical = OttaiConstants.canonicalSensorId(cloudId)
        guard !canonical.isEmpty else { return false }
        return OttaiCloudClient.materialsAreComplete(OttaiRegistry.loadMaterials(sensorId: canonical))
    }

    /// Brand-new sensor checked, waiting for the activation + bind that bring the keys.
    public static func isReadyForServerActivation(cloudId: String) -> Bool {
        OttaiRegistry.isV3CredentialBootstrapPending(OttaiConstants.canonicalSensorId(cloudId))
    }

    /// After activation: the bind that delivers the keys is still pending.
    public static func hasPendingBind(cloudId: String) -> Bool {
        OttaiRegistry.loadPendingBind(OttaiConstants.canonicalSensorId(cloudId)) > 0
    }

    /// After sign-in, get the keys for the sensor and save them. Not on the main thread.
    public static func fetchMaterials(cloudId: String) -> OttaiMaterialsResult {
        switch OttaiCloudClient.fetchAndSaveMaterials(cloudId: cloudId) {
        case .saved: return .saved
        case .readyForServerActivation: return .readyForServerActivation
        case .failed:
            return .failed(
                reason: OttaiCloudClient.lastError.isEmpty
                    ? "No materials for this Cloud ID on this account."
                    : OttaiCloudClient.lastError
            )
        }
    }

    // MARK: - account sensors

    public static func accountSensors() -> Result<[OttaiAccountSensorInfo], Error> {
        OttaiCloudClient.accountSensors().map { snapshot in
            snapshot.sensors.map {
                OttaiAccountSensorInfo(
                    mac: $0.mac,
                    serialNumber: $0.serialNumber,
                    firmware: $0.firmware,
                    boundToAccount: $0.boundToAccount,
                    activatedAt: $0.activatedAt
                )
            }
        }
    }
}

public struct OttaiServiceError: LocalizedError {
    public let text: String
    public var errorDescription: String? { text }
}
