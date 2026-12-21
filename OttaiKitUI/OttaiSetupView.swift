import AVFoundation
import LoopKit
import LoopKitUI
import OttaiKit
import SwiftUI
import UIKit

final class OttaiSetupViewModel: ObservableObject {
    enum MaterialsState: Equatable {
        case unknown
        case fetching
        case saved
        case readyForServerActivation
        case failed(String)
    }

    @Published var region: OttaiRegion {
        didSet { OttaiCloudService.region = region }
    }

    // account
    @Published var isSignedIn = OttaiCloudService.isSignedIn
    @Published var accountLogin = OttaiCloudService.accountLogin
    @Published var phone = OttaiCloudService.accountLogin
    @Published var smsCode = ""
    @Published var email = OttaiCloudService.accountLogin
    @Published var password = ""
    @Published var busyMessage: String?
    @Published var errorMessage: String?

    // sensor
    @Published var cloudId = "" {
        didSet {
            if let previous = OttaiCloudService.sensorIdFromBox(oldValue), previous != sensorId {
                selectedPeripheral = nil
            }
            refreshMaterialsState()
        }
    }
    @Published var materialsState: MaterialsState = .unknown
    @Published var accountSensors: [OttaiAccountSensorInfo] = []
    @Published var showingSensorPicker = false
    @Published var showingScanner = false

    // bluetooth scan
    @Published var isScanning = false
    @Published var discoveredDevices: [DiscoveredOttaiSensor] = []
    @Published var selectedPeripheral: DiscoveredOttaiSensor?

    @Published var previousBinding: OttaiCloudService.PreviousBinding?

    private var smsRequestId: String?
    private let cloudQueue = DispatchQueue(label: "ru.artpancreas.OttaiKitUI.cloud", qos: .userInitiated)
    private let cgmManager: OttaiCGMManager

    init(cgmManager: OttaiCGMManager) {
        self.cgmManager = cgmManager
        region = OttaiCloudService.region
        cgmManager.onStateDidChange = { [weak self] in
            DispatchQueue.main.async { self?.refreshScanState() }
        }
    }

    private func refreshScanState() {
        isScanning = cgmManager.isScanningForDevices
        discoveredDevices = cgmManager.discoveredDevices
        if let selected = selectedPeripheral,
           !discoveredDevices.contains(where: { $0.peripheralIdentifier == selected.peripheralIdentifier }),
           !isScanning
        {
            selectedPeripheral = nil
        }
    }

    func startScan() {
        selectedPeripheral = nil
        cgmManager.startScanForDevices()
        refreshScanState()
    }

    func selectPeripheral(_ device: DiscoveredOttaiSensor) {
        selectedPeripheral = device
    }

    /// Hands the chosen sensor to the manager and starts the Bluetooth connection.
    func finishSetup() {
        guard canUseSensor, let canonical = sensorId else { return }
        if let peripheral = selectedPeripheral {
            cgmManager.startSensorConnection(
                sensorId: canonical,
                deviceAddress: peripheral.peripheralIdentifier.uuidString,
                deviceName: peripheral.name.isEmpty ? nil : peripheral.name
            )
        } else {
            cgmManager.startSensorConnection(sensorId: canonical)
        }
    }

    var sensorId: String? { OttaiCloudService.sensorIdFromBox(cloudId) }
    var cloudIdValid: Bool { sensorId != nil }

    var canUseSensor: Bool {
        cloudIdValid && (materialsState == .saved || materialsState == .readyForServerActivation)
    }

    // MARK: - account actions

