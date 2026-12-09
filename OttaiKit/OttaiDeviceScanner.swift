import CoreBluetooth
import Foundation
import os.log

/// A nearby Ottai / Syai sensor found by Bluetooth scanning.
public struct DiscoveredOttaiSensor: Equatable {
    /// CoreBluetooth identifier of the peripheral (not the cloud id).
    public let peripheralIdentifier: UUID
    /// Advertised local name, may be empty.
    public let name: String
    public let rssi: Int

    public init(peripheralIdentifier: UUID, name: String, rssi: Int) {
        self.peripheralIdentifier = peripheralIdentifier
        self.name = name
        self.rssi = rssi
    }
}

/// Lightweight BLE scanner for Ottai / Syai sensors. Uses its own CBCentralManager with no
/// restore identifier, never connects — only collects advertisements of the CGM service 181F.
final class OttaiDeviceScanner: NSObject, CBCentralManagerDelegate {
    private static let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryCGMOttai)

    private let completion: ([DiscoveredOttaiSensor]) -> Void
    private var centralManager: CBCentralManager?
    private var discovered: [UUID: DiscoveredOttaiSensor] = [:]
    private var timeoutWork: DispatchWorkItem?
    private let queue = DispatchQueue(
        label: "ru.artpancreas.OttaiKit.scanonly.\(UUID().uuidString.prefix(8))",
        qos: .userInitiated
    )

    init(completion: @escaping ([DiscoveredOttaiSensor]) -> Void) {
        self.completion = completion
        super.init()
    }

    func start(timeout: TimeInterval) {
        centralManager = CBCentralManager(
            delegate: self,
            queue: queue,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    /// Cancels the scan without delivering results.
    func cancel() {
        timeoutWork?.cancel()
        timeoutWork = nil
        centralManager?.stopScan()
        centralManager?.delegate = nil
        centralManager = nil
    }

    private func finish() {
        centralManager?.stopScan()
        centralManager?.delegate = nil
        centralManager = nil
        timeoutWork = nil
        let devices = discovered.values.sorted { $0.rssi > $1.rssi }
        completion(devices)
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            central.scanForPeripherals(
                withServices: [CBUUID(string: OttaiConstants.serviceCgm)],
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )
        }
    }

    func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard discovered[peripheral.identifier] == nil else { return }
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? ""
        os_log("OttaiScanner: found sensor name='%{public}@' rssi=%{public}@", log: Self.log, type: .info, name, RSSI)
        discovered[peripheral.identifier] = DiscoveredOttaiSensor(
            peripheralIdentifier: peripheral.identifier,
            name: name,
            rssi: RSSI.intValue
        )
    }
}
