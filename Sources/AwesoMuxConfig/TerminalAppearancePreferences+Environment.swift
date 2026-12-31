import Foundation

extension TerminalAppearancePreferences {
    /// Merges caller-supplied `environment` with awesoMux's terminal-identity environment,
    /// with awesoMux's identity keys and inherited container-terminal
    /// markers always winning over caller-supplied values. It does not scrub
    /// awesoMux's inherited process environment; app startup owns that boundary.
    ///
    /// This is a deliberate public-API contract — awesoMux owns the terminal
    /// identity it advertises to spawned shells because letting a stale
    /// `COLORFGBG=0;15` reach a dark terminal causes downstream TUIs like
    /// Claude Code to render with the wrong contrast. `TERM=xterm-ghostty`
    /// remains part of that identity so CLI tools can detect Ghostty
    /// capabilities such as terminal graphics. Likewise, inherited
    /// `TMUX`/`ZELLIJ`/SSH/mosh markers describe the terminal that launched
    /// awesoMux, not the fresh pane inside awesoMux; leaking them changes
    /// shell startup behavior such as fastfetch graphics selection. `NO_COLOR`
    /// is intentionally preserved because it is a user-facing color opt-out,
    /// not parent-terminal context. App startup drops a Codex-injected
    /// `NO_COLOR`, because that one describes the agent run, not the user.
    /// Do not relax to "caller wins" without a real downstream need; if one
    /// ever appears (e.g. headless agent runners that want `TERM=dumb`),
    /// introduce a separate API surface for it rather than weakening this
    /// guarantee.
    public func environmentForTerminalSpawn(
        merging environment: [String: String],
        inheritedEnvironment: [String: String] = [:]
    ) -> [String: String] {
        var merged = environment
        for key in Self.inheritedTerminalContextKeys {
            merged.removeValue(forKey: key)
        }
        // Locale fallback. A GUI/launchd-spawned awesoMux inherits no
        // `LANG`/`LC_*`, so child shells land in the C locale, where macOS
        // libc's `iswprint`/`wcwidth` reject every non-ASCII codepoint. zsh's
        // line editor then echoes typed emoji as `<0001f973>` placeholders.
        // (Output is unaffected — libghostty owns its own width tables.) Inject
        // a UTF-8 ctype *only* when the inherited environment provides none, so
        // a user who already exports a UTF-8 locale is untouched.
        for (key, value) in Self.localeCtypeFallback(inheritedEnvironment: inheritedEnvironment)
        where merged[key] == nil {
            merged[key] = value
        }
        // Defense-in-depth child-shell hygiene: drop the GHOSTTY_*/CMUX_*
        // families so a parent terminal's bundle pointers/sockets don't reach
        // the spawned shell. NOTE: this is NOT what fixes the quit-confirm bug —
        // libghostty reads GHOSTTY_RESOURCES_DIR from its own *process* env
        // (sanitized in `sanitizeInheritedTerminalContextFromProcessEnvironment`),
        // not from this per-surface dict. Current callers pass only AWESOMUX_*
        // keys here, so today this strips nothing; it guards a future caller
        // that merges the process environment.
        merged = merged.filter { key, _ in
            !key.hasPrefix("GHOSTTY_") && !key.hasPrefix("CMUX_")
        }
        for (key, value) in terminalSpawnEnvironment {
            merged[key] = value
        }
        return merged
    }

    /// The minimal locale keys needed to give a spawned shell a UTF-8 character
    /// type when the inherited environment doesn't already resolve to one.
    /// Returns `[:]` when a UTF-8 ctype is already in effect, so it never
    /// overrides a working UTF-8 locale and never fights an explicit `LC_ALL`.
    ///
    /// It *does* replace a non-UTF-8 `LC_CTYPE`/`LANG` (when no `LC_ALL` is set)
    /// with `LC_CTYPE=UTF-8` — that broken ctype is exactly the case this fixes,
    /// and `LC_ALL` remains the escape hatch for anyone who genuinely wants a
    /// non-UTF-8 ctype in a pane.
    ///
    /// Resolution mirrors POSIX precedence `LC_ALL > LC_CTYPE > LANG`:
    /// - If the effective ctype already names a UTF-8 codeset, do nothing.
    /// - If `LC_ALL` is set to a non-UTF-8 value, do nothing — `LC_ALL` shadows
    ///   `LC_CTYPE`, so our injection would be inert anyway, and an explicit
    ///   `LC_ALL=C` is a deliberate user choice we don't fight.
    /// - Otherwise inject `LC_CTYPE=UTF-8`. macOS treats bare `UTF-8` as a
    ///   locale-independent codeset, so we fix character classification without
    ///   imposing a language/region (`en_US`) the user never asked for.
    public static func localeCtypeFallback(
        inheritedEnvironment: [String: String]
    ) -> [String: String] {
        func nonEmpty(_ key: String) -> String? {
            guard let value = inheritedEnvironment[key], !value.isEmpty else {
                return nil
            }
            return value
        }

        let lcAll = nonEmpty("LC_ALL")
        let effectiveCtype = lcAll ?? nonEmpty("LC_CTYPE") ?? nonEmpty("LANG")

        if let effectiveCtype, isUTF8Codeset(effectiveCtype) {
            return [:]
        }
        if lcAll != nil {
            return [:]
        }
        return ["LC_CTYPE": "UTF-8"]
    }

    /// True when a locale string names the UTF-8 codeset, e.g. `en_US.UTF-8`,
    /// `UTF-8`, or `C.UTF-8`. macOS spells it `UTF-8`; accept the unhyphenated
    /// `UTF8` form too since some environments export it.
    private static func isUTF8Codeset(_ locale: String) -> Bool {
        let upper = locale.uppercased()
        return upper.contains("UTF-8") || upper.contains("UTF8")
    }
}
