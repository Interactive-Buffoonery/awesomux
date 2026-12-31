import AwesoMuxBridgeProtocol
import AwesoMuxLocalAPI
import Foundation
import Observation

extension SessionStore {
    /// Releasing the previous sticky here is what lets an acknowledged workspace
    /// fall back to its group once the user navigates away.
    ///
    /// Called from `scheduleAcknowledgementForSelectedSession()`, the choke point
    /// every dwell-arming path routes through — including the `selectedSessionID`
    /// setter, which reaches it synchronously rather than calling here itself. A
    /// workspace can become needy while already selected, so selection changes
    /// alone would not cover every case where a dwell is about to acknowledge a
    /// row the user is reading.
    func refreshAttentionSticky() {
        guard needsInputSectionEnabled,
            let selected = storedSelectedSessionID,
            !pinnedSessionIDs.contains(selected),
            let session = session(id: selected),
            session.effectiveChromeState == .needsAttention
        else {
            // @Observable publishes even a nil→nil write, and this runs on every
            // dwell arm — invalidating every sidebar row for a no-op.
            if attentionStickySessionID != nil {
                attentionStickySessionID = nil
            }
            reconcileLiftedSessionIDs()
            return
        }
        // Same publish hazard as the nil branch above: a selected, needy
        // workspace re-arms the dwell on every setActivePane / focusPane /
        // window-key change, republishing an identical sticky.
        if attentionStickySessionID != selected {
            attentionStickySessionID = selected
        }
        reconcileLiftedSessionIDs()
    }

    func registerUndo(
        actionName: String,
        handler: @escaping (SessionStore) -> Void
    ) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { target in
            handler(target)
        }
        undoManager.setActionName(actionName)
    }

    public static func restore(
        from snapshot: SessionSnapshot
    ) -> (store: SessionStore, sanitizationSummary: SessionRestoreSanitizationSummary) {
        let components = SessionRestoreReducer.restoredComponents(from: snapshot)
        let store = SessionStore(
            groups: components.groups,
            selectedSessionID: components.selectedSessionID,
            recentlyClosed: components.recentlyClosed,
            pinnedSessionIDs: components.pinnedSessionIDs
        )
        return (store, components.sanitizationSummary)
    }
}
