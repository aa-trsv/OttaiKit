import HealthKit
import LoopKit
import LoopKitUI
import OttaiKit
import SwiftUI

final class OttaiSettingsViewModel: ObservableObject {
    @Published var isConnected = false
    @Published var bluetoothStateDescription = ""
    @Published var sensorId = ""
    @Published var commandStatus = -1
    @Published var latestGlucoseText: String?
    @Published var latestGlucoseDate: Date?
    @Published var sessionStart: Date?
    @Published var sessionExpires: Date?
    @Published var sensorAgeText: String?
    @Published var isWarmingUp = false
    @Published var sensorHasEnded = false
    @Published var warmupMinutes: Int = 30

    @Published var isSignedIn = OttaiCloudService.isSignedIn
    @Published var accountLogin = OttaiCloudService.accountLogin
    @Published var hasMaterials = false
    @Published var readyForServerActivation = false
    @Published var busyMessage: String?
    @Published var errorMessage: String?

    // 30-day lifetime request
    @Published var lifetimeStatus: String?
    @Published var hasLifetimeIntent = false
    @Published var lifetimeAtMaximum = false

    // NFC wake (China / Syai sensors)
    @Published var nfcWakeMessage: String?
    @Published var nfcWakeInProgress = false
    private var nfcWake: OttaiNFCWake?

    let cgmManager: OttaiCGMManager
    private let displayGlucosePreference: DisplayGlucosePreference
    private let cloudQueue = DispatchQueue(label: "ru.artpancreas.OttaiKitUI.cloud", qos: .userInitiated)
    private var timer: Timer?

    init(cgmManager: OttaiCGMManager, displayGlucosePreference: DisplayGlucosePreference) {
        self.cgmManager = cgmManager
        self.displayGlucosePreference = displayGlucosePreference
        cgmManager.onStateDidChange = { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
        // countdowns (sensor age, expiry) tick on their own
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    deinit {
        timer?.invalidate()
    }

    func refresh() {
        let manager = cgmManager
        isConnected = manager.isConnected
        switch manager.bluetoothState {
        case .poweredOff:
            bluetoothStateDescription = NSLocalizedString("Bluetooth is off", comment: "Ottai settings: bluetooth off")
        case .unauthorized:
            bluetoothStateDescription = NSLocalizedString(
                "Bluetooth is not authorized",
                comment: "Ottai settings: bluetooth unauthorized"
            )
        default:
            bluetoothStateDescription = ""
        }
        sensorId = manager.sensorId ?? ""
        commandStatus = manager.sensorCommandStatus
        sensorHasEnded = manager.sensorHasEnded
        isWarmingUp = manager.isWarmingUp
        warmupMinutes = Int(manager.sensorWarmupDurationInMinutes ?? 30)
        sessionStart = manager.sessionStartDate
        sessionExpires = manager.sessionExpiresAt
        if let age = manager.sensorAge {
            let days = Int(age / 86400)
            let hours = Int(age.truncatingRemainder(dividingBy: 86400) / 3600)
            sensorAgeText = String(
                format: NSLocalizedString("%dd %dh", comment: "Ottai settings: sensor age format"),
                days,
                hours
            )
        } else {
            sensorAgeText = nil
        }
        if let mgdl = manager.latestGlucoseMgdl {
            latestGlucoseText = displayGlucosePreference
                .format(HKQuantity(
                    unit: HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci)),
                    doubleValue: mgdl
                ))
            latestGlucoseDate = manager.lastReadingDate
        } else {
            latestGlucoseText = nil
            latestGlucoseDate = nil
        }
        hasMaterials = sensorId.isEmpty ? false : OttaiCloudService.hasMaterials(cloudId: sensorId)
        readyForServerActivation = sensorId.isEmpty ? false :
            (
                OttaiCloudService.hasPendingBind(cloudId: sensorId) || OttaiCloudService
                    .isReadyForServerActivation(cloudId: sensorId)
            )
        isSignedIn = OttaiCloudService.isSignedIn
        accountLogin = OttaiCloudService.accountLogin
        lifetimeStatus = cgmManager.lifetimeStatus
        hasLifetimeIntent = cgmManager.hasLifetimeIntent
        lifetimeAtMaximum = cgmManager.lifetimeAtMaximum
    }