    func sendSmsCode() {
        let phone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !phone.isEmpty else { return }
        busy("Sending code…")
        cloudQueue.async {
            let result = OttaiCloudService.requestSmsCode(phone: phone)
            DispatchQueue.main.async {
                self.idle()
                switch result {
                case let .success(requestId):
                    self.smsRequestId = requestId
                case let .failure(error):
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func signInWithSms() {
        guard let requestId = smsRequestId, !smsCode.isEmpty else { return }
        busy("Signing in…")
        cloudQueue.async {
            let result = OttaiCloudService.smsLogin(phone: self.phone, code: self.smsCode, requestId: requestId)
            DispatchQueue.main.async { self.finishSignIn(result) }
        }
    }

    func signInWithPassword() {
        guard !email.isEmpty, !password.isEmpty else { return }
        busy("Signing in…")
        let email = email, password = password
        cloudQueue.async {
            let result = OttaiCloudService.mailLogin(email: email, password: password)
            DispatchQueue.main.async { self.finishSignIn(result) }
        }
    }

    private func finishSignIn(_ result: Result<Void, Error>) {
        idle()
        switch result {
        case .success:
            isSignedIn = OttaiCloudService.isSignedIn
            accountLogin = OttaiCloudService.accountLogin
            password = ""
            smsCode = ""
        case let .failure(error):
            errorMessage = error.localizedDescription
        }
    }

    func signOut() {
        cloudQueue.async {
            OttaiCloudService.logout()
            DispatchQueue.main.async {
                self.isSignedIn = false
                self.accountLogin = ""
            }
        }
    }

    // MARK: - sensor actions

    func loadAccountSensors() {
        guard isSignedIn else { return }
        busy("Loading sensors…")
        cloudQueue.async {
            let result = OttaiCloudService.accountSensors()
            DispatchQueue.main.async {
                self.idle()
                switch result {
                case let .success(sensors):
                    self.accountSensors = sensors
                    self.showingSensorPicker = true
                case let .failure(error):
                    self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func selectAccountSensor(_ sensor: OttaiAccountSensorInfo) {
        cloudId = sensor.mac
        showingSensorPicker = false
    }

    func refreshMaterialsState() {
        guard let id = sensorId else { materialsState = .unknown
            return }
        if OttaiCloudService.hasMaterials(cloudId: id) {
            materialsState = .saved
        } else if OttaiCloudService.hasPendingBind(cloudId: id) || OttaiCloudService.isReadyForServerActivation(cloudId: id) {
            materialsState = .readyForServerActivation
        } else {
            materialsState = .unknown
        }
    }

    func checkNewSensor() {
        guard let id = sensorId, region == .global, isSignedIn, busyMessage == nil else { return }
        busy("Checking the new sensor…")
        cloudQueue.async {
            let result = OttaiCloudService.checkNewGlobalSensor(id)
            DispatchQueue.main.async {
                self.idle()
                guard self.sensorId == id, self.region == .global else { return }
                switch result {
                case .ready: self.refreshMaterialsState()
                case let .previousBinding(binding): self.previousBinding = binding
                case let .failed(reason): self.materialsState = .failed(reason)
                }
            }
        }
    }

    func releasePreviousSensor(_ binding: OttaiCloudService.PreviousBinding) {
        guard sensorId == binding.newId, region == .global, isSignedIn, busyMessage == nil else { return }
        busy("Checking the previous binding…")
        cloudQueue.async {
            let result = binding.release()
            DispatchQueue.main.async {
                self.idle()
                switch result {
                case .success: self.refreshMaterialsState()
                case let .failure(error): self.errorMessage = error.localizedDescription
                }
            }
        }
    }

    func fetchMaterials() {
        guard let id = sensorId else {
            errorMessage = NSLocalizedString("Enter the sensor's Cloud ID (MAC) first.", comment: "Ottai setup: missing cloud id")
            return
        }
        materialsState = .fetching
        cloudQueue.async {
            let result = OttaiCloudService.fetchMaterials(cloudId: id)
            DispatchQueue.main.async {
                switch result {
                case .saved:
                    self.materialsState = .saved
                case .readyForServerActivation:
                    self.materialsState = .readyForServerActivation
                case let .failed(reason):
                    self.materialsState = .failed(reason)
                }
            }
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

struct OttaiSetupView: View {
    @ObservedObject var viewModel: OttaiSetupViewModel
    var didFinish: () -> Void
    var didCancel: () -> Void
    @State private var confirmNewSensor = false

    var body: some View {
        Form {
            Section(header: Text(LocalizedString("Account", comment: "Ottai setup: account section"))) {
                Picker(LocalizedString("Region", comment: "Ottai setup: region picker"), selection: $viewModel.region) {
                    ForEach(OttaiRegion.allCases) { region in
                        Text(region.rawValue).tag(region)
                    }
                }
                if viewModel.isSignedIn {
                    HStack {
                        Text(LocalizedString("Signed in", comment: "Ottai setup: signed in"))
                        Spacer()
                        Text(viewModel.accountLogin).foregroundColor(.secondary)
                    }
                    Button(LocalizedString("Sign Out", comment: "Ottai setup: sign out"), role: .destructive) {
                        viewModel.signOut()
                    }
                } else if viewModel.region.usesSms {
                    TextField(LocalizedString("Phone number (China +86)", comment: "Ottai setup: phone"), text: $viewModel.phone)
                        .keyboardType(.phonePad)
                    Button(LocalizedString("Send Code", comment: "Ottai setup: send sms code")) {
                        viewModel.sendSmsCode()
                    }
                    .disabled(viewModel.busyMessage != nil)
                    SecureField(LocalizedString("SMS code", comment: "Ottai setup: sms code"), text: $viewModel.smsCode)
                        .keyboardType(.numberPad)
                    Button(LocalizedString("Sign In", comment: "Ottai setup: sign in")) {
                        viewModel.signInWithSms()
                    }
                    .disabled(viewModel.busyMessage != nil || viewModel.smsCode.isEmpty)
                } else {
                    TextField(LocalizedString("Email", comment: "Ottai setup: email"), text: $viewModel.email)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField(LocalizedString("Password", comment: "Ottai setup: password"), text: $viewModel.password)
                    Button(LocalizedString("Sign In", comment: "Ottai setup: sign in")) {
                        viewModel.signInWithPassword()
                    }
                    .disabled(viewModel.busyMessage != nil || viewModel.email.isEmpty || viewModel.password.isEmpty)
                }
            }

            Section(header: Text(LocalizedString("Sensor", comment: "Ottai setup: sensor section"))) {
                TextField(LocalizedString("Sensor ID or QR text from the box", comment: "Ottai setup: cloud id"), text: $viewModel.cloudId)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                if let id = viewModel.sensorId, id != viewModel.cloudId {
                    Text(id).font(.caption)
                }
                Button(LocalizedString("Choose Sensor from Account", comment: "Ottai setup: choose from account")) {
                    viewModel.loadAccountSensors()
                }
                .disabled(!viewModel.isSignedIn || viewModel.busyMessage != nil)
                Button(LocalizedString("Scan QR Code from Box", comment: "Ottai setup: scan the box code")) {
                    viewModel.showingScanner = true
                }
                .sheet(isPresented: $viewModel.showingScanner) {
                    OttaiScanSheet(
                        onFound: { id in
                            viewModel.cloudId = id
                            viewModel.showingScanner = false
                        },
                        onCancel: { viewModel.showingScanner = false }
                    )
                }
            }

            Section(
                header: Text(LocalizedString("Nearby Sensors", comment: "Ottai setup: scan section")),
                footer: Text(LocalizedString(
                    "Scanning finds the sensor over Bluetooth and connects straight to it. The Cloud ID still comes from the account list or the sensor box.",
                    comment: "Ottai setup: scan footer"
                ))
            ) {
                Button(
                    viewModel.isScanning
                        ? LocalizedString("Scanning…", comment: "Ottai setup: scanning")
                        : LocalizedString("Scan for Sensors", comment: "Ottai setup: scan")
                ) {
                    viewModel.startScan()
                }
                .disabled(viewModel.isScanning)

                ForEach(viewModel.discoveredDevices, id: \.peripheralIdentifier) { device in
                    Button {
                        viewModel.selectPeripheral(device)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(
                                    device.name.isEmpty
                                        ? LocalizedString("Unnamed sensor", comment: "Ottai setup: unnamed sensor")
                                        : device.name
                                )
                                Text(device.peripheralIdentifier.uuidString)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if viewModel.selectedPeripheral?.peripheralIdentifier == device.peripheralIdentifier {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                    .foregroundColor(.primary)
                }

                if viewModel.isScanning {
                    HStack {
                        ProgressView()
                        Text(LocalizedString("Looking for Ottai / Syai sensors…", comment: "Ottai setup: scanning in progress"))
                            .foregroundColor(.secondary)
                    }
                } else if viewModel.discoveredDevices.isEmpty {
                    Text(LocalizedString("No sensors found yet.", comment: "Ottai setup: nothing found"))
                        .foregroundColor(.secondary)
                }
            }

            Section(
                header: Text(LocalizedString("Bluetooth Keys", comment: "Ottai setup: materials section")),
                footer: Text(materialsFooter)
            ) {
                if viewModel.region == .global && viewModel.isSignedIn && !viewModel.canUseSensor {
                    Button(LocalizedString("Check New Global Sensor", comment: "Ottai setup: verify new sensor")) {
                        confirmNewSensor = true
                    }
                    .disabled(!viewModel.cloudIdValid)
                    .confirmationDialog("Check this unused sensor with Ottai Global?", isPresented: $confirmNewSensor,
                                        titleVisibility: .visible) {
                        Button("Check sensor") { viewModel.checkNewSensor() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Sensor ID: \(viewModel.sensorId ?? ""). Bluetooth connection and activation follow separately.")
                    }
                }
                Button(viewModel.region == .global
                    ? LocalizedString("Restore Already Activated Sensor", comment: "Ottai setup: restore existing sensor")
                    : LocalizedString("Fetch Sensor from Cloud", comment: "Ottai setup: fetch materials")) {
                    viewModel.fetchMaterials()
                }
                .disabled(!viewModel.cloudIdValid || !viewModel.isSignedIn || viewModel.materialsState == .fetching)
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
                Button(LocalizedString("Connect and Use Sensor", comment: "Ottai setup: finish")) {
                    viewModel.finishSetup()
                    didFinish()
                }
                .disabled(!viewModel.canUseSensor)
                Button(LocalizedString("Cancel", comment: "Ottai setup: cancel")) {
                    didCancel()
                }
            }
        }
        .disabled(viewModel.busyMessage != nil || viewModel.materialsState == .fetching)
        .alert("Previous sensor is still linked", isPresented: Binding(
            get: { viewModel.previousBinding != nil },
            set: { if !$0 { viewModel.previousBinding = nil } }
        ), presenting: viewModel.previousBinding) { binding in
            Button("Unlink previous sensor", role: .destructive) { viewModel.releasePreviousSensor(binding) }
            Button("Cancel", role: .cancel) {}
        } message: { binding in
            Text("Unlink \(binding.previousId) only if you have finished using it. This can permanently end its cloud binding. Then check the new sensor \(binding.newId) again.")
        }
        .navigationTitle(LocalizedString("Ottai / Syai CGM", comment: "Ottai setup title"))
        .sheet(isPresented: $viewModel.showingSensorPicker) {
            NavigationView {
                List(viewModel.accountSensors) { sensor in
                    Button {
                        viewModel.selectAccountSensor(sensor)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sensor.mac)
                            if !sensor.serialNumber.isEmpty {
                                Text("SN: \(sensor.serialNumber)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            HStack(spacing: 4) {
                                Text(
                                    sensor.boundToAccount
                                        ? LocalizedString("Linked to account", comment: "Ottai sensor picker: bound")
                                        : LocalizedString("Account history", comment: "Ottai sensor picker: not bound")
                                )
                                if let activatedAt = sensor.activatedAt {
                                    Text("·")
                                    Text(activatedAt, style: .date)
                                    Text(activatedAt, style: .time)
                                }
                            }
                            .font(.caption)
                            .foregroundColor(.secondary)
                        }
                    }
                }
                .navigationTitle(LocalizedString("Account Sensors", comment: "Ottai sensor picker title"))
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(LocalizedString("Cancel", comment: "Ottai sensor picker: cancel")) {
                            viewModel.showingSensorPicker = false
                        }
                    }
                }
            }
        }
    }

    private var materialsFooter: String {
        switch viewModel.materialsState {
        case .unknown:
            return NSLocalizedString(
                "The keys come from your Ottai/Syai cloud account. A sensor that is already running can be used without activation.",
                comment: "Ottai setup: materials unknown"
            )
        case .fetching:
            return NSLocalizedString("Fetching…", comment: "Ottai setup: fetching materials")
        case .saved:
            return NSLocalizedString("Materials present ✓", comment: "Ottai setup: materials saved")
        case .readyForServerActivation:
            return NSLocalizedString(
                "New sensor checked ✓ — put the sensor on and activate it from the CGM settings after connecting.",
                comment: "Ottai setup: ready for server activation"
            )
        case let .failed(reason):
            return reason
        }
    }
}

// MARK: - Sensor box scanning

/// Reads the code printed on the sensor box. QR and Data Matrix carry the GS1 serial;
/// the text itself is parsed by `OttaiCloudService.sensorIdFromBox`.
final class OttaiCodeScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onText: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    private let sessionQueue = DispatchQueue(label: "ru.artpancreas.OttaiKitUI.scanner")

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        output.metadataObjectTypes = [.qr, .dataMatrix, .pdf417, .aztec, .code128, .ean13]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(layer)
        preview = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let session = self.session
        sessionQueue.async { if !session.isRunning { session.startRunning() } }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let session = self.session
        sessionQueue.async { if session.isRunning { session.stopRunning() } }
    }

    func metadataOutput(
        _: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from _: AVCaptureConnection
    ) {
        for object in metadataObjects {
            guard let code = object as? AVMetadataMachineReadableCodeObject,
                  let text = code.stringValue, !text.isEmpty else { continue }
            onText?(text)
            return
        }
    }
}

struct OttaiCodeScannerPreview: UIViewControllerRepresentable {
    let onText: (String) -> Void

    func makeUIViewController(context _: Context) -> OttaiCodeScannerController {
        let controller = OttaiCodeScannerController()
        controller.onText = onText
        return controller
    }

    func updateUIViewController(_: OttaiCodeScannerController, context _: Context) {}
}

/// Sheet over the sensor field: camera, prompt, and whatever the code turned out to be.
struct OttaiScanSheet: View {
    let onFound: (String) -> Void
    let onCancel: () -> Void

    @State private var status = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var unreadable = false

    var body: some View {
        NavigationView {
            ZStack {
                Color.black.ignoresSafeArea()
                if status == .authorized {
                    OttaiCodeScannerPreview { text in handle(text) }
                        .ignoresSafeArea(edges: .bottom)
                }
                VStack(spacing: 20) {
                    Spacer()
                    OttaiBoxHint()
                    Text(message)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                        .padding()
                        .background(Color.black.opacity(0.65))
                        .cornerRadius(12)
                        .padding(.horizontal, 24)
                        .padding(.bottom, 48)
                }
            }
            .navigationTitle(LocalizedString("Sensor QR Code", comment: "Ottai scanner: title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedString("Cancel", comment: "Ottai scanner: cancel")) { onCancel() }
                }
            }
        }
        .onAppear(perform: requestAccess)
    }

    private var message: String {
        guard status == .authorized else {
            return LocalizedString(
                "Camera access is off. Turn it on for iAPS in the iOS settings.",
                comment: "Ottai scanner: camera denied"
            )
        }
        if unreadable {
            return LocalizedString(
                "This code has no sensor ID. Scan the code printed on the sensor box.",
                comment: "Ottai scanner: wrong code"
            )
        }
        return LocalizedString(
            "Point the camera at the QR code on the sensor box",
            comment: "Ottai scanner: prompt"
        )
    }

    private func requestAccess() {
        guard status == .notDetermined else { return }
        AVCaptureDevice.requestAccess(for: .video) { granted in
            DispatchQueue.main.async { status = granted ? .authorized : .denied }
        }
    }

    private func handle(_ text: String) {
        guard let id = OttaiCloudService.sensorIdFromBox(text) else {
            unreadable = true
            return
        }
        onFound(id)
    }
}

/// Schematic of the sensor box: the label and the square code printed on it.
/// Drawn with shapes so the framework needs no image resources.
struct OttaiBoxHint: View {
    private let ink = Color.white.opacity(0.75)

    var body: some View {
        ZStack {
            Capsule()
                .strokeBorder(ink, lineWidth: 1)
                .frame(width: 224, height: 104)
            RoundedRectangle(cornerRadius: 4)
                .strokeBorder(ink, lineWidth: 1)
                .frame(width: 150, height: 58)
                .offset(x: 8)
            VStack(alignment: .leading, spacing: 6) {
                bar(54)
                bar(64)
                bar(38)
            }
            .offset(x: -30)
            code
                .offset(x: 50)
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                .frame(width: 52, height: 52)
                .offset(x: 50)
        }
        .frame(width: 236, height: 116)
    }

    private func bar(_ width: CGFloat) -> some View {
        Capsule().fill(ink).frame(width: width, height: 4)
    }

    private var code: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 2)
                .fill(Color.white.opacity(0.9))
                .frame(width: 38, height: 38)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    finder
                    Spacer()
                    finder
                }
                Spacer()
                HStack(spacing: 0) {
                    finder
                    Spacer()
                    Rectangle().fill(Color.black.opacity(0.8)).frame(width: 4, height: 4)
                }
            }
            .frame(width: 30, height: 30)
        }
    }

    private var finder: some View {
        Rectangle()
            .fill(Color.black.opacity(0.8))
            .frame(width: 9, height: 9)
    }
}
