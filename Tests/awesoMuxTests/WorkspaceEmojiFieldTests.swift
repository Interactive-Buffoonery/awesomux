import AppKit
import AwesoMuxTestSupport
import Testing
@testable import awesoMux

@MainActor
@Suite("Workspace emoji field", .serialized)
struct WorkspaceEmojiFieldTests {
    @Test("successive picker inserts replace the selected emoji")
    func successiveInsertsReplace() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let field = WorkspaceEmojiTextView(frame: window.contentView!.bounds)
        window.contentView = field
        defer {
            window.contentView = nil
            window.close()
        }
        var draft = ""
        field.onChange = { draft = $0 }
        #expect(window.makeFirstResponder(field))
        let editor = field

        for emoji in ["🤠", "🍕", "👩🏽‍💻", "👩🏽‍💻"] {
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            editor.insertText(emoji, replacementRange: editor.selectedRange())
            #expect(draft == emoji)
            #expect(field.string == emoji)

        }
    }

    @Test("picker waits for its window and presents each request once")
    func pickerWaitsForKeyWindow() async {
        let window = EmojiTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let field = WorkspaceEmojiTextView(frame: window.contentView!.bounds)
        var presentations = 0
        field.openCharacterPalette = { editor in
            #expect(window.firstResponder === editor)
            #expect(editor.inputContext?.client as? NSTextView === editor)
            #expect(editor.selectedRange() == NSRange(location: 0, length: editor.string.utf16.count))
            presentations += 1
        }
        window.contentView = field
        defer {
            window.contentView = nil
            window.close()
        }
        field.requestPicker(0)
        await drainMainQueue(rounds: 1)
        #expect(presentations == 0)
        window.testIsKey = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await drainMainQueue(rounds: 1)
        #expect(presentations == 1)
        field.requestPicker(0)
        await drainMainQueue(rounds: 1)
        #expect(presentations == 1)
        await checkPickerAfterResign(window: window, field: field, presentations: { presentations })
        window.contentView = nil
        field.openCharacterPalette = { editor in
            #expect(editor.window?.firstResponder === editor)
            presentations += 1
        }
        for expected in 3...4 {
            let reattached = EmojiTestWindow(contentRect: field.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
            reattached.isReleasedWhenClosed = false
            reattached.testIsKey = true
            reattached.contentView = field
            field.requestPicker(0)
            await drainMainQueue(rounds: 1)
            #expect(presentations == expected)
            reattached.contentView = nil
            reattached.close()
        }
    }

    private func checkPickerAfterResign(window: EmojiTestWindow, field: WorkspaceEmojiTextView, presentations: () -> Int) async {
        let button = NSButton()
        window.contentView?.addSubview(button)
        #expect(window.makeFirstResponder(button))
        field.string = "🍕"
        field.requestPicker(1)
        window.testIsKey = false
        await drainMainQueue(rounds: 1)
        #expect(presentations() == 1)
        window.testIsKey = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await drainMainQueue(rounds: 1)
        #expect(presentations() == 2)
    }

}

@MainActor
private final class EmojiTestWindow: NSWindow {
    var testIsKey = false
    override var isKeyWindow: Bool { testIsKey }
}
