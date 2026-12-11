# Terminal Color Diagnostics

Use this loop when Claude Code or another terminal UI renders with the wrong
foreground contrast even though the terminal background itself is correct.
Capture evidence with `./script/build_and_run.sh --terminal-diagnostics` and
`script/terminal-color-probe.sh --label <terminal> --claude` (run the probe in
awesoMux, Ghostty, and iTerm), then compare.

## Diagnosis Matrix

| Evidence | Likely next boundary |
| --- | --- |
| awesoMux reports light or no DSR while Ghostty/iTerm report dark | Ghostty color-scheme boundary |
| Env/DSR match but awesoMux swatches differ | Ghostty config application or palette/faint-opacity behavior |
| Swatches match but Claude differs | Claude Code theme selection/config |
| Only dim/faint samples differ | `faint-opacity` |

awesoMux emits `faint-opacity = 0.95` only when it owns Latte/light palette
output. This preserves Latte text colors that already clear WCAG AA at full
opacity; it cannot make ANSI colors below 4.5:1 at full opacity pass AA — and
most Latte ANSI slots are below it: 14 of 16 fail 4.5:1 against `#eff1f5`
(palette[15] is 1.61:1).

A light DSR response alone is not a Claude contrast regression: Claude has
rendered correctly with a light DSR. Do not chase it unless swatches or Claude
rendering also regress with matching env/config evidence.

Treat the matrix as a guide, not a reason to patch blindly. Capture artifacts
first, then choose the smallest boundary that explains the mismatch.
