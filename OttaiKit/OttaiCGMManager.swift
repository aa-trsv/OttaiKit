import CoreBluetooth
import Foundation
import HealthKit
import LoopKit
import os.log

public final class OttaiCGMManager: CGMManager {
    // MARK: - Pluggable / CGMManager identity

    public static let pluginIdentifier = "OttaiCGMManager"

    public static let localizedTitle = NSLocalizedString("Ottai / Syai", comment: "Title for the Ottai CGMManager option")

    public var localizedTitle: String {
        OttaiCGMManager.localizedTitle
    }

    public var appURL: URL? { nil }

    public func initializationComplete(for _: [Pluggable]) {}

    // MARK: - CGMManager

    public let delegate = WeakSynchronizedDelegate<CGMManagerDelegate>()

    public var delegateQueue: DispatchQueue! {
        get { delegate.queue }
        set { delegate.queue = newValue }
    }

    public var cgmManagerDelegate: CGMManagerDelegate? {
        get { delegate.delegate }
        set { delegate.delegate = newValue }
    }

    /// The BLE link keeps the app alive, like the other direct CGM drivers.
    public let providesBLEHeartbeat = true

    public var managedDataInterval: TimeInterval? { nil }

    /// iAPS gates its own Nightscout glucose upload on this flag: DeviceDataManager passes it to
    /// AppCoordinator, and NightscoutManager drops every reading while it is false. The only
    /// control the user needs is the Upload switch on the Nightscout screen, so this stays on,
    /// the same way the Libre driver defaults its own mmSyncToNs to true.
    public let shouldSyncToRemoteService = true

    public static var healthKitStorageDelay: TimeInterval { 0 }

    public var cgmManagerStatus: CGMManagerStatus {
        CGMManagerStatus(hasValidSensorSession: hasValidSensorSession, lastCommunicationDate: lastReadingDate, device: device)
    }

    public var glucoseDisplay: GlucoseDisplayable? {
        stateQueue.sync {
            guard latestReadingValue != nil else { return nil }
            return OttaiGlucoseDisplayable(isStateValid: !sensorEnded, trendType: latestTrend, isLocal: true)
        }
    }

    public var isOnboarded: Bool { sensorId != nil }

    public func fetchNewDataIfNeeded(_ completion: @escaping (CGMReadingResult) -> Void) {
        // Push model: readings arrive over BLE notifications. Nothing to poll.
        delegateQueue.async { completion(.noData) }
    }

    // MARK: - state (persisted via rawState)

    private enum StateKey {
        static let sensorId = "sensorId"
        static let deviceAddress = "deviceAddress"
        static let deviceName = "deviceName"
        static let sessionStart = "sessionStart"
    }

    /// The 12-hex cloud id of the sensor. nil until onboarding picks a sensor.
    public private(set) var sensorId: String?

    /// CoreBluetooth identifier of the connected sensor (not the cloud id).
    public private(set) var deviceAddress: String?

    public private(set) var deviceName: String?

    /// Activation time of the running sensor session, as confirmed by the driver.
    public private(set) var sessionStartDate: Date?

    private var latestReadingValue: OttaiGlucoseReading?

    private var latestTrend: GlucoseTrend?

    /// Readings accepted this run, newest first, for trend calculation (about 15 minutes).
    private var recentReadings: [OttaiGlucoseReading] = []

    /// commandStatus >= 4 means the sensor has ended and will never stream again.
    private var sensorEnded = false

    private var hasValidSensorSession: Bool {
        sensorId != nil && sessionStartDate != nil && !sensorEnded
    }

    private var device: HKDevice? {
        guard let sensorId = sensorId else { return nil }
        return HKDevice(
            name: "Ottai",
            manufacturer: "Ottai",
            model: "Ottai CGM",
            hardwareVersion: nil,
            firmwareVersion: nil,
            softwareVersion: nil,
            localIdentifier: sensorId,
            udiDeviceIdentifier: nil
        )
    }

