import Foundation

public struct OttaiGlucoseReading: Equatable {
    /// Sensor record number — stable identity of the reading, used for de-duplication.
    public let dataNo: Int
    /// When the sample was collected.
    public let timeStamp: Date
    /// Glucose value in mg/dL, already calibrated by the cloud formula.
    public let glucoseLevelRaw: Double

    public init(dataNo: Int, timeStamp: Date, glucoseLevelRaw: Double) {
        self.dataNo = dataNo
        self.timeStamp = timeStamp
        self.glucoseLevelRaw = glucoseLevelRaw
    }
}

protocol OttaiTransmitterDelegate: AnyObject {
    /// New accepted readings, newest first. Called on the main queue.
    func ottaiTransmitter(
        _ transmitter: OttaiTransmitter,
        didReceiveGlucose readings: [OttaiGlucoseReading],
        sensorAge: TimeInterval?
    )

    /// The sensor reported (or confirmed) its activation time. Called on the main queue.
    func ottaiTransmitter(_ transmitter: OttaiTransmitter, didDetectNewSensor startDate: Date)
}
