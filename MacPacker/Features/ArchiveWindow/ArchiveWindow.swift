//
//  ArchiveWindow.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 21.09.25.
//

import AppKit
import ArchiveUI
import Combine
import Core
import SwiftUI
import tb

private let log = tb.Logger(subsystem: "app.MacPacker", category: "lifecycle")

class ArchiveWindowController: NSWindowController, NSWindowDelegate {
    let archiveState: ArchiveState

    let contentService: ArchiveContentService = ArchiveContentService()

    var willCloseHandler: (() -> Void)?
    var didBecomeMain: (() -> Void)?

    private var cancellables = Set<AnyCancellable>()
    private let openArchiveInNewWindow: @MainActor (URL) -> Void
    /// The card over the toolbar that opens a file dragged over the window,
    /// while the list adds it (#251 G2).
    private lazy var dropCard: ArchiveDropCard = {
        let card = ArchiveDropCard()
        card.open = { [weak self] urls in
            guard let self else { return }
            self.dropCard.hide()
            for url in urls {
                log.notice("Drop → open in a new window", context: ["file": url.lastPathComponent])
                self.openArchiveInNewWindow(url)
            }
        }
        card.onLeave = { [weak self] phase in self?.fileDrag(phase) }
        return card
    }()
    
    init(
        archiveState: ArchiveState,
        appState: AppState,
        dropCompressor: DropCompressor,
        quickCompressOptions: ArchiveSaveOptions,
        openQuickCompressWindow: @escaping @MainActor () -> Void,
        openArchiveInNewWindow: @escaping @MainActor (URL) -> Void,
        cascadeFrom: NSWindow? = nil
    ) {
        self.archiveState = archiveState
        self.openArchiveInNewWindow = openArchiveInNewWindow

        let window = ArchiveWindow()
        window.isRestorable = false
        window.setAccessibilityIdentifier(AccessibilityIdentifier.archiveWindow)
        if let cascadeFrom {
            // macOS convention: inherit the size of the window in use, step
            // down-right. `.zero` asks for the next point without moving anything,
            // so the existing window stays put.
            window.setFrame(cascadeFrom.frame, display: false)
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: .zero))
            log.info("window placed cascaded frame=\(NSStringFromRect(window.frame))")
        } else if !window.setFrameUsingName(Self.frameName)
                    || !WindowFramePlacement.isUsable(window.frame, on: NSScreen.screens.map(\.visibleFrame)) {
            // nothing remembered, or remembered on a display that is gone —
            // an off-screen window looks like one that never opened
            window.center()
            log.info("window placed centered frame=\(NSStringFromRect(window.frame))")
        } else {
            log.info("window placed restored frame=\(NSStringFromRect(window.frame))")
        }
        super.init(window: window)

        window.delegate = self

        window.toolbarStyle = .unified

        // show the content view
        let contentView = ContentView()
            .environmentObject(appState)
            .environmentObject(archiveState)
            .environmentObject(dropCompressor)
            .environmentObject(quickCompressOptions)
            .environment(\.openArchiveInNewWindow, openArchiveInNewWindow)
            .environment(\.fileDragOverWindow, { [weak self] phase in self?.fileDrag(phase) })
            .environment(\.openQuickCompressWindow, openQuickCompressWindow)

        window.contentView = NSHostingView(rootView: contentView)

        // native unsaved-changes affordance: the close button shows a dot while
        // there are pending edits (mirrors NSDocument's isDocumentEdited)
        archiveState.pendingChangesPublisher
            .sink { [weak window] edited in window?.isDocumentEdited = edited }
            .store(in: &cancellables)

        // read once the change is made: objectWillChange comes before it
        archiveState.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.enableSearchField() }
            .store(in: &cancellables)
    }
    
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
    
    /// A file dragged over the list, or another part of the window: the card
    /// over the toolbar shows while it is over the window, if the list can
    /// take it. A read-only archive has its one card over the whole window.
    func fileDrag(_ phase: ArchiveFileDrag) {
        guard let window else { return }
        log.debug("File drag over the window", context: ["phase": "\(phase)"])
        switch phase {
        case .entered:
            guard archiveState.hasArchive, archiveState.canBeEdited else { return }
            let first = (NSPasteboard(name: .drag).readObjects(
                forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
            ) as? [URL])?.first
            dropCard.show(over: window, createsArchive: first.map { !archiveState.looksLikeArchive(url: $0) } ?? false)
        case .exited:
            // still over the window: into another part of it, the card's included
            if !window.frame.contains(NSEvent.mouseLocation) { dropCard.hide() }
        case .ended:
            dropCard.hide()
        }
    }

    /// SwiftUI fills the toolbar after the hosting view is installed, so the
    /// search field does not exist yet at init. This is the first moment it
    /// reliably does; the call is idempotent and cheap.
    func windowDidUpdate(_ notification: Notification) {
        (notification.object as? NSWindow)?.publishAccessibilityIdentifiers()
        enableSearchField()
    }

    /// Search filters what the window lists: on the start page there is
    /// nothing. `.searchable` takes no `.disabled` of its own; one around it
    /// would take the start page with it.
    private func enableSearchField() {
        window?.toolbarSearchField?.isEnabled = archiveState.root != nil
    }

    /// A single shared entry, not one per window: rewritten by whichever window the
    /// user last moved or resized, and read only when no window is open. A new window
    /// alongside others copies the main window instead. `setFrameAutosaveName` cannot
    /// do this — one live window owns the name, every later one silently gets none.
    private static let frameName = "ArchiveWindow"

    func windowDidResize(_ notification: Notification) { rememberFrame(notification) }
    func windowDidMove(_ notification: Notification) { rememberFrame(notification) }

    private func rememberFrame(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        window.saveFrame(usingName: Self.frameName)
        log.info("window frame remembered \(NSStringFromRect(window.frame))")
    }

    /// Set while the close waits for what is on its way: a second click
    /// would ask twice.
    private var isSettlingToClose = false

    /// Closing a window with unsaved edits asks to save first, like a document
    /// (this is a plain NSWindow, not an NSDocument, so it's wired by hand).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard archiveState.canBeEdited, !archiveState.isSaving else { return true }
        // A save in an editor, or a file still being read in, is not a pending
        // change yet: closed now, it would go without a word. Asked once it's in.
        if let settling = archiveState.settleChanges() {
            if !isSettlingToClose {
                isSettlingToClose = true
                log.notice("Close waits for changes on their way")
                Task { @MainActor [weak self] in
                    await settling.value
                    guard let self else { return }
                    self.isSettlingToClose = false
                    if self.windowShouldClose(sender) { sender.close() }
                }
            }
            return false
        }
        guard archiveState.hasPendingChanges else { return true }

        let name = archiveState.name ?? String(localized: .archiveSaveDefaultName)
        let alert = NSAlert()
        alert.messageText = String(localized: .archiveSaveUnsavedChangesPrompt(name))
        alert.informativeText = String(localized: .archiveSaveUnsavedChangesWarning)
        alert.addButton(withTitle: String(localized: .commonSave))
        alert.addButton(withTitle: String(localized: .commonCancel))
        alert.addButton(withTitle: String(localized: .archiveSaveDiscardChanges))
        alert.buttons[1].keyEquivalent = "\u{1b}"                                  // Esc = Cancel
        alert.buttons[2].keyEquivalent = "d"; alert.buttons[2].keyEquivalentModifierMask = .command  // ⌘D = Don't Save

        alert.beginSheetModal(for: sender) { [weak self] response in
            switch response {
            case .alertFirstButtonReturn: self?.saveThenClose(window: sender) // Save
            case .alertThirdButtonReturn: sender.close()                      // Don't Save
            default: break                                                     // Cancel
            }
        }
        return false
    }

    /// Saves the pending changes and closes the window once the write finishes.
    /// A cancelled save panel (new archive) or a failed write keeps it open.
    private func saveThenClose(window: NSWindow) {
        let closeWhenSaved: (Task<Void, Never>?) -> Void = { [weak self] task in
            guard let self, let task else { return }
            Task { @MainActor in
                await task.value
                if !self.archiveState.hasPendingChanges { window.close() }
            }
        }
        if archiveState.url == nil {
            ArchiveSavePanel.runAndSave(state: archiveState, window: window, onSave: closeWhenSaved)
        } else {
            closeWhenSaved(archiveState.save())
        }
    }

    /// Back from the editor: what was saved there comes back as an unsaved change.
    func windowDidBecomeKey(_ notification: Notification) {
        archiveState.takeBackEdits()
    }

    func windowWillClose(_ notification: Notification) {
        archiveState.clean()
        willCloseHandler?()
    }
}