    // MARK: - transmitter

    private var transmitter: OttaiTransmitter?

    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: "OttaiCGMManager")

    /// mg/dL. Built the long way because LoopKit has an internal `HKUnit.milligramsPerDeciliter`
    /// extension that shadows HealthKit's accessor in this module.
    private let milligramsPerDeciliterUnit = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))

    /// State touches happen on this queue; delegate calls go to delegateQueue.
    private let stateQueue = DispatchQueue(label: "ru.artpancreas.OttaiKit.manager", qos: .userInitiated)

    private var onStateChange: (() -> Void)?

    // MARK: - init

    public init() {
        delegate.queue = DispatchQueue(label: "ru.artpancreas.OttaiKit.delegate", qos: .unspecified)
    }

    public required convenience init?(rawState: RawStateValue) {
        self.init()
        guard let sensorId = rawState[StateKey.sensorId] as? String else {
            // No sensor selected yet — a fresh, not-onboarded manager.
            return
        }
        self.sensorId = sensorId
        deviceAddress = rawState[StateKey.deviceAddress] as? String
        deviceName = rawState[StateKey.deviceName] as? String
        sessionStartDate = rawState[StateKey.sessionStart] as? Date
        startTransmitter()
    }

    public var rawState: RawStateValue {
        stateQueue.sync {
            var raw: RawStateValue = [:]
            raw[StateKey.sensorId] = sensorId
            raw[StateKey.deviceAddress] = deviceAddress
            raw[StateKey.deviceName] = deviceName
            raw[StateKey.sessionStart] = sessionStartDate
            return raw
        }
    }

    // MARK: - connection control (used by the setup / settings UI)

    /// True while CoreBluetooth holds the link to the sensor.
    public private(set) var isConnected = false

    /// Current CoreBluetooth power state, for the setup UI.
    public private(set) var bluetoothState: CBManagerState = .unknown

    /// Starts (or restarts) the transmitter for the given sensor id and connects to the sensor.
    /// Called by the setup flow once the sensor is known, and by init(rawState:) on app start.
    public func startSensorConnection(sensorId: String) {
        stateQueue.sync {
            if self.sensorId != sensorId {
                self.sensorId = sensorId
                deviceAddress = nil
                deviceName = nil
            }
            startTransmitter()
        }
        notifyStateSaved()
        notifyStatusObservers()
    }

    /// Like `startSensorConnection(sensorId:)`, but connects to the exact peripheral picked
    /// in the onboarding scan instead of rediscovering by advertisement.
    public func startSensorConnection(sensorId: String, deviceAddress: String?, deviceName: String?) {
        stateQueue.sync {
            if self.sensorId != sensorId {
                self.sensorId = sensorId
                self.deviceAddress = deviceAddress
                self.deviceName = deviceName
            } else {
                if let deviceAddress { self.deviceAddress = deviceAddress }
                if let deviceName { self.deviceName = deviceName }
            }
            startTransmitter()
        }
        notifyStateSaved()
        notifyStatusObservers()
    }

    // MARK: - sensor scanning (setup UI)

    /// True while the onboarding advertisement scan is active.
    public private(set) var isScanningForDevices = false

    /// Sensors found by the latest onboarding scan, strongest signal first.
    public private(set) var discoveredDevices: [DiscoveredOttaiSensor] = []

    private var deviceScanner: OttaiDeviceScanner?

    /// Starts scanning for nearby Ottai / Syai sensors without connecting.
    /// Results arrive via `onStateDidChange` (see `discoveredDevices`).
    public func startScanForDevices() {
        stateQueue.sync {
            guard deviceScanner == nil else { return }
            discoveredDevices = []
            isScanningForDevices = true
            let scanner = OttaiDeviceScanner { [weak self] devices in
                guard let self = self else { return }
                self.stateQueue.sync {
                    self.deviceScanner = nil
                    self.isScanningForDevices = false
                    self.discoveredDevices = devices
                }
                DispatchQueue.main.async { self.onStateDidChange?() }
            }
            deviceScanner = scanner
            scanner.start(timeout: 12)
        }
        DispatchQueue.main.async { self.onStateDidChange?() }
    }

    /// Stops the onboarding scan without connecting.
    public func stopScanForDevices() {
        let scanner: OttaiDeviceScanner? = stateQueue.sync {
            let s = deviceScanner
            deviceScanner = nil
            isScanningForDevices = false
            return s
        }
        scanner?.cancel()
        DispatchQueue.main.async { self.onStateDidChange?() }
    }

    /// "Start sensor" — the Ottai activation. Refused by the driver for running/ended sensors.
    public func startSensor() {
        stateQueue.sync { transmitter?.startSensor() }
    }

    /// "Request 30 days total" — asks the running sensor for a longer total lifetime and
    /// verifies the parameter readback. Only valid for a connected, active (cmd=3) sensor.
    public func extendActiveSensorLifetime() {
        stateQueue.sync { transmitter?.extendActiveSensorLifetime() }
    }

    /// Status of the last lifetime request for the current sensor, if any.
    public var lifetimeStatus: String? {
        guard let sensorId = sensorId else { return nil }
        return OttaiRegistry.lifetimeStatus(sensorId)
    }

    /// True for regions whose sensors may need the NFC RF-field wake (China / Syai).
    public var nfcWakeRequired: Bool {
        OttaiNFCWake.requiresWake(apiBase: OttaiRegistry.loadApiBase())
    }

    /// The active cloud API base (region server address), for the NFC wake session.
    public var cloudApiBase: String {
        OttaiRegistry.loadApiBase()
    }

    /// True when the sensor's own duration parameter was read back from the sensor and already
    /// equals the longest lifetime the app would ever ask for. Asking again would write the same
    /// value, so the settings screen hides the request.
    public var lifetimeAtMaximum: Bool {
        guard let sensorId = sensorId else { return false }
        guard OttaiRegistry.lifetimeEvidence(sensorId) == .sensorReadback else { return false }
        let maximumMs = OttaiConstants.extendedLifetimeDays * 24 * 3600 * 1000
        return OttaiRegistry.loadAcceptedMaxActive(sensorId) >= maximumMs
    }

    /// True when a lifetime request was already sent for the current sensor.
    public var hasLifetimeIntent: Bool {
        guard let sensorId = sensorId else { return false }
        return OttaiRegistry.hasLifetimeIntent(sensorId)
    }

    /// The sensor's last command byte (3 = active, 4+ = ended, 0..2 = not started, -1 = unknown).
    public var sensorCommandStatus: Int {
        stateQueue.sync { transmitter?.sensorCommandStatus ?? -1 }
    }

    /// True once the sensor reported it has ended; it will never stream again.
    public var sensorHasEnded: Bool {
        stateQueue.sync { sensorEnded }
    }

    /// Date of the newest accepted reading this run.
    public var lastReadingDate: Date? {
        stateQueue.sync { latestReadingValue?.timeStamp }
    }

    /// The newest accepted glucose value in mg/dL, if any.
    public var latestGlucoseMgdl: Double? {
        stateQueue.sync { latestReadingValue?.glucoseLevelRaw }
    }

    /// True while Bluetooth scanning is active.
    public var isScanning: Bool {
        stateQueue.sync { transmitter?.isScanning() ?? false }
    }

    /// Expected end of the sensor session (start + rated lifetime), if both are known.
    public var sessionExpiresAt: Date? {
        guard let start = sessionStartDate, let days = maxSensorAgeInDays, days > 0 else { return nil }
        return start.addingTimeInterval(days * 24 * 3600)
    }

    /// True while the session is younger than the sensor warm-up (30 min by the Syai manual).
    public var isWarmingUp: Bool {
        guard let age = sensorAge, let warmup = sensorWarmupDurationInMinutes else { return false }
        return age < warmup * 60
    }

    /// Called on the main queue whenever visible state changes (for the settings UI).
    public var onStateDidChange: (() -> Void)?

    public var sensorAge: TimeInterval? {
        guard let sessionStartDate = sessionStartDate else { return nil }
        return Date().timeIntervalSince(sessionStartDate)
    }

    /// Rated sensor lifetime in days (cloud-reported or accepted during activation; 15 by default).
    /// iAPS policy: never show more than 30 days, even for sensors activated with a longer
    /// negotiated lifetime before the 30-day cap was introduced.
    public var maxSensorAgeInDays: Double? {
        stateQueue.sync { transmitter?.maxSensorAgeInDays() }.map { min($0, 30) }
    }

    /// Warm-up duration in minutes (30 by the Syai manual).
    public var sensorWarmupDurationInMinutes: Double? {
        stateQueue.sync { transmitter?.sensorWarmupDurationInMinutes() }
    }

    /// Stops the driver and forgets the sensor. LoopKit deletion goes through `delete(completion:)`.
    /// Stops the driver, forgets the sensor and asks the delegate to delete the manager.
    /// (LoopKit's `delete(completion:)` default behaviour, with driver teardown first.)
    public func delete(completion: @escaping () -> Void) {
        let t: OttaiTransmitter? = stateQueue.sync {
            let t = transmitter
            transmitter = nil
            let scanner = deviceScanner
            deviceScanner = nil
            isScanningForDevices = false
            discoveredDevices = []
            sensorId = nil
            deviceAddress = nil
            deviceName = nil
            sessionStartDate = nil
            sensorEnded = false
            latestReadingValue = nil
            latestTrend = nil
            recentReadings = []
            scanner?.cancel()
            return t
        }
        t?.disconnectAndForget()
        t?.prepareForRelease()
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManagerDidUpdateState(self)
            self.cgmManagerDelegate?.cgmManagerWantsDeletion(self)
            completion()
        }
    }

    // MARK: - private

    /// Must be called on stateQueue.
    private func startTransmitter() {
        guard let sensorId = sensorId else { return }
        transmitter?.disconnectAndForget()
        transmitter?.prepareForRelease()

        let t = OttaiTransmitter(address: deviceAddress, name: deviceName, sensorId: sensorId, delegate: self)
        t.onDeviceIdentityChanged = { [weak self] address, name in
            guard let self = self else { return }
            self.stateQueue.sync {
                self.deviceAddress = address
                self.deviceName = name
            }
            self.notifyStateSaved()
        }
        t.onConnectionChange = { [weak self] connected in
            guard let self = self else { return }
            self.stateQueue.sync {
                self.isConnected = connected
                if connected {
                    // A live link proves the session; refresh the ended flag from the driver.
                    self.sensorEnded = t.sensorCommandStatus >= 4
                }
            }
            self.notifyStatusObservers()
        }
        t.onBluetoothStateChanged = { [weak self] state in
            guard let self = self else { return }
            self.stateQueue.sync { self.bluetoothState = state }
            self.notifyStatusObservers()
        }
        transmitter = t
        t.connect()
        trace("transmitter started for sensor %{public}@", log: log, category: "OttaiCGMManager", type: .info, sensorId)
    }

    private func notifyStateSaved() {
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManagerDidUpdateState(self)
        }
    }

    private func notifyStatusObservers() {
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
        }
        DispatchQueue.main.async {
            self.onStateDidChange?()
        }
    }

    // MARK: - trend

    /// GlucoseTrend from the newest reading against the one about 5 minutes back.
    /// Must be called on stateQueue.
    private func trend(for newest: OttaiGlucoseReading) -> GlucoseTrend? {
        guard let reference = recentReadings.first(where: {
            newest.timeStamp.timeIntervalSince($0.timeStamp) >= 4 * 60
        }) else { return nil }
        let minutes = newest.timeStamp.timeIntervalSince(reference.timeStamp) / 60
        guard minutes > 0 else { return nil }
        let perMinute = (newest.glucoseLevelRaw - reference.glucoseLevelRaw) / minutes
        switch perMinute {
        case ..<(-2): return .downDown
        case -2 ..< -1: return .down
        case 2...: return .upUp
        case 1 ..< 2: return .up
        default: return .flat
        }
    }

    // MARK: - CustomDebugStringConvertible

    public var debugDescription: String {
        stateQueue.sync {
            """
            ## OttaiCGMManager
            sensorId: \(sensorId ?? "nil")
            deviceAddress: \(deviceAddress ?? "nil")
            sessionStartDate: \(String(describing: sessionStartDate))
            latestReading: \(String(describing: latestReadingValue))
            isConnected: \(isConnected)
            providesBLEHeartbeat: \(providesBLEHeartbeat)
            """
        }
    }
}

