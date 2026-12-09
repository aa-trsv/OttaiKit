import LoopKitUI
import os.log
import OttaiKit
import OttaiKitUI

class OttaiPlugin: NSObject, CGMManagerUIPlugin {
    private let log = OSLog(subsystem: "ru.artpancreas.OttaiPlugin", category: "OttaiPlugin")

    public var cgmManagerType: CGMManagerUI.Type? {
        OttaiCGMManager.self
    }

    override init() {
        super.init()
        log.default("Instantiated")
    }
}
