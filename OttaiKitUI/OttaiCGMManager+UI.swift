import Foundation
import HealthKit
import LoopKit
import LoopKitUI
import OttaiKit
import UIKit

public struct OttaiDeviceStatusHighlight: DeviceStatusHighlight, Equatable {
    public let localizedMessage: String
    public let imageName: String
    public let state: DeviceStatusHighlightState

    init(localizedMessage: String, imageName: String, state: DeviceStatusHighlightState) {
        self.localizedMessage = localizedMessage
        self.imageName = imageName
        self.state = state
    }
}

struct OttaiLifecycleProgress: DeviceLifecycleProgress {
    var percentComplete: Double
    var progressState: DeviceLifecycleProgressState
}

extension OttaiCGMManager: CGMManagerUI {
    public static var onboardingImage: UIImage? {
        UIImage(systemName: "sensor.tag.radiowaves.forward.fill")
    }

    public var smallImage: UIImage? {
        UIImage(systemName: "sensor.tag.radiowaves.forward.fill")
    }

    public static func setupViewController(
        bluetoothProvider _: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool,
        prefersToSkipUserInteraction _: Bool
    ) -> SetupUIResult<CGMManagerViewController, CGMManagerUI> {
        let vc = OttaiUICoordinator(
            colorPalette: colorPalette,
            displayGlucosePreference: displayGlucosePreference,
            allowDebugFeatures: allowDebugFeatures
        )
        return .userInteractionRequired(vc)
    }

    public func settingsViewController(
        bluetoothProvider _: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool
    ) -> CGMManagerViewController {
        OttaiUICoordinator(
            cgmManager: self,
            colorPalette: colorPalette,
            displayGlucosePreference: displayGlucosePreference,
            allowDebugFeatures: allowDebugFeatures
        )
    }

    public var cgmStatusHighlight: DeviceStatusHighlight? {
        if sensorHasEnded {
            return OttaiDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Sensor\nExpired", comment: "Ottai status highlight: sensor ended"),
                imageName: "clock",
                state: .critical
            )
        }
        if !isConnected {
            return OttaiDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Searching for\nSensor", comment: "Ottai status highlight: not connected"),
                imageName: "dot.radiowaves.left.and.right",
                state: .normalCGM
            )
        }
        if isWarmingUp {
            return OttaiDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Sensor\nWarmup", comment: "Ottai status highlight: warmup"),
                imageName: "clock",
                state: .normalCGM
            )
        }
        if let lastReading = lastReadingDate, lastReading.timeIntervalSinceNow < -15 * 60 {
            return OttaiDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Signal\nLoss", comment: "Ottai status highlight: signal loss"),
                imageName: "exclamationmark.circle.fill",
                state: .warning
            )
        }
        return nil
    }

    public var cgmStatusBadge: DeviceStatusBadge? { nil }

    public var cgmLifecycleProgress: DeviceLifecycleProgress? {
        guard let expiration = sessionExpiresAt else { return nil }
        let remaining = expiration.timeIntervalSinceNow
        if remaining <= 0 {
            return OttaiLifecycleProgress(percentComplete: 1, progressState: .critical)
        }
        guard let start = sessionStartDate else { return nil }
        let lifetime = expiration.timeIntervalSince(start)
        guard lifetime > 0, remaining < 24 * 3600 else { return nil }
        return OttaiLifecycleProgress(percentComplete: 1 - remaining / lifetime, progressState: .warning)
    }
}
