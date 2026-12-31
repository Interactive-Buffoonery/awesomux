extension UnicodeHygiene {
    /// Keep readable text around malformed bytes in process output and diagnostics.
    package static func repairedUTF8<Bytes: Collection>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        if let text = String(validating: bytes, as: UTF8.self) { return text }
        var decoder = UTF8()
        var iterator = bytes.makeIterator()
        var repaired = ""
        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): repaired.unicodeScalars.append(scalar)
            case .error: repaired.append("\u{FFFD}")
            case .emptyInput: return repaired
            }
        }
    }
}
