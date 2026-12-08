import AppKit
import SwiftUI
import Testing
@testable import Tic

/// Return during IME composition (e.g. Pinyin) belongs to the input method — it commits the raw
/// letters — so it must not also fire the editor's commit/submit (GitHub #11).
@MainActor
@Suite("PlainTextEditor IME")
struct PlainTextEditorIMETests {
    private func returnKey() -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        )!
    }

    private func makeEditor() -> (EditorTextView, () -> Int) {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let editor = EditorTextView()
        _ = editor.layoutManager
        editor.isEditable = true
        window.contentView = editor
        window.makeFirstResponder(editor)
        var submits = 0
        editor.onSubmit = { submits += 1 }
        return (editor, { submits })
    }

    @Test("Return submits when nothing is being composed")
    func returnSubmits() {
        let (editor, submits) = makeEditor()
        editor.keyDown(with: returnKey())
        #expect(submits() == 1)
    }

    @Test("Return mid-composition is left to the input method")
    func returnDuringCompositionDoesNotSubmit() {
        let (editor, submits) = makeEditor()
        editor.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0),
                             replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(editor.hasMarkedText())
        editor.keyDown(with: returnKey())
        #expect(submits() == 0)
    }

    @Test("A SwiftUI update at the wrapping boundary preserves and commits the Chinese candidate")
    func resizingDuringComposition() throws {
        _ = NSApplication.shared
        let prefix = "这是一条计划用来测试宽度"
        var committed = prefix
        let binding = Binding(get: { committed }, set: { committed = $0 })
        func row(width: CGFloat, color: Color) -> some View {
            PlainTextEditor(text: binding, textColor: color, font: .systemFont(ofSize: 14))
                .frame(width: width)
        }
        func findEditor(in view: NSView) -> EditorTextView? {
            (view as? EditorTextView) ?? view.subviews.lazy.compactMap { findEditor(in: $0) }.first
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: row(width: 235, color: .black))
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        let editor = try #require(findEditor(in: hosting))
        let lineHeight = editor.fittingHeight(forWidth: 235)

        let end = (prefix as NSString).length
        editor.setSelectedRange(NSRange(location: end, length: 0))
        let replacement = NSRange(location: NSNotFound, length: 0)
        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: replacement)
        #expect(editor.hasMarkedText())
        #expect(committed == prefix)

        hosting.rootView = row(width: 155, color: .blue)
        hosting.layoutSubtreeIfNeeded()
        #expect(findEditor(in: hosting) === editor)
        #expect(editor.hasMarkedText())
        #expect(editor.string == prefix + "ni")
        #expect(editor.fittingHeight(forWidth: 155) > lineHeight)

        editor.insertText("你", replacementRange: replacement)
        #expect(!editor.hasMarkedText())
        #expect(committed == prefix + "你")
    }

    @Test("The placeholder follows native text, including uncommitted IME text")
    func placeholderTracksNativeContent() {
        let (editor, _) = makeEditor()
        editor.placeholder = NSAttributedString(string: "Add a task…")
        let currentSelection = NSRange(location: NSNotFound, length: 0)
        let emptySelection = NSRange(location: 0, length: 0)

        #expect(editor.showsPlaceholder)
        editor.insertText("a", replacementRange: currentSelection)
        #expect(editor.string == "a")
        #expect(!editor.showsPlaceholder)
        editor.deleteBackward(nil)
        #expect(editor.showsPlaceholder)

        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: currentSelection)
        #expect(editor.hasMarkedText())
        #expect(!editor.showsPlaceholder)
        editor.setMarkedText("", selectedRange: emptySelection, replacementRange: currentSelection)
        #expect(editor.showsPlaceholder)

        editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                             replacementRange: currentSelection)
        editor.insertText("你", replacementRange: currentSelection)
        #expect(editor.string == "你")
        #expect(!editor.showsPlaceholder)
    }
}
