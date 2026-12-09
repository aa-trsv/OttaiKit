import Foundation

enum OttaiBackfill {
    /// How far back the first backfill goes (24 h of one-minute records).
    static let initialBackfillRecords = 24 * 60

    /// Computes the history range to request at connection start.
    /// `liveDataNo` is the newest record number the sensor reports; `lastDataNo` is the newest
    /// one stored so far (0 or less = nothing known); `deliveredDataNo` is the saved mark of what
    /// the app already has. Nil when nothing is missing. The delivered mark also covers readings
    /// that were still in the start buffer when the app died. A sensor we know nothing about gets
    /// the last 24 h. That is also the most one start ever asks for.
    static func startupRange(liveDataNo: Int, lastDataNo: Int, deliveredDataNo: Int) -> (start: Int, count: Int)? {
        guard liveDataNo > 0 else { return nil }
        let oldest = max(0, liveDataNo - initialBackfillRecords)
        guard lastDataNo > 0 else { return (oldest, liveDataNo - oldest) }
        var basis = lastDataNo
        if deliveredDataNo > 0, deliveredDataNo < basis { basis = deliveredDataNo }
        let start = max(basis + 1, oldest)
        let count = liveDataNo - start
        return count > 0 ? (start, count) : nil
    }
}
