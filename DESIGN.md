# Designing for awesoMux

Keep the terminal readable while people work. At a glance, they should be able
to tell where the next keystroke will go and which session needs a response.
When adding UI, start with the way awesoMux already answers those questions.

## Reuse is required

Before writing a control, find the same interaction in the app. Follow it to
its implementation. Search both [shared components](Sources/DesignSystem/)
and [app views](Sources/awesoMux/Views/) for the control, style or modifier.
Use the same implementation wherever the interaction is the same.

- **It fits.** Use it directly. Keep placement, spacing between controls and
  other one-off layout in the calling view.
- **It almost fits.** Compose it with existing controls first. If the behavior
  belongs in the component, extend it narrowly, preserve existing defaults
  and check the other callers. If two views need the same local control,
  extract it so they share one implementation.
- **Nothing fits.** Identify the closest example and the specific requirement
  it cannot meet. Check for a native macOS control. Build only the missing
  behavior and use existing tokens. Keep a genuinely unique interaction local
  until another surface needs it.

Speed, a deadline or a smaller diff never justifies a lookalike. Copying a
control's body, recreating its colors or wrapping a duplicate in a new name
still leaves two implementations to maintain. If a technical constraint prevents
reuse, stop and describe it. Only a maintainer can authorize a parallel
implementation. Reporting a blocker alone grants no exception.

Before review, trace each changed control, style and modifier to its shared
implementation. Check the diff for copied view bodies, literal colors and
fixed sizes that duplicate tokens. Replace them with the shared equivalents.
In the PR, name what you reused and an existing use you followed. For a new
control or variant, explain the gap and how you checked affected callers.

## Find the right starting point

| When you need… | Start here |
| --- | --- |
| A styled button or toggle | Use [`awButtonStyle` or `AwToggleStyle`](Sources/DesignSystem/Atoms/AwControls.swift). Keep the control's keyboard and focus behavior. |
| Agent activity in a row | Follow [`SidebarStatusFooter`](Sources/awesoMux/Views/SidebarStatusFooter.swift) to [`StatusDot`](Sources/DesignSystem/Atoms/StatusDot.swift). Give the containing element a spoken description of the state. |
| A compact rail badge | Use [`CollapsedStatusBadge.resolve(for:)`](Sources/DesignSystem/Atoms/CollapsedStatusBadge.swift). Idle has no badge. Attention keeps an exclamation mark and error keeps a cross, even when space is tight. |
| An edit, result or sensitive choice | Follow [Dialogs and feedback](docs/architecture.md#dialogs-and-feedback). Use `dialogSurface` for edits, `AppDialog.notice` for nonblocking results and `AwDecisionFooter` for sensitive two-way choices. Preserve the documented native exceptions. |

For example, a permission request with three choices needs separate controls.
Putting it in a two-way footer would give approval a keyboard shortcut that
the three-way prompt must leave unassigned. The decision's consequences
determine which component fits.

## Make the important detail easy to find

In the [Workspaces example](docs/guide.md#workspaces-and-groups), **Pond Map**
has four workspaces. **map preview** has four panes. Keep each count beside
the thing it describes. When space runs out, shorten secondary detail before
sacrificing the workspace name or the selection cue.

In the [Agents example](docs/guide.md#coding-agents), **offline tiles** needs
permission while **honk detector** is working. Let a request stand out even
when another session is busy. Follow the [agent state contract](docs/architecture.md#agent-state-visual-contract)
for the difference between activity, waiting and a request for attention.

Keep selection, keyboard focus and hover distinguishable. A person hovering
over another row should still see the active workspace and where keyboard
input will land.

## Accessibility is part of the component contract

Preserve a shared component's accessibility behavior whenever you compose,
restyle or extend it. A sidebar row that looks identical but loses its
VoiceOver actions or keyboard focus is a regression.

- **Keyboard.** Make every control reachable and operable without a pointer.
  Provide a keyboard path to actions revealed on hover. Keep focus visible
  and traversal order predictable. Preserve sidebar row navigation with
  the arrow keys, Home and End.
- **Focus.** Open modal dialogs with focus on a safe starting point. For a
  sensitive two-way choice, focus Cancel. On dismissal, return focus to the
  invoking control if it still exists, or to the next logical target.
  Announce nonblocking notices without taking focus away from the user.
- **VoiceOver.** Expose the correct role, localized name, value, state and
  available actions. Name icon-only buttons. For [sidebar rows](docs/adr/0006-sidebar-source-list-a11y.md),
  verify that VoiceOver announces selection and offers the row's actions.
- **Color and contrast.** Pair important color cues with text or a distinct
  shape. Check text, icons and focus rings against their actual backgrounds
  in light and dark appearances, including hover and selection. Repeat with
  Increase Contrast enabled.
- **Text size.** Respect the user's app font and text size. At the largest
  setting, check that labels remain readable and actions stay reachable.
- **Reduce Motion.** Keep the state clear when motion stops. For example,
  an agent that needs input must remain identifiable without a pulsing badge.

## Use the app's visual language

Choose [tokens](Sources/DesignSystem/Tokens/) by role. Use
[`.awFont(AwFont.Interface.label)`](Sources/DesignSystem/Tokens/AwFont.swift) for
labels and `.awFont(AwFont.Mono.kbd)` for key chords so app text size applies.
Let the terminal renderer size its own grid. Choose semantic colors
through `Color.awesoMux`, such as `Color.awesoMux.railText` on the rail. Keep group
identity separate from the app accent. Check [pane focus contrast](docs/adr/0013-focus-cue-contrast-keyed-to-config-background.md)
against the configured terminal background.

For a custom keyboard control, make it focusable and pass its actual focus
state to `.awFocusRing`. Keep it under an `AppearanceBridge` so the ring uses
the chosen accent. Tab to it and check that the ring appears.

Use shared spacing and radius tokens where they apply. For example, the
sidebar footer and Path Bar share `AwSpacing.footerChrome` as a minimum
height. Copying its current value into a fixed frame can clip larger text.

For a new surface, follow the [window and panel rules](docs/adr/0032-window-versus-panel-chrome-taxonomy.md).
Session Manager uses native window buttons. The Terminal Companion puts its
controls in the strip over the terminal. Route app commands through
[`KeyboardShortcutCatalog`, menus and the palette](docs/adr/0020-ghostty-app-actions-are-not-an-awesomux-command-surface.md).

## Check it in context

Compare the changed control with its existing counterpart. Complete the same
task with the pointer, with the keyboard alone and with VoiceOver. Check
where focus lands after you finish or cancel. For sidebar work, follow the
[running-app checks](AGENTS.md#verification-and-prs) in both views. Record
what you tested and any gaps under UI / UX.
