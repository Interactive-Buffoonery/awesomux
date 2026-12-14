import AwesoMuxBridgeProtocol
import Foundation
import SecureFileIO
@testable import AwesoMuxCore

@main struct RuntimeComparison {
    static func main() throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        let sample = String(repeating: "abcdefghijk", count: 369) + "é"
        let records = (0..<9300).map { #"{"type":"user","message":{"content":"\#($0) \#(sample)"}}"# }
        try Data(records.joined(separator: "\n").utf8).write(to: url)
        let handle = try SecureFileReader.open(at: url)
        let transcript = AgentTranscript(agentKind: .claudeCode, sessionID: "fixture", handle: handle)
        let clock = ContinuousClock()
        var previous = ""
        var timings: [Bool: [Double]] = [:]
        for iteration in 0..<4 {
            for original in (iteration.isMultiple(of: 2) ? [true, false] : [false, true]) {
                let start = clock.now
                let text =
                    try original
                    ? BaselineTranscriptRenderer.render(transcript, chrome: .unlocalizedFallback(agentKind: .claudeCode)).get()
                    : AgentTranscriptRenderer.render(transcript, chrome: .unlocalizedFallback(agentKind: .claudeCode)).get()
                let elapsed = start.duration(to: clock.now)
                let parts = elapsed.components
                timings[original, default: []].append(Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
                print("RENDER original=\(original) run=\(iteration) input=\(handle.size) output=\(text.utf8.count) time=\(elapsed)")
                precondition(text.contains("9299 abcdef"))
                if !previous.isEmpty { precondition(text.utf8.elementsEqual(previous.utf8)) }
                previous = text
            }
        }
        func median(_ samples: [Double]) -> Double {
            let sorted = samples.sorted()
            return (sorted[1] + sorted[2]) / 2
        }
        let before = median(timings[true, default: []])
        let after = median(timings[false, default: []])
        print("Byte-identical output. Median seconds before \(before), after \(after), speedup \(before / after)x")
    }
}