// MARK: - OttaiTransmitterDelegate

extension OttaiCGMManager: OttaiTransmitterDelegate {
    func ottaiTransmitter(
        _ source: OttaiTransmitter,
        didReceiveGlucose readings: [OttaiGlucoseReading],
        sensorAge _: TimeInterval?
    ) {
        guard !readings.isEmpty else { return }
        let samples: [NewGlucoseSample] = stateQueue.sync {
            guard source === transmitter else { return [] }
            sensorEnded = source.sensorCommandStatus >= 4
            var result: [NewGlucoseSample] = []
            // oldest first so the trend history grows in order
            for reading in readings.sorted(by: { $0.timeStamp < $1.timeStamp }) {
                let trend = self.trend(for: reading)
                recentReadings.insert(reading, at: 0)
                recentReadings = recentReadings.filter { newest in
                    guard let first = recentReadings.first else { return false }
                    return first.timeStamp.timeIntervalSince(newest.timeStamp) < 20 * 60
                }
                latestReadingValue = reading
                latestTrend = trend
                result.append(NewGlucoseSample(
                    date: reading.timeStamp,
                    quantity: HKQuantity(unit: milligramsPerDeciliterUnit, doubleValue: reading.glucoseLevelRaw),
                    condition: nil,
                    trend: trend,
                    trendRate: nil,
                    isDisplayOnly: false,
                    wasUserEntered: false,
                    syncIdentifier: "\(sensorId ?? "ottai")-\(reading.dataNo)",
                    device: device
                ))
            }
            return result
        }
        guard !samples.isEmpty else { return }
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManager(self, hasNew: .newData(samples))
            self.cgmManagerDelegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
        }
        DispatchQueue.main.async {
            self.onStateDidChange?()
        }
    }

    func ottaiTransmitter(_: OttaiTransmitter, didDetectNewSensor startDate: Date) {
        let changed = stateQueue.sync { () -> Bool in
            if let existing = sessionStartDate, abs(existing.timeIntervalSince(startDate)) < 10 * 60 {
                return false
            }
            sessionStartDate = startDate
            sensorEnded = false
            return true
        }
        guard changed else { return }
        notifyStateSaved()
        notifyStatusObservers()
    }
}

// MARK: - GlucoseDisplayable

/// Display state for the Loop settings screen, following Libre's ConcreteGlucoseDisplayable.
public struct OttaiGlucoseDisplayable: GlucoseDisplayable {
    public var glucoseRangeCategory: GlucoseRangeCategory?

    public var isStateValid: Bool

    public var trendType: GlucoseTrend?

    public var isLocal: Bool

    public var trendRate: HKQuantity? { nil }
}

// MARK: - AlertResponder / AlertSoundVendor

public extension OttaiCGMManager {
    func acknowledgeAlert(alertIdentifier _: Alert.AlertIdentifier, completion: @escaping (Error?) -> Void) {
        completion(nil)
    }

    func getSoundBaseURL() -> URL? { nil }

    func getSounds() -> [Alert.Sound] { [] }
}
