import CoreBluetooth
import Foundation
import os

class OttaiBleTransmitter: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    // MARK: - public properties

    /// the address of the transmitter. If nil then transmitter never connected, so we don't know the address.
    var deviceAddress: String?

    /// the name of the transmitter. If nil then transmitter never connected, so we don't know the name
    var deviceName: String?

    /// Called on the main queue when the connected peripheral's address/name changed or was first learned.
    var onDeviceIdentityChanged: ((String?, String?) -> Void)?

    /// Called on the main queue when the Bluetooth power state changes.
    var onBluetoothStateChanged: ((CBManagerState) -> Void)?

    /// Called on the main queue when the link goes up or down.
    var onConnectionChange: ((Bool) -> Void)?

    // MARK: - private properties

    /// whether we should auto-reconnect after the *next* disconnect callback (explicitly controlled)
    private var shouldReconnectOnNextDisconnect = true

    /// uuid used for scanning, can be empty string, if empty string then scan all devices - only possible if app is in foreground
    private let CBUUID_Advertisement: String?

    /// services to be discovered
    private let servicesCBUUIDs: [CBUUID]?

    /// receive characteristic
    private let CBUUID_ReceiveCharacteristic: String

    /// write characteristic
    private let CBUUID_WriteCharacteristic: String

    // for trace
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryBlueToothTransmitter)

    /// central queue for all CoreBluetooth work (dedicated serial queue)
    private let centralQueue = DispatchQueue(label: "ru.artpancreas.OttaiKit.bt.central", qos: .userInitiated)

    /// queue-specific flag so we can detect whether we're already running on centralQueue
    private let centralQueueSpecificKey = DispatchSpecificKey<Void>()

    /// assert helper to ensure code is running on centralQueue (debug-only)
    final func assertOnCentral(function _: String = #function) {
        dispatchPrecondition(condition: .onQueue(centralQueue))
    }

    /// helper to hand off work to main thread (UI / state observers)
    private func dispatchToMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    /// run a block synchronously on centralQueue
    private func runOnCentralQueueSync<T>(_ block: () -> T) -> T {
        if DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
            return block()
        }
        return centralQueue.sync(execute: block)
    }

    final func runOnCentralQueue(_ block: @escaping () -> Void) {
        centralQueue.async(execute: block)
    }

    final func runOnCentralQueue(after delay: TimeInterval, _ block: @escaping () -> Void) {
        centralQueue.asyncAfter(deadline: .now() + delay, execute: block)
    }

    private var centralManager: CBCentralManager?

    /// peripheral, gets value during connect
    private var peripheral: CBPeripheral?

    /// will be used to monitor progress
    private var timeStampLastStatusUpdate: Date

    /// if never connected before to the device, then possibly we expect a specific device name
    private var expectedName: String?

    /// the write Characteristic
    private var writeCharacteristic: CBCharacteristic?

    /// the receive Characteristic
    private var receiveCharacteristic: CBCharacteristic?

    /// used in BluetoothTransmitter class, eg if after calling discoverServices new method is called and time is exceed, then cancel connection
    private let maxTimeToWaitForPeripheralResponse = 5.0

    /// Token for the currently active connection timeout.
    private var connectTimeoutAttemptID: Int?
    private var nextConnectTimeoutAttemptID = 0

    /// Token for the currently active post-connect setup timeout.
    private var connectionSetupTimeoutAttemptID: Int?
    private var nextConnectionSetupTimeoutAttemptID = 0

    /// set the connection options
    private var connectOptions: [String: Any] {
        [CBConnectPeripheralOptionNotifyOnConnectionKey: true, CBConnectPeripheralOptionNotifyOnDisconnectionKey: true]
    }

    // MARK: - Initialization

    /// - parameters:
    ///     -  addressAndName : if we never connected to a device, then we don't know it's address as the Device itself is going to send. We can only have an expectedName which is what needs to be added then in the argument
    ///     - CBUUID_Advertisement : UUID to use for scanning, if nil then app will scan for all devices
    ///     - servicesCBUUIDs: service uuid's
    ///     - CBUUID_ReceiveCharacteristic: receive characteristic uuid
    ///     - CBUUID_WriteCharacteristic: write characteristic uuid
    init(
        addressAndName: OttaiBleTransmitter.DeviceAddressAndName,
        CBUUID_Advertisement: String?,
        servicesCBUUIDs: [CBUUID]?,
        CBUUID_ReceiveCharacteristic: String,
        CBUUID_WriteCharacteristic: String
    ) {
        switch addressAndName {
        case let .alreadyConnectedBefore(address, name):
            deviceAddress = address
            deviceName = name
        case let .notYetConnected(newexpectedName):
            expectedName = newexpectedName
        }

        self.servicesCBUUIDs = servicesCBUUIDs
        self.CBUUID_Advertisement = CBUUID_Advertisement
        self.CBUUID_WriteCharacteristic = CBUUID_WriteCharacteristic
        self.CBUUID_ReceiveCharacteristic = CBUUID_ReceiveCharacteristic

        timeStampLastStatusUpdate = Date()

        super.init()

        centralQueue.setSpecific(key: centralQueueSpecificKey, value: ())

        initialize()
    }

    // MARK: - De-initialization

    deinit {
        // Core Bluetooth delegates are weak. Clear them directly as a final safeguard.
        centralManager?.delegate = nil
        peripheral?.delegate = nil
    }

    // MARK: - public functions

    /// Hook for subclasses to clear Core Bluetooth delegates and connection-owned state before ARC release.
    @objc func prepareForRelease() {
        runOnCentralQueue {
            self.centralManager?.delegate = nil
            self.peripheral?.delegate = nil
        }
    }

    /// will try to connect to the device, first by calling retrievePeripherals, if peripheral not known, then by calling startScanning
    func connect() {
        centralQueue.async { [weak self] in
            guard let self = self else { return }
            if let centralManager = self.centralManager, !self.retrievePeripherals(centralManager) {
                _ = self.startScanning()
            }
        }
    }

    /// Reconnect after an unexpected disconnect.
    func reconnectAfterDisconnect(_ central: CBCentralManager) {
        if let ownPeripheral = peripheral {
            central.connect(ownPeripheral, options: connectOptions)
        }
    }

    /// Subclasses can opt in when a restored/already-connected session must quickly make
    /// service-discovery progress or be abandoned.
    func shouldTimeoutStalledConnectionSetup() -> Bool {
        false
    }

    /// Subclasses can request duplicate advertisements when connection decisions depend on live system state.
    func scanOptions() -> [String: Any]? {
        nil
    }

    /// Override for transmitters whose notification window cannot tolerate another centralQueue turn.
    func shouldSetNotifyValueInline() -> Bool {
        false
    }

    /// gets peripheral connection status, nil if peripheral not existing yet
    func getConnectionStatus() -> CBPeripheralState? {
        peripheral?.state
    }

    /// disconnect the device (reconnect policy unchanged, see `disconnectAndForget()` to disable)
    func disconnect() {
        if DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
            disconnectOnCentralQueue()
        } else {
            centralQueue.async { [weak self] in
                self?.disconnectOnCentralQueue()
            }
        }
    }

    /// Runs the actual CoreBluetooth disconnect work on centralQueue.
    private func disconnectOnCentralQueue() {
        assertOnCentral()

        if let peripheral = peripheral {
            if let receiveCharacteristic = receiveCharacteristic {
                peripheral.setNotifyValue(false, for: receiveCharacteristic)
            }
            if peripheral.state == .connected || peripheral.state == .connecting {
                trace(
                    "in disconnect, disconnecting, for peripheral with name %{public}@",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info,
                    tracePeripheralName
                )
                centralManager?.cancelPeripheralConnection(peripheral)
            }
        }
    }

    /// in case a new device is being scanned for, and we connected (because name matched) but later we want to forget that device, then call this function
    func disconnectAndForget() {
        let forget = { [weak self] in
            guard let self = self else { return }
            // do not auto-reconnect after a user-initiated forget or connection timeout
            self.shouldReconnectOnNextDisconnect = false
            // Request disconnect before clearing the peripheral reference.
            self.disconnectOnCentralQueue()
            self.peripheral = nil
            self.deviceName = nil
            self.deviceAddress = nil
        }

        if DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
            forget()
        } else {
            centralQueue.async {
                forget()
            }
        }
    }

    var shouldLogPeripheralIdentity: Bool { true }

    private var tracePeripheralName: String {
        tracePeripheralIdentity(deviceName ?? "unknown")
    }

    private func tracePeripheralIdentity(_ value: String) -> String {
        shouldLogPeripheralIdentity ? value : "<redacted>"
    }

    /// Subclasses can refuse a discovered peripheral (return false to keep scanning).
    func shouldConnectToDiscoveredPeripheral(_: CBPeripheral) -> Bool {
        true
    }

    /// stops scanning
    func stopScanning() {
        centralQueue.async { [weak self] in
            self?.centralManager?.stopScan()
        }
    }

    /// is the transmitter currently scanning or not
    func isScanning() -> Bool {
        if let centralManager = centralManager {
            return centralManager.isScanning
        }
        return false
    }

    /// start bluetooth scanning for device
    func startScanning() -> OttaiBleTransmitter.startScanningResult {
        runOnCentralQueueSync {
            var returnValue = OttaiBleTransmitter.startScanningResult.unknown

            // first check if already connected or connecting and if so stop processing
            if let peripheral = peripheral {
                switch peripheral.state {
                case .connected:
                    trace(
                        "in startScanning, peripheral is already connected, will not start scanning",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .info
                    )
                    return .alreadyConnected
                case .connecting:
                    if Date() > Date(timeInterval: maxTimeToWaitForPeripheralResponse, since: timeStampLastStatusUpdate) {
                        trace(
                            "in startScanning, status connecting, but waiting more than %{public}d seconds, will disconnect",
                            log: log,
                            category: ConstantsLog.categoryBlueToothTransmitter,
                            type: .info,
                            maxTimeToWaitForPeripheralResponse
                        )
                        disconnect()
                    } else {
                        trace(
                            "in startScanning, peripheral is currently connecting, will not start scanning",
                            log: log,
                            category: ConstantsLog.categoryBlueToothTransmitter,
                            type: .info
                        )
                    }
                    return .connecting
                default: ()
                }
            }

            /// list of uuid's to scan for, possibly nil
            var services: [CBUUID]?
            if let CBUUID_Advertisement = CBUUID_Advertisement {
                services = [CBUUID(string: CBUUID_Advertisement)]
            }

            if let centralManager = centralManager {
                if centralManager.isScanning {
                    trace(
                        "in startScanning, already scanning",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .info
                    )
                    return .alreadyScanning
                }
                switch centralManager.state {
                case .poweredOn:
                    trace(
                        "in startScanning, state is poweredOn, scanning for service %{public}@, known address: %{public}@",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .info,
                        CBUUID_Advertisement ?? "any",
                        (deviceAddress != nil).description
                    )
                    centralManager.scanForPeripherals(withServices: services, options: scanOptions())
                    returnValue = .success
                case .poweredOff:
                    trace(
                        "in startScanning, state is poweredOff",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .error
                    )
                    return .poweredOff
                case .unknown:
                    trace(
                        "in startScanning, state is unknown",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .error
                    )
                    return .unknown
                case .unauthorized:
                    trace(
                        "in startScanning, state is unauthorized",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .error
                    )
                    return .unauthorized
                default:
                    trace(
                        "in startScanning, state is %{public}@",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .info,
                        "\(centralManager.state.rawValue)"
                    )
                    return returnValue
                }
            } else {
                trace(
                    "in startScanning, centralManager is nil, can not starting scanning",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .error
                )
                returnValue = .other(reason: "centralManager is nil, can not start scanning")
            }

            return returnValue
        }
    }

    /// will write to writeCharacteristic with UUID CBUUID_WriteCharacteristic
    /// - returns: true if writeValue was successfully called, doesn't necessarily mean data is successfully written to peripheral
    func writeDataToPeripheral(data: Data, type: CBCharacteristicWriteType) -> Bool {
        if let peripheral = peripheral, let writeCharacteristic = writeCharacteristic,
           getConnectionStatus() == CBPeripheralState.connected
        {
            trace(
                "in writeDataToPeripheral, for peripheral with name %{public}@, characteristic = %{public}@, data = %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info,
                tracePeripheralName,
                writeCharacteristic.uuid.uuidString,
                data.hexEncodedString()
            )

            centralQueue.async {
                peripheral.writeValue(data, for: writeCharacteristic, type: type)
            }
            return true
        } else {
            trace(
                "in writeDataToPeripheral, for peripheral with name %{public}@, failed because either peripheral or writeCharacteristic is nil or not connected",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                tracePeripheralName
            )
            return false
        }
    }

    /// calls peripheral?.readValue(for: characteristic)
    func readValueForCharacteristic(for characteristic: CBCharacteristic) {
        centralQueue.async { [weak self] in
            self?.peripheral?.readValue(for: characteristic)
        }
    }

    /// will write to characteristicToWriteTo
    func writeDataToPeripheral(data: Data, characteristicToWriteTo: CBCharacteristic, type: CBCharacteristicWriteType) -> Bool {
        writeDataToPeripheral(data: data, characteristicToWriteTo: characteristicToWriteTo, type: type, logPayload: true)
    }

    /// Authentication protocols can suppress sensitive payload bytes in diagnostics.
    func writeDataToPeripheral(
        data: Data,
        characteristicToWriteTo: CBCharacteristic,
        type: CBCharacteristicWriteType,
        logPayload: Bool
    ) -> Bool {
        if let peripheral = peripheral, getConnectionStatus() == CBPeripheralState.connected {
            trace(
                "in writeDataToPeripheral, for peripheral with name %{public}@, for characteristic %{public}@, data = %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info,
                tracePeripheralName,
                characteristicToWriteTo.uuid.description,
                logPayload ? data.hexEncodedString() : "<redacted>"
            )

            centralQueue.async {
                peripheral.writeValue(data, for: characteristicToWriteTo, type: type)
            }

            return true
        } else {
            trace(
                "in writeDataToPeripheral, for peripheral with name %{public}@, failed because either peripheral or characteristicToWriteTo is nil or not connected",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                tracePeripheralName
            )
            return false
        }
    }

    /// calls setNotifyValue for characteristic with value enabled
    func setNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic) {
        if let peripheral = peripheral {
            trace(
                "in setNotifyValue, for peripheral with name %{public}@, setting notify for characteristic %{public}@, to %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .debug,
                tracePeripheralName,
                characteristic.uuid.uuidString,
                enabled.description
            )

            if shouldSetNotifyValueInline(), DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
                peripheral.setNotifyValue(enabled, for: characteristic)
            } else {
                centralQueue.async {
                    peripheral.setNotifyValue(enabled, for: characteristic)
                }
            }
        } else {
            trace(
                "in setNotifyValue, for peripheral with name %{public}@, failed to set notify for characteristic %{public}@, to %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                tracePeripheralName,
                characteristic.uuid.uuidString,
                enabled.description
            )
        }
    }

    /// used to update the expected name to include the recently scanned sensor serial number
    func updateExpectedDeviceName(name: String) {
        expectedName = name
    }

    // MARK: - fileprivate functions

    /// stops scanning and connect. To be called after diddiscover
    fileprivate func stopScanAndconnect(to peripheral: CBPeripheral) {
        centralManager?.stopScan()
        let forgetDeviceOnTimeout = deviceAddress != peripheral.identifier.uuidString
        deviceAddress = peripheral.identifier.uuidString
        deviceName = peripheral.name
        peripheral.delegate = self
        self.peripheral = peripheral

        if peripheral.state == .disconnected {
            trace(
                "in stopScanAndconnect, trying to connect",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info
            )

            scheduleConnectTimeout(forgetDeviceOnTimeout: forgetDeviceOnTimeout)

            centralManager?.connect(peripheral, options: connectOptions)
        } else {
            if let newCentralManager = centralManager {
                trace(
                    "in stopScanAndconnect, calling centralManager(newCentralManager, didConnect: peripheral",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info
                )
                centralManager(newCentralManager, didConnect: peripheral)
            }
        }
    }

    /// Abandons a connect attempt that has not completed quickly enough and returns to scanning.
    func stopConnectAndRestartScanning(forgetDeviceOnTimeout: Bool) {
        trace(
            "in stopConnectAndRestartScanning, disconnecting due to timeout, will restart scanning",
            log: log,
            category: ConstantsLog.categoryBlueToothTransmitter,
            type: .info
        )

        if forgetDeviceOnTimeout {
            disconnectAndForget()
        } else {
            shouldReconnectOnNextDisconnect = false
            disconnectOnCentralQueue()
            peripheral = nil
        }

        _ = startScanning()
    }

    /// connectionTimer monitors the connection setup for a new device
    public func cancelConnectionTimer() {
        connectTimeoutAttemptID = nil
    }

    /// Sets a queue-serialized timeout for this specific CoreBluetooth connect attempt.
    private func scheduleConnectTimeout(forgetDeviceOnTimeout: Bool) {
        nextConnectTimeoutAttemptID += 1
        let attemptID = nextConnectTimeoutAttemptID
        connectTimeoutAttemptID = attemptID
        centralQueue.asyncAfter(deadline: .now() + maxTimeToWaitForPeripheralResponse) { [weak self] in
            guard let self = self, self.connectTimeoutAttemptID == attemptID else { return }
            self.connectTimeoutAttemptID = nil
            self.stopConnectAndRestartScanning(forgetDeviceOnTimeout: forgetDeviceOnTimeout)
        }
    }

    /// Starts a one-shot setup timeout for sessions that reach `didConnect`
    /// but do not complete the subclass-defined setup checkpoint.
    private func scheduleConnectionSetupTimeout() {
        guard shouldTimeoutStalledConnectionSetup() else { return }

        nextConnectionSetupTimeoutAttemptID += 1
        let attemptID = nextConnectionSetupTimeoutAttemptID
        connectionSetupTimeoutAttemptID = attemptID
        centralQueue.asyncAfter(deadline: .now() + maxTimeToWaitForPeripheralResponse) { [weak self] in
            guard let self = self, self.connectionSetupTimeoutAttemptID == attemptID else { return }
            self.connectionSetupTimeoutAttemptID = nil
            trace(
                "in connection setup timeout, connection setup did not complete after didConnect, will restart scanning",
                log: self.log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info
            )
            self.stopConnectAndRestartScanning(forgetDeviceOnTimeout: false)
        }
    }

    /// Cancels the post-connect setup timeout once service discovery starts or the connection is closed.
    func cancelConnectionSetupTimeout() {
        connectionSetupTimeoutAttemptID = nil
    }

    /// try to connect to peripheral to which connection was successfully done previously, and that has a uuid that matches the stored deviceAddress.
    fileprivate func retrievePeripherals(_ central: CBCentralManager) -> Bool {
        if let deviceAddress = deviceAddress {
            trace(
                "in retrievePeripherals, deviceaddress is %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info,
                tracePeripheralIdentity(deviceAddress)
            )
            if let uuid = UUID(uuidString: deviceAddress) {
                trace(
                    "in retrievePeripherals, uuid is not nil",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .debug
                )
                let peripheralArr = central.retrievePeripherals(withIdentifiers: [uuid])
                if !peripheralArr.isEmpty {
                    peripheral = peripheralArr[0]
                    if let peripheral = peripheral {
                        trace(
                            "in retrievePeripherals, trying to connect",
                            log: log,
                            category: ConstantsLog.categoryBlueToothTransmitter,
                            type: .info
                        )
                        peripheral.delegate = self
                        if shouldTimeoutStalledConnectionSetup() {
                            scheduleConnectTimeout(forgetDeviceOnTimeout: false)
                        }
                        central.connect(peripheral, options: connectOptions)
                        return true
                    } else {
                        trace(
                            "in retrievePeripherals, peripheral is nil",
                            log: log,
                            category: ConstantsLog.categoryBlueToothTransmitter,
                            type: .info
                        )
                    }
                } else {
                    trace(
                        "in retrievePeripherals, uuid is not nil, but central.retrievePeripherals returns 0 peripherals",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .error
                    )
                }
            } else {
                trace(
                    "in retrievePeripherals, uuid is nil",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info
                )
            }
        }

        return false
    }

    // MARK: - methods from protocols CBCentralManagerDelegate, CBPeripheralDelegate

    func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi: NSNumber
    ) {
        timeStampLastStatusUpdate = Date()

        let discoveredName = tracePeripheralIdentity(peripheral.name ?? "unknown")
        let advertisedServices = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map(\.uuidString).joined(separator: ",")
        let manufacturerData = (advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)?.hexEncodedString() ?? "-"
        trace(
            "in didDiscover, found peripheral with name: %{public}@, rssi=%{public}@, services=[%{public}@], manufacturerData=%{public}@",
            log: log,
            category: ConstantsLog.categoryBlueToothTransmitter,
            type: .info,
            discoveredName,
            rssi.stringValue,
            advertisedServices,
            manufacturerData
        )

        guard shouldConnectToDiscoveredPeripheral(peripheral) else {
            trace(
                "in didDiscover, peripheral was rejected earlier as the wrong sensor, ignoring this device",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info
            )
            return
        }

        if let deviceAddress = deviceAddress {
            if peripheral.identifier.uuidString == deviceAddress {
                trace(
                    "in didDiscover, stored address matches peripheral address, will try to connect",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info
                )
                stopScanAndconnect(to: peripheral)
            } else {
                trace(
                    "in didDiscover, stored address does not match peripheral address, ignoring this device",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info
                )
            }
        } else {
            if let expectedName = expectedName {
                if peripheral.name?.range(of: expectedName, options: .caseInsensitive) != nil {
                    trace(
                        "in didDiscover, new peripheral has expected device name, will try to connect",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .info
                    )
                    stopScanAndconnect(to: peripheral)
                } else {
                    trace(
                        "in didDiscover, new peripheral doesn't have device name as expected (%{public}@), ignoring this device",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .info,
                        expectedName
                    )
                }
            } else {
                trace(
                    "in didDiscover, new peripheral, will try to connect",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info
                )
                stopScanAndconnect(to: peripheral)
            }
        }
    }

    /// Shared connection bookkeeping for subclasses with custom discovery flows.
    func handleDidConnectCommon(_ peripheral: CBPeripheral) {
        cancelConnectionTimer()
        scheduleConnectionSetupTimeout()
        // A previous timed-out connect attempt can temporarily disable reconnect.
        shouldReconnectOnNextDisconnect = true

        timeStampLastStatusUpdate = Date()

        trace(
            "in didConnect, connected to peripheral with name %{public}@",
            log: log,
            category: ConstantsLog.categoryBlueToothTransmitter,
            type: .info,
            tracePeripheralName
        )

        let uuidString = peripheral.identifier.uuidString
        var didChange = false
        if deviceAddress != uuidString {
            deviceAddress = uuidString
            didChange = true
        }
        let newName = peripheral.name
        if deviceName != newName {
            deviceName = newName
            didChange = true
        }
        if didChange {
            let address = deviceAddress, name = deviceName
            dispatchToMain { [weak self] in
                self?.onDeviceIdentityChanged?(address, name)
            }
        }
    }

    func centralManager(_: CBCentralManager, didConnect peripheral: CBPeripheral) {
        handleDidConnectCommon(peripheral)
        dispatchToMain { [weak self] in
            self?.onConnectionChange?(true)
        }
        peripheral.discoverServices(servicesCBUUIDs)
    }

    func centralManager(_: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        timeStampLastStatusUpdate = Date()
        if let error = error {
            trace(
                "in didFailToConnect, failed to connect for peripheral with name %{public}@, with error: %{public}@, will try again",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                tracePeripheralName,
                error.localizedDescription
            )
        } else {
            trace(
                "in didFailToConnect, failed to connect for peripheral with name %{public}@, will try again",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                tracePeripheralName
            )
        }

        centralManager?.connect(peripheral, options: connectOptions)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        timeStampLastStatusUpdate = Date()
        trace(
            "in centralManagerDidUpdateState, for peripheral with name %{public}@, new state is %{public}@",
            log: log,
            category: ConstantsLog.categoryBlueToothTransmitter,
            type: .info,
            tracePeripheralName,
            "\(central.state.rawValue)"
        )

        let state = central.state
        dispatchToMain { [weak self] in
            self?.onBluetoothStateChanged?(state)
        }

        // connect() runs while the central is still .unknown, so its scan request is dropped.
        // A sensor that never connected has no stored address: start the scan here instead.
        if central.state == .poweredOn, !retrievePeripherals(central) {
            _ = startScanning()
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral _: CBPeripheral, error: Error?) {
        timeStampLastStatusUpdate = Date()
        cancelConnectionTimer()
        cancelConnectionSetupTimeout()
        dispatchToMain { [weak self] in
            self?.onConnectionChange?(false)
        }

        if let err = error {
            if let cbErr = err as? CBError, cbErr.code == .peripheralDisconnected {
                trace(
                    "in didDisconnectPeripheral, didDisconnect peripheral with name %{public}@",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info,
                    tracePeripheralName
                )
            } else {
                trace(
                    "in didDisconnectPeripheral, didDisconnect peripheral %{public}@ with error: %{public}@",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .error,
                    tracePeripheralName,
                    err.localizedDescription
                )
            }
        } else {
            trace(
                "in didDisconnectPeripheral, didDisconnect peripheral with name %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info,
                tracePeripheralName
            )
        }

        // if self.peripheral == nil, then a manual disconnect or something like that has occurred, no need to reconnect
        if shouldReconnectOnNextDisconnect, peripheral != nil {
            trace(
                "in didDisconnectPeripheral, will try to reconnect",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .debug
            )
            reconnectAfterDisconnect(central)
        } else {
            trace(
                "in didDisconnectPeripheral, reconnect disabled for this disconnect or peripheral is nil, will not try to reconnect",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info
            )
            _ = startScanning()
        }
        // Reset policy back to default (reconnect) after handling one disconnect
        shouldReconnectOnNextDisconnect = true
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        timeStampLastStatusUpdate = Date()
        cancelConnectionSetupTimeout()
        trace(
            "in didDiscoverServices, for peripheral with name %{public}@",
            log: log,
            category: ConstantsLog.categoryBlueToothTransmitter,
            type: .debug,
            tracePeripheralName
        )

        if let error = error {
            trace(
                "in didDiscoverServices, didDiscoverServices error: %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                "\(error.localizedDescription)"
            )
        }

        if let services = peripheral.services {
            for service in services {
                trace(
                    "in didDiscoverServices, call discovercharacteristics for service with uuid %{public}@",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .debug,
                    String(describing: service.uuid)
                )
                peripheral.discoverCharacteristics(nil, for: service)
            }
        } else {
            disconnect()
        }
    }

    func peripheral(_: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        timeStampLastStatusUpdate = Date()
        trace(
            "in didDiscoverCharacteristicsFor, for peripheral with name %{public}@, for service with uuid %{public}@",
            log: log,
            category: ConstantsLog.categoryBlueToothTransmitter,
            type: .debug,
            tracePeripheralName,
            String(describing: service.uuid)
        )

        if let error = error {
            trace(
                "in didDiscoverCharacteristicsFor, error: %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                error.localizedDescription
            )
        }

        if let characteristics = service.characteristics {
            for characteristic in characteristics {
                trace(
                    "in didDiscoverCharacteristicsFor, characteristic: %{public}@",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .debug,
                    String(describing: characteristic.uuid)
                )
                if characteristic.uuid == CBUUID(string: CBUUID_WriteCharacteristic) {
                    trace(
                        "in didDiscoverCharacteristicsFor, found writeCharacteristic",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .debug
                    )
                    writeCharacteristic = characteristic
                } // don't use else because some devices have only one characteristic uuid for both transmit and receive
                if characteristic.uuid == CBUUID(string: CBUUID_ReceiveCharacteristic) {
                    trace(
                        "in didDiscoverCharacteristicsFor, found receiveCharacteristic",
                        log: log,
                        category: ConstantsLog.categoryBlueToothTransmitter,
                        type: .debug
                    )
                    receiveCharacteristic = characteristic
                    setNotifyValue(true, for: characteristic)
                }
            }
        } else {
            trace(
                "in didDiscoverCharacteristicsFor, did discover characteristics, but no characteristics listed. There must be some error.",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error
            )
        }
    }

    func peripheral(_: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        timeStampLastStatusUpdate = Date()

        if let error = error {
            trace(
                "in didWriteValueFor, characteristic %{public}@, error =  %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                String(describing: characteristic.uuid),
                error.localizedDescription
            )
        } else {
            trace(
                "in didWriteValueFor, characteristic %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info,
                String(describing: characteristic.uuid)
            )
        }
    }

    func peripheral(_: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        timeStampLastStatusUpdate = Date()
        if let error = error {
            trace(
                "in didUpdateNotificationStateFor, for peripheral with name %{public}@, characteristic %{public}@, error =  %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                tracePeripheralName,
                String(describing: characteristic.uuid),
                error.localizedDescription
            )
        }
    }

    func peripheral(_: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let value = characteristic.value {
            trace(
                "in didUpdateValueFor, data = %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .debug,
                value.hexEncodedString()
            )
        }

        timeStampLastStatusUpdate = Date()

        if let error = error {
            trace(
                "in didUpdateValueFor, for peripheral with name %{public}@, characteristic %{public}@, characteristic description %{public}@, error =  %{public}@, no further processing",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .error,
                tracePeripheralName,
                String(describing: characteristic.uuid),
                String(characteristic.debugDescription),
                error.localizedDescription
            )
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        trace("in willRestoreState", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)

        // Attempt to reuse the restored peripheral (if any) without forcing a rescan.
        if let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
           let restoredPeripheral = restoredPeripherals.first
        {
            if let deviceAddress = deviceAddress, restoredPeripheral.identifier.uuidString != deviceAddress {
                trace(
                    "in willRestoreState, ignoring restored peripheral %{public}@ because it does not match stored address",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info,
                    tracePeripheralIdentity(restoredPeripheral.name ?? "'unknown'")
                )
                central.cancelPeripheralConnection(restoredPeripheral)
                return
            }

            peripheral = restoredPeripheral
            if deviceAddress == nil {
                deviceAddress = restoredPeripheral.identifier.uuidString
            }
            deviceName = restoredPeripheral.name
            restoredPeripheral.delegate = self

            trace(
                "willRestoreState, restored peripheral %{public}@ (state = %{public}@)",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info,
                tracePeripheralIdentity(restoredPeripheral.name ?? "'unknown'"),
                "\(restoredPeripheral.state.rawValue)"
            )

            switch restoredPeripheral.state {
            case .connected:
                // On restore while connected, always rediscover services so subclasses can resubscribe ALL required characteristics
                trace(
                    "willRestoreState, connected, rediscovering services for full resubscribe",
                    log: log,
                    category: ConstantsLog.categoryBlueToothTransmitter,
                    type: .info
                )
                restoredPeripheral.discoverServices(servicesCBUUIDs)
            case .connecting:
                break
            default:
                central.connect(restoredPeripheral, options: connectOptions)
            }
        }
    }

    // MARK: - helpers

    private func initialize() {
        if centralManager != nil {
            trace(
                "in initialize, centralManager already initialized for this instance, skipping re-init",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .debug
            )
            if let centralManager = centralManager, let deviceAddress = deviceAddress,
               let uuid = UUID(uuidString: deviceAddress)
            {
                let peripherals = centralManager.retrievePeripherals(withIdentifiers: [uuid])
                if let reusedPeripheral = peripherals.first {
                    peripheral = reusedPeripheral
                    deviceName = reusedPeripheral.name
                }
            }
            return
        }

        // create centralManager with a CBCentralManagerOptionRestoreIdentifierKey. This to ensure that iOS relaunches
        // the app whenever it's killed either due to a crash or due to lack of memory
        var restoreIdentifierKey: String

        if let deviceAddress = deviceAddress {
            trace(
                "in initialize, creating centralManager for peripheral with address %{public}@",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info,
                tracePeripheralIdentity(deviceAddress)
            )
            restoreIdentifierKey = "iAPS-Ottai-" + deviceAddress
        } else {
            trace(
                "in initialize, creating centralManager for new peripheral",
                log: log,
                category: ConstantsLog.categoryBlueToothTransmitter,
                type: .info
            )
            let randomPart = String((0 ..< 24).map { _ in
                "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".randomElement()! })
            restoreIdentifierKey = "iAPS-Ottai-" + randomPart
        }

        // A restore identifier requires the host process to declare the bluetooth-central
        // background mode; otherwise CBCentralManager throws (e.g. in a plain unit-test
        // runner). Without the key the manager still works, it just is not restored
        // after the process is killed.
        let hostAllowsStateRestoration = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String])?
            .contains("bluetooth-central") == true
        var options: [String: Any] = [CBCentralManagerOptionShowPowerAlertKey: true]
        if hostAllowsStateRestoration {
            options[CBCentralManagerOptionRestoreIdentifierKey] = restoreIdentifierKey
        }
        centralManager = CBCentralManager(delegate: self, queue: centralQueue, options: options)
    }

    // MARK: - enum's

    /// result of call to startscanning
    enum startScanningResult: Equatable {
        case success
        case alreadyScanning
        case poweredOff
        case alreadyConnected
        case connecting
        case unknown
        case unauthorized
        case nfcScanNeeded
        case other(reason: String)

        func description() -> String {
            switch self {
            case .success:
                return "success"
            case .alreadyScanning:
                return "alreadyScanning"
            case .poweredOff:
                return "poweredOff"
            case .alreadyConnected:
                return "alreadyConnected"
            case .connecting:
                return "connecting"
            case let .other(reason: reason):
                return "other reason : " + reason
            case .unknown:
                return "unknown"
            case .unauthorized:
                return "unauthorized"
            case .nfcScanNeeded:
                return "nfcScanNeeded"
            }
        }
    }

    enum DeviceAddressAndName {
        /// we already connected to the device so we should know the address and name
        case alreadyConnectedBefore(address: String, name: String?)
        /// we never connected to the device, so we don't know its name and address
        case notYetConnected(expectedName: String?)
    }
}
