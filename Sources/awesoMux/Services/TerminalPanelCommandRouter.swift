enum TerminalPanelCloseTarget: Equatable {
    case popUp
    case floating
    case none
}

enum TerminalPanelCommandRouter {
    struct PanelState {
        let isKey: Bool
        let isVisible: Bool
        let order: Int?
    }

    static func target(popUp: PanelState, floating: PanelState) -> TerminalPanelCloseTarget {
        if popUp.isKey { return .popUp }
        if floating.isKey { return .floating }
        if popUp.isVisible, floating.isVisible {
            return (popUp.order ?? .max) <= (floating.order ?? .max) ? .popUp : .floating
        }
        if popUp.isVisible { return .popUp }
        if floating.isVisible { return .floating }
        return .none
    }
}
