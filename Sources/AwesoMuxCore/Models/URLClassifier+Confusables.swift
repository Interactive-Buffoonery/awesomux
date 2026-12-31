import Foundation

extension URLClassifier {
    /// Cyrillic letters that are convincing *lowercase* Latin homoglyphs —
    /// the whole-script-confusable alphabet. Values are lowercase and
    /// `labelIsWholeScriptConfusable` lowercases its input first, so uppercase
    /// Cyrillic is covered for free (Swift's `String.lowercased()` is
    /// Unicode-aware: `А` → `а`) without a second table.
    ///
    /// INVARIANT — Cyrillic ONLY. This single-script table is exactly what
    /// makes "the label is 100% one non-Latin script" true by construction: a
    /// label whose non-ASCII scalars are all in this set can only be Cyrillic.
    /// Adding another script's letters here silently breaks that guarantee —
    /// re-audit `labelIsWholeScriptConfusable` before you do. (The sibling
    /// `UnicodeHygiene.scriptFamily` table was mis-edited three times by
    /// treating letter *names* as script; verify any addition against
    /// Unicode's real Script property, not visual resemblance.)
    ///
    /// Deliberately small and conservative: letters with no clean lowercase
    /// Latin twin (`м`, `н`, `к`, `я`, …) are omitted, so `москва`/`яндекс`
    /// stay open and a spoof needing an absent letter (e.g. "google" — no
    /// Cyrillic lowercase "g") reads clean. That false-negative ceiling is the
    /// price of near-zero false positives, and it's a soft confirm, not a
    /// hard block.
    private static let cyrillicLatinLookalikes: Set<Unicode.Scalar> = [
        "\u{0430}",  // а → a
        "\u{0441}",  // с → c
        "\u{0501}",  // ԁ → d  (Cyrillic komi de)
        "\u{0435}",  // е → e
        "\u{04BB}",  // һ → h  (Cyrillic shha)
        "\u{0456}",  // і → i  (Cyrillic byelorussian-ukrainian i)
        "\u{0458}",  // ј → j  (Cyrillic je)
        "\u{04CF}",  // ӏ → l  (Cyrillic palochka)
        "\u{043E}",  // о → o
        "\u{0440}",  // р → p
        "\u{051B}",  // ԛ → q  (Cyrillic qa)
        "\u{0455}",  // ѕ → s  (Cyrillic dze)
        "\u{0475}",  // ѵ → v  (Cyrillic izhitsa — closes the ѵіѕа≈"visa" vector)
        "\u{051D}",  // ԝ → w  (Cyrillic we)
        "\u{0445}",  // х → x
        "\u{0443}",  // у → y
    ]

    /// TR39 whole-script confusable detection, per DNS label — the same
    /// per-label scoping as `hostHasMixedScriptLabel`, so a dangerous label
    /// (`аррӏе`) is flagged even when a safe sibling label (`.com`, or a
    /// non-confusable Cyrillic label) sits beside it.
    static func hostHasWholeScriptConfusableLabel(_ host: String) -> Bool {
        host.split(separator: ".").contains { label in
            labelIsWholeScriptConfusable(String(label))
        }
    }

    /// `true` when `label` is entirely one non-Latin script (Cyrillic, by the
    /// table's construction) AND every letter is a known Latin lookalike —
    /// i.e. it spells a plausible Latin string in homoglyphs (`аррӏе` ≈
    /// "apple"). A single non-lookalike non-ASCII scalar (`я`, `н`, a
    /// combining mark, …) means it's a real word in that script, not a spoof,
    /// so we bail and leave it open.
    ///
    /// ASCII scalars (digits, hyphens) are neutral and skipped — they can't be
    /// the non-Latin confusable risk. An ASCII *letter* beside a lookalike is
    /// mixed-script, already flagged by `hostHasMixedScriptLabel` with the
    /// identical `.nonAsciiHost` decision; this predicate also returning true
    /// there is harmless redundancy, never a new false positive.
    private static func labelIsWholeScriptConfusable(_ label: String) -> Bool {
        var sawLookalike = false
        for scalar in label.lowercased().unicodeScalars {
            if scalar.isASCII { continue }
            guard cyrillicLatinLookalikes.contains(scalar) else { return false }
            sawLookalike = true
        }
        return sawLookalike
    }
}
