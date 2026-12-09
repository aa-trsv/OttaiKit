import Foundation

extension Data {
    private static let hexAlphabet = Array("0123456789abcdef".unicodeScalars)

    /// convert to hex encoded string
    func hexEncodedString() -> String {
        String(reduce(into: "".unicodeScalars) { result, value in
            result.append(Data.hexAlphabet[Int(value / 16)])
            result.append(Data.hexAlphabet[Int(value % 16)])
        })
    }
}
