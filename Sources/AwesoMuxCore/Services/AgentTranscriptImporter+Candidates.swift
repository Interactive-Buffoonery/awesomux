import AwesoMuxBridgeProtocol
import Foundation

extension AgentTranscriptImporter {
    struct CandidateSearch {
        var candidates: [(url: URL, modified: Date)]
        var reachedLimit: Bool
        var reachedMatchLimit: Bool
    }

    static func transcriptCandidates(
        in root: URL,
        sessionID: String,
        provider: Provider,
        fileManager: FileManager,
        maximumEntries: Int = maximumEntriesInspected,
        maximumMatches: Int = maximumMatchingCandidates
    ) -> CandidateSearch {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        if provider == .antigravity {
            return antigravityCandidates(
                in: root, sessionID: sessionID, fileManager: fileManager,
                maximumEntries: maximumEntries, maximumMatches: maximumMatches
            )
        }
        guard
            let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        else {
            return CandidateSearch(
                candidates: [], reachedLimit: false, reachedMatchLimit: false
            )
        }

        var inspected = 0
        var candidates: [(url: URL, modified: Date)] = []
        for case let url as URL in enumerator {
            inspected += 1
            guard inspected <= maximumEntries else {
                return CandidateSearch(
                    candidates: candidates,
                    reachedLimit: true,
                    reachedMatchLimit: false
                )
            }
            guard provider.matches(sessionID: sessionID, fileName: url.lastPathComponent) else {
                continue
            }
            guard candidates.count < maximumMatches else {
                return CandidateSearch(
                    candidates: candidates,
                    reachedLimit: false,
                    reachedMatchLimit: true
                )
            }
            let modified = try? url.resourceValues(forKeys: keys).contentModificationDate
            candidates.append((url, modified ?? .distantPast))
        }
        return CandidateSearch(
            candidates: candidates,
            reachedLimit: false,
            reachedMatchLimit: false
        )
    }

    private static func antigravityCandidates(
        in root: URL, sessionID: String, fileManager: FileManager, maximumEntries: Int, maximumMatches: Int
    ) -> CandidateSearch {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey]
        guard
            let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        else {
            return CandidateSearch(candidates: [], reachedLimit: false, reachedMatchLimit: false)
        }
        var inspected = 0
        var candidates: [(url: URL, modified: Date)] = []
        for case let directory as URL in enumerator {
            enumerator.skipDescendants()
            inspected += 1
            guard inspected <= maximumEntries else {
                return CandidateSearch(candidates: [], reachedLimit: true, reachedMatchLimit: false)
            }
            guard Provider.antigravity.source.validatedProviderSessionID(directory.lastPathComponent) == sessionID else {
                continue
            }
            let url =
                directory
                .appending(path: ".system_generated", directoryHint: .isDirectory)
                .appending(path: "logs", directoryHint: .isDirectory)
                .appending(path: "transcript.jsonl", directoryHint: .notDirectory)
            guard fileManager.fileExists(atPath: url.path) else { continue }
            // Case variants identify the same session; refuse ambiguous copies.
            guard candidates.isEmpty, maximumMatches > 0 else {
                return CandidateSearch(candidates: [], reachedLimit: false, reachedMatchLimit: true)
            }
            let modified = try? url.resourceValues(forKeys: keys).contentModificationDate
            candidates.append((url, modified ?? .distantPast))
        }
        return CandidateSearch(candidates: candidates, reachedLimit: false, reachedMatchLimit: false)
    }
}