    var commandStatusText: String {
        switch commandStatus {
        case 3: return NSLocalizedString("Running", comment: "Ottai settings: sensor running")
        case 4...: return NSLocalizedString("Ended", comment: "Ottai settings: sensor ended")
        case 0 ... 2: return NSLocalizedString("Not started", comment: "Ottai settings: sensor not started")
        default: return NSLocalizedString("Unknown", comment: "Ottai settings: sensor state unknown")
        }
    }

    /// Activation makes sense only for a sensor that is not running and not ended.
    var canActivate: Bool {
        (0 ... 2).contains(commandStatus) || (commandStatus == -1 && (readyForServerActivation || !hasMaterials))
    }

    func startSensor() {
        cgmManager.startSensor()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
    }

    /// "Request 30 days total" — extends the running sensor's lifetime and verifies it.
    func requestLifetimeExtension() {
        cgmManager.extendActiveSensorLifetime()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
    }

    var nfcWakeRequired: Bool { cgmManager.nfcWakeRequired }

    /// Applies the NFC RF field to wake a CN / Syai sensor. The result is only an
    /// observation — wake and activation are confirmed over Bluetooth afterwards.
    func startNFCWake() {
        guard nfcWake == nil else { return }
        nfcWakeMessage = nil
        let wake = OttaiNFCWake()
        nfcWake = wake
        wake.start(
            apiBase: cgmManager.cloudApiBase,
            isOwnerCurrent: { [weak self] in self?.nfcWake === wake },
            onReaderReady: { [weak self] in
                self?.nfcWakeInProgress = true
            },
            completion: { [weak self] outcome in
                guard let self = self, self.nfcWake === wake else { return }
                self.nfcWake = nil
                self.nfcWakeInProgress = false
                self.nfcWakeMessage = outcome.message
            }
        )
    }

    func fetchMaterials() {
        let id = sensorId
        guard !id.isEmpty else { return }
        busy(NSLocalizedString("Fetching…", comment: "Ottai settings: fetching materials"))
        cloudQueue.async {
            let result = OttaiCloudService.fetchMaterials(cloudId: id)
            DispatchQueue.main.async {
                self.idle()
                if case let .failed(reason) = result {
                    self.errorMessage = reason
                }
                self.refresh()
            }
        }
    }

    func signOut() {
        cloudQueue.async {
            OttaiCloudService.logout()
            DispatchQueue.main.async { self.refresh() }
        }
    }

    private func busy(_ message: String) {
        busyMessage = message
        errorMessage = nil
    }

    private func idle() {
        busyMessage = nil
    }
}

struct OttaiSettingsView: View {
    @ObservedObject var viewModel: OttaiSettingsViewModel
    var didFinish: () -> Void
    var deleteCGM: () -> Void

    @State private var showDeleteConfirmation = false
    @State private var showActivateConfirmation = false
    @State private var showLifetimeConfirmation = false