class ArchiveWindow: NSWindow {
    /// SwiftUI builds the NSToolbar for `.toolbar {}` itself, leaves
    /// `autosavesConfiguration` off, and its generated identifier isn't ours to
    /// set, so "Icon and Text" is remembered by hand (issue #141).
    private var displayModeObserver: NSKeyValueObservation?

    override var toolbar: NSToolbar? {
        didSet {
            displayModeObserver = nil
            guard let toolbar else { return }

            let saved = UserDefaults.standard.integer(forKey: Keys.toolbarDisplayMode)
            if saved > 0, let mode = NSToolbar.DisplayMode(rawValue: UInt(saved)) {
                toolbar.displayMode = mode
            }

            // the change dictionary is read off the toolbar, not `change.newValue`:
            // NSToolbar posts a correct KVO notification, but Swift can't bridge the
            // boxed NSNumber back to DisplayMode, so newValue always arrives nil
            displayModeObserver = toolbar.observe(\.displayMode) { toolbar, _ in
                // KVO is delivered synchronously on whichever thread set the
                // property, and only AppKit/SwiftUI set this one — always main
                MainActor.assumeIsolated {
                    let mode = toolbar.displayMode
                    // .default never comes from the context menu — ignoring it stops a
                    // SwiftUI toolbar rebuild from wiping the user's choice
                    guard mode != .default else { return }
                    UserDefaults.standard.set(mode.rawValue, forKey: Keys.toolbarDisplayMode)
                }
            }
        }
    }

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
    }
}

/// Lets a window's content open a *different* archive in a new window (the
/// ⌥-drag-to-open gesture) without holding — or cycling with — the window manager.
/// `ArchiveWindowController` injects a weakly-captured closure from the manager.
private struct OpenArchiveInNewWindowKey: EnvironmentKey {
    static let defaultValue: @MainActor (URL) -> Void = { _ in }
}

extension EnvironmentValues {
    var openArchiveInNewWindow: @MainActor (URL) -> Void {
        get { self[OpenArchiveInNewWindowKey.self] }
        set { self[OpenArchiveInNewWindowKey.self] = newValue }
    }
}

/// Opens the floating quick-compress window. An action, not state, so it travels
/// as a closure rather than as an object a view has to hold.
private struct OpenQuickCompressWindowKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = { }
}

extension EnvironmentValues {
    var openQuickCompressWindow: @MainActor () -> Void {
        get { self[OpenQuickCompressWindowKey.self] }
        set { self[OpenQuickCompressWindowKey.self] = newValue }
    }
}
