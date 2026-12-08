import AppKit
import SwiftUI
import Testing
@testable import Tic

@MainActor
@Suite("Note font size")
struct NoteFontSizeTests {
    @Test("Changing a note's text size updates its quick-add editor and persists for that note")
    func quickAddFontSizeIsPerNote() async throws {
        _ = NSApplication.shared
        let suiteName = "tic-note-font-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let database = try AppDatabase.makeInMemory()
        let note = Note(title: "First note")
        let otherNote = Note(title: "Second note")

        let window = host(note, database: database, defaults: defaults)
        let otherWindow = host(otherNote, database: database, defaults: defaults)
        #expect(quickAddFontSize(in: window) == 15)
        #expect(quickAddFontSize(in: otherWindow) == 15)

        defaults.set(14.5, forKey: NoteFontSize.storageKey(for: note.id))
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while quickAddFontSize(in: window) != 14.5, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(quickAddFontSize(in: window) == 14.5)
        #expect(quickAddFontSize(in: otherWindow) == 15)

        let reopenedWindow = host(note, database: database, defaults: defaults)
        #expect(quickAddFontSize(in: reopenedWindow) == 14.5)
    }

    @Test("A note still uses its stored integer font size")
    func storedIntegerFontSize() throws {
        _ = NSApplication.shared
        let suiteName = "tic-note-font-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let database = try AppDatabase.makeInMemory()
        let note = Note(title: "Existing note")
        defaults.set(14, forKey: NoteFontSize.storageKey(for: note.id))

        let window = host(note, database: database, defaults: defaults)
        #expect(quickAddFontSize(in: window) == 14)
    }

    @Test("Font size input supports decimal separators from the locale")
    func parsesFontSize() {
        let english = Locale(identifier: "en_US")
        let french = Locale(identifier: "fr_FR")

        #expect(NoteFontSize.parse("14", locale: english) == 14)
        #expect(NoteFontSize.parse("14.5", locale: english) == 14.5)
        #expect(NoteFontSize.parse("14,5", locale: french) == 14.5)
    }

    @Test("Font size input rejects empty, negative, nonfinite, or nonnumeric values",
          arguments: ["", "-14", "NaN", "∞", "14pt"])
    func rejectsInvalidFontSize(input: String) {
        #expect(NoteFontSize.parse(input, locale: Locale(identifier: "en_US")) == nil)
    }

    private func host(_ note: Note, database: AppDatabase, defaults: UserDefaults) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 360),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let controller = NoteController(note: note, database: database)
        let hosting = NSHostingView(rootView: NoteView(controller: controller).defaultAppStorage(defaults))
        window.contentView = hosting
        return window
    }

    private func quickAddFontSize(in window: NSWindow) -> CGFloat? {
        func findEditor(in view: NSView) -> EditorTextView? {
            if let editor = view as? EditorTextView, editor.placeholder?.string == "Add a task…" {
                return editor
            }
            return view.subviews.lazy.compactMap { findEditor(in: $0) }.first
        }

        guard let content = window.contentView else { return nil }
        content.layoutSubtreeIfNeeded()
        return findEditor(in: content)?.font?.pointSize
    }
}