    var body: some View {
        Form {
            Section(header: Text(LocalizedString("Status", comment: "Ottai settings: status section"))) {
                HStack {
                    Text(LocalizedString("Connection", comment: "Ottai settings: connection"))
                    Spacer()
                    Text(
                        viewModel.isConnected
                            ? LocalizedString("Connected", comment: "Ottai settings: connected")
                            : LocalizedString("Searching…", comment: "Ottai settings: searching")
                    )
                    .foregroundColor(.secondary)
                }
                if !viewModel.bluetoothStateDescription.isEmpty {
                    Text(viewModel.bluetoothStateDescription).foregroundColor(.red)
                }
                HStack {
                    Text(LocalizedString("Sensor", comment: "Ottai settings: sensor state"))
                    Spacer()
                    Text(viewModel.commandStatusText).foregroundColor(.secondary)
                }
                if viewModel.isWarmingUp {
                    Text(String(
                        format: NSLocalizedString("Warming up (about %d min)", comment: "Ottai settings: warmup"),
                        viewModel.warmupMinutes
                    ))
                        .foregroundColor(.secondary)
                }
                if let glucose = viewModel.latestGlucoseText {
                    HStack {
                        Text(LocalizedString("Latest Glucose", comment: "Ottai settings: latest glucose"))
                        Spacer()
                        Text(glucose).foregroundColor(.secondary)
                    }
                }
            }

            Section(header: Text(LocalizedString("Session", comment: "Ottai settings: session section"))) {
                if let start = viewModel.sessionStart {
                    HStack {
                        Text(LocalizedString("Started", comment: "Ottai settings: session start"))
                        Spacer()
                        Text(start, style: .date).foregroundColor(.secondary)
                    }
                }
                if let age = viewModel.sensorAgeText {
                    HStack {
                        Text(LocalizedString("Age", comment: "Ottai settings: sensor age"))
                        Spacer()
                        Text(age).foregroundColor(.secondary)
                    }
                }
                if let expires = viewModel.sessionExpires {
                    HStack {
                        Text(LocalizedString("Expires", comment: "Ottai settings: session expiry"))
                        Spacer()
                        Text(expires, style: .date).foregroundColor(.secondary)
                    }
                }
                if viewModel.sessionStart == nil {
                    Text(LocalizedString("No confirmed session yet.", comment: "Ottai settings: no session"))
                        .foregroundColor(.secondary)
                }
            }

            Section(header: Text(LocalizedString("Sensor Setup", comment: "Ottai settings: setup section"))) {
                if !viewModel.hasMaterials {
                    Button(LocalizedString("Fetch Sensor from Cloud", comment: "Ottai settings: fetch materials")) {
                        viewModel.fetchMaterials()
                    }
                    .disabled(!viewModel.isSignedIn || viewModel.busyMessage != nil)
                    if viewModel.readyForServerActivation {
                        Text(LocalizedString(
                            "New sensor checked ✓ — its keys arrive with activation.",
                            comment: "Ottai settings: ready for server activation"
                        ))
                            .foregroundColor(.secondary)
                    }
                }
                Button(LocalizedString("Start / Activate Sensor", comment: "Ottai settings: activate")) {
                    showActivateConfirmation = true
                }
                .disabled(!viewModel.canActivate || viewModel.busyMessage != nil)
                .confirmationDialog(
                    LocalizedString(
                        "Activate the sensor? This cannot be undone.",
                        comment: "Ottai settings: activate confirmation"
                    ),
                    isPresented: $showActivateConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(LocalizedString("Activate", comment: "Ottai settings: confirm activate"), role: .destructive) {
                        viewModel.startSensor()
                    }
                    Button(LocalizedString("Cancel", comment: "Ottai settings: cancel"), role: .cancel) {}
                }
                // The sensor already reported the longest lifetime the app can ask for, so the
                // request would only write the same value back. A saved request still needs its
                // read-back, so the button stays while an intent is pending.
                if !viewModel.lifetimeAtMaximum || viewModel.hasLifetimeIntent {
                Button(
                    viewModel.hasLifetimeIntent
                        ? LocalizedString("Read Lifetime Request Result", comment: "Ottai settings: read lifetime result")
                        : LocalizedString("Request 30 Days Total", comment: "Ottai settings: request 30 days")
                ) {
                    showLifetimeConfirmation = true
                }
                .disabled(viewModel.commandStatus != 3 || viewModel.busyMessage != nil)
                .confirmationDialog(
                    viewModel.hasLifetimeIntent
                        ? LocalizedString(
                            "Read the previous lifetime request result without sending another write.",
                            comment: "Ottai settings: lifetime read-back confirmation"
                        )
                        : LocalizedString(
                            "Request a total lifetime of 30 days from this sensor's original activation. This does not add 30 more days. The app will read the parameter back and check that the sensor remains active. Continued readings beyond its original expiry are unverified. No activation or clock reset is sent.",
                            comment: "Ottai settings: lifetime request confirmation"
                        ),
                    isPresented: $showLifetimeConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(
                        viewModel.hasLifetimeIntent
                            ? LocalizedString("Read Result", comment: "Ottai settings: confirm read lifetime")
                            : LocalizedString("Request and Verify", comment: "Ottai settings: confirm lifetime request")
                    ) {
                        viewModel.requestLifetimeExtension()
                    }
                    Button(LocalizedString("Cancel", comment: "Ottai settings: cancel"), role: .cancel) {}
                }
                }
                if let status = viewModel.lifetimeStatus {
                    Text(status)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if viewModel.nfcWakeRequired {
                    Button(LocalizedString("Wake Sensor with NFC", comment: "Ottai settings: nfc wake")) {
                        viewModel.startNFCWake()
                    }
                    .disabled(viewModel.nfcWakeInProgress)
                    if viewModel.nfcWakeInProgress {
                        HStack {
                            ProgressView()
                            Text(LocalizedString("Hold the iPhone near the sensor…", comment: "Ottai settings: nfc in progress"))
                                .foregroundColor(.secondary)
                        }
                    }
                    if let message = viewModel.nfcWakeMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
            }

            Section(header: Text(LocalizedString("Account", comment: "Ottai settings: account section"))) {
                HStack {
                    Text(LocalizedString("Ottai / Syai Cloud", comment: "Ottai settings: cloud account"))
                    Spacer()
                    Text(
                        viewModel.isSignedIn
                            ? viewModel.accountLogin
                            : LocalizedString("Signed out", comment: "Ottai settings: signed out")
                    )
                    .foregroundColor(.secondary)
                }
                if viewModel.isSignedIn {
                    Button(LocalizedString("Sign Out", comment: "Ottai settings: sign out"), role: .destructive) {
                        viewModel.signOut()
                    }
                }
            }

            Section(
                header: Text(LocalizedString("Diagnostics", comment: "Ottai settings: diagnostics section")),
                footer: Text(LocalizedString(
                    "Recent Bluetooth events of the sensor driver. Kept in memory until the app restarts.",
                    comment: "Ottai settings: diagnostics footer"
                ))
            ) {
                NavigationLink(LocalizedString("Bluetooth Log", comment: "Ottai settings: bluetooth log")) {
                    OttaiDiagnosticLogView()
                }
            }

            if let busy = viewModel.busyMessage {
                Section {
                    HStack {
                        ProgressView()
                        Text(busy).foregroundColor(.secondary)
                    }
                }
            }
            if let error = viewModel.errorMessage {
                Section {
                    Text(error).foregroundColor(.red)
                }
            }

            Section {
                Button(LocalizedString("Delete CGM", comment: "Ottai settings: delete"), role: .destructive) {
                    showDeleteConfirmation = true
                }
                .confirmationDialog(
                    LocalizedString("Delete this CGM and forget the sensor?", comment: "Ottai settings: delete confirmation"),
                    isPresented: $showDeleteConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(LocalizedString("Delete", comment: "Ottai settings: confirm delete"), role: .destructive) {
                        deleteCGM()
                    }
                    Button(LocalizedString("Cancel", comment: "Ottai settings: cancel"), role: .cancel) {}
                }
            }
        }
        .navigationTitle(LocalizedString("Ottai / Syai CGM", comment: "Ottai settings title"))
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(LocalizedString("Done", comment: "Ottai settings: done")) { didFinish() }
            }
        }
    }
}

/// Live view of `OttaiDiagnosticLog`, newest message first.
struct OttaiDiagnosticLogView: View {
    @State private var lines: [String] = []

    private let refreshTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        List {
            if lines.isEmpty {
                Text(LocalizedString("No events yet.", comment: "Ottai log: empty"))
                    .foregroundColor(.secondary)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(.caption2, design: .monospaced))
                    .textSelection(.enabled)
            }
        }
        .listStyle(.plain)
        .navigationTitle(LocalizedString("Bluetooth Log", comment: "Ottai log title"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(LocalizedString("Clear", comment: "Ottai log: clear")) {
                    OttaiDiagnosticLog.clear()
                    reload()
                }
                Button(LocalizedString("Copy", comment: "Ottai log: copy")) {
                    UIPasteboard.general.string = OttaiDiagnosticLog.snapshot().joined(separator: "\n")
                }
            }
        }
        .onAppear(perform: reload)
        .onReceive(refreshTimer) { _ in reload() }
    }

    private func reload() {
        let newest = Array(OttaiDiagnosticLog.snapshot().reversed())
        if newest != lines { lines = newest }
    }
}
