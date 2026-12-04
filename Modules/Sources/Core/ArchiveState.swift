//
//  ArchiveState.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 04.05.25.
//

import Combine
import Foundation
import Swift7zip
import SwiftUI
import tb

private let log = tb.Logger(subsystem: "app.MacPacker", category: "archive")
private let extractLog = tb.Logger(subsystem: "app.MacPacker", category: "extraction")
private let passwordLog = tb.Logger(subsystem: "app.MacPacker", category: "password")

public enum ArchiveStateStatus: String {
    case idle
    case processing
    case done
}

public enum ArchiveSortOrder: String {
    case name
    case compressedSize
    case uncompressedSize
    case modificationDate
    case posixPermissions
}

/// What a file dragged over the archive window would do, for the status bar
/// to say (#251 G2).
public enum ArchiveDropHint: Equatable, Sendable {
    /// It goes into this folder: its names from the top of the archive, none
    /// for the top itself.
    case addInto([String])
    /// The archive named can't be changed, so nothing goes in.
    case cantChange(String)
    /// The archive named needs its password: a drop asks for it.
    case needsPassword(String)
    /// The archive named is being unpacked.
    case opening(String)
}

/// Where a file dropped on the window outside its list's rows goes: on the
/// header or on the scroller, which the list leaves to the window (#251 G2).
public enum ArchiveDropZone: Equatable, Sendable {
    /// Into the folder shown, as on the list's empty space.
    case add
    /// Nowhere: the folder shown can't change, and its rows refuse it too.
    case refused
    /// Opened: the window is empty, or its archive read-only.
    case open
}

private extension ArchiveUpdateItem {
    /// Where an addition goes in the archive; `nil` for a removal or a move.
    var addedPath: String? {
        switch self {
        case .addFile(let path, _, _, _), .addDirectory(let path, _, _, _), .addData(let path, _, _, _): path
        case .remove, .move: nil
        }
    }
}

@MainActor
public class ArchiveState: ObservableObject {
    @Published private(set) public var hasArchive: Bool = false
    @Published private(set) public var canBeEdited: Bool = false
    /// True from the moment a save starts until the archive has been rewritten
    /// and reloaded. While set, all mutating actions (add / delete / save) are
    /// refused so the archive can't change under the in-flight write.
    @Published private(set) public var isSaving: Bool = false
    // MARK: UI
    // Basic archive metadata
    @Published private(set) public var url: URL?
    @Published private(set) public var name: String?
    @Published private(set) public var type: ArchiveTypeDto?
    @Published private(set) public var compositionType: CompositionTypeDto?
    @Published private(set) public var ext: String?
    @Published private(set) public var uncompressedSize: Int64?
    @Published private(set) public var isEncrypted: Bool? = false
    /// The engine that actually read this archive. Usually the chosen one, but
    /// not when automatic mode fell back because the chosen engine cannot read
    /// this particular archive — so it is the honest answer to "which engine am
    /// I looking at?", for the UI and for tests.
    @Published private(set) public var activeEngine: ArchiveEngineType?
    
    // Full list of entries
    @Published private(set) public var entries: [UUID: ArchiveItem] = [:]
    @Published private(set) public var diff: [ArchiveUpdateItem] = []
    /// The pending changes of each archive opened inside this one, by its entry:
    /// a save writes them into that archive, which then takes the place of its
    /// entry in the archive around it (#251 G5).
    @Published private(set) public var nestedDiffs: [UUID: [ArchiveUpdateItem]] = [:]
    /// The archives opened inside this one whose engine writes their format.
    private var editableNested: Set<UUID> = []
    /// Archives inside this one that need a password nobody gave yet: a drag
    /// opening them on hover could not ask. Their row shows a lock, and a drop
    /// on one asks after the drop (#251 G2).
    @Published public private(set) var lockedNested: Set<UUID> = []
    /// Set when a password was wanted while none could be asked for: by the
    /// open on hover running, the only one that asks for none.
    private var passwordWasWanted = false
    /// The last open in place, which the next one waits for.
    private var openingInPlace: Task<Void, Never>?
    /// What stops the open in place under way, from the status bar's Cancel.
    private var inPlaceCancel: ExtractionCancelFlag?

    /// Number of real items in the archive (files + directories across all
    /// levels), excluding the synthetic `<root>` node that `entries` also holds.
    public var itemCount: Int {
        entries.values.reduce(into: 0) { count, item in
            if item.type != .root { count += 1 }
        }
    }
    
    // Root item
    @Published private(set) public var root: ArchiveItem?
    
    // Currently selected item (i.e. its children are shown in the
    // table of the archive view
    @Published private(set) public var selectedItem: ArchiveItem?
    @Published private(set) public var childItems: [ArchiveItem]?
    
    // Items currently selected by the user in the tree / table
    @Published public var selectedItems: [ArchiveItem] = []

    // Live filter over the whole archive. While non-empty, the table shows
    // every entry whose name matches instead of the current folder.
    @Published private(set) public var searchText: String = ""

    /// Whether the files Finder hides are listed. Starts from the setting; an
    /// open window follows the setting as it changes.
    public var showsHiddenFiles = Keys.showHiddenFilesEnabled() {
        didSet {
            guard showsHiddenFiles != oldValue else { return }
            log.info("Hidden files shown changed", context: ["shown": "\(showsHiddenFiles)"])
            // a selected file the list no longer shows would still be extracted
            selectedItems = []
            loadChildren()
            isReloadNeeded = true
        }
    }

    // UI State
    @Published private(set) public var isBusy: Bool = false
    @Published private(set) public var statusText: String? = nil
    @Published private(set) public var progress: Int? = nil
    @Published private(set) public var error: String? = nil
    /// Why the last `open(url:)` failed, for the window to show.
    ///
    /// Separate from `error`, which extraction also sets — those already report
    /// through the progress window, so alerting on them too would say everything
    /// twice. A failed open has no other surface at all: it ends in `reset()`,
    /// so the window goes back to its empty state and the user sees nothing.
    @Published private(set) public var openError: String? = nil
    /// Why the last save failed or was refused, for the window to show. As with
    /// `openError`, nothing else would: the status bar just stops, and the
    /// window looks saved.
    @Published private(set) public var saveError: String? = nil
    @Published public var isReloadNeeded: Bool = false
    /// What a file dragged over the window would do, for the status bar to
    /// say; nil while none is (#251 G2).
    @Published public var dropHint: ArchiveDropHint?
    /// How often a save has read the archive anew, every entry a new object:
    /// the list opens again the folders it had open (#251 G7).
    @Published public private(set) var rereadsAfterSave = 0
    /// What this archive's names are read in, where they could be in something
    /// else. `nil` when the archive says, or they are ASCII: nothing to choose.
    @Published private(set) public var nameEncoding: ArchiveNameEncoding? = nil
    /// The encoding the user picked for the names; `nil` leaves it to detection.
    @Published private(set) public var chosenNameEncoding: ArchiveNameEncoding? = nil

    // Listeners for non-ui
    @Published private(set) public var status: ArchiveStateStatus = .idle
    public var onStatusChange: ((ArchiveStateStatus) -> Void)?
    public var onStatusTextChange: ((String?) -> Void)?
    
    // TODO: Still needed?
    @Published public var openWithUrls: [URL] = []
    @Published public var previewItemUrl: URL?
    
    private let catalog: ArchiveTypeCatalog
    private let archiveEngineSelector: ArchiveEngineSelectorProtocol
    /// The engine that read this window's archives, by format — the archive and
    /// any opened inside it. Every later lookup gets it, whatever Settings say
    /// by then: entries are numbered by the engine that listed them, and 7-Zip
    /// takes XAD's numbers for other entries. It is also where the loader's
    /// fallback stays, when the configured engine could not open the archive.
    /// Cleared on reset with the rest of the archive state.
    private var pinnedEngines: [String: ArchiveEngineType] = [:]

    /// The selector everything downstream should use.
    private var effectiveEngineSelector: ArchiveEngineSelectorProtocol {
        pinnedEngines.isEmpty && chosenNameEncoding == nil
            ? archiveEngineSelector
            : AutomaticEngineSelector(base: archiveEngineSelector, pinned: pinnedEngines, nameEncoding: chosenNameEncoding)
    }
    private let archiveTypeDetector: ArchiveTypeDetector
    
    private var tempDirectories: [URL] = []
    /// What was added and isn't saved yet is read on disk until it is.
    private var accessToUnsaved: [Sandbox.HeldAccess] = []
    /// Selections being extracted, which go on behind `isBusy`. Their temp files
    /// must not go away under them.
    private var runningExtractions = 0
    
    public var passwordProvider: ArchivePasswordUserProvider?
    public var folderAccessProvider: ArchiveFolderAccessUserProvider?
    /// Hands a plain (non-archive) file to the system after extraction. The app
    /// wires this to `NSWorkspace.shared.open`; the default is a no-op so Core
    /// carries no AppKit dependency and unit tests never launch an external app.
    public var openFileExternally: (URL) -> Void = { _ in }
    /// Brings forward the window that already has the archive at this url open,
    /// and says whether there was one. The app wires this to its window manager;
    /// the default finds none, so Core and the unit tests open in place.
    public var focusWindowHolding: (URL) -> Bool = { _ in false }
    /// Reads what is to be added from disk: `FileScanner`, off the main actor.
    /// A property so that a test can hand in one that fails.
    var scanFiles: @Sendable ([URL], String, ExtractionCancelFlag) async throws -> FileScan = { urls, base, cancel in
        try await FileScanner().scan(urls, under: base, cancel: cancel)
    }
    /// Where user-triggered extractions report their progress. Defaults to
    /// the app-wide center that feeds the extraction progress window;
    /// tests inject their own instance.
    public var progressCenter: ExtractionProgressCenter = .shared
    /// Where this state reads its settings: whether a save given no options
    /// leaves Mac-specific data out. Not the hidden files: that setting lives
    /// in the app group the extensions share, read through `Keys`. Tests
    /// inject their own.
    var defaults: UserDefaults = .standard
    /// Where the sort order is read: the app group, so the window and Quick
    /// Look list in the same order (#251 B9, H6). Tests inject their own.
    public var listDefaults: UserDefaults = .macPackerShared
    /// Where a save writes the archives inside, before they go into the
    /// archive around them. Tests inject their own.
    var scratchDirectory = FileManager.default.temporaryDirectory
    /// Passwords the user gave, by the file they were given for. One window can
    /// hold more than one archive: an archive inside the archive opens in the
    /// same tree, extracted to a temp file, and each can have its own password.
    /// Keyed by file, a password only ever goes to the file it was typed for.
    /// Emptied on every open and when the window closes.
    private var passwords: [URL: String] = [:]
    /// Bumped by every `open(url:)`. A load whose generation is stale has been
    /// superseded and must stop touching the state: two overlapping opens both
    /// wrote to it, so which archive the window ended up showing depended on
    /// which load happened to finish last.
    private var openGeneration = 0
    /// The archive's file as this window opened it. A pending removal names its
    /// entry by position in that file, so a save must not go ahead once anything
    /// else has written to it.
    private var openedFile: FileStamp?

    public private(set) var openTask: Task<Void, any Error>?
    /// The temporary files of what was closed last, removed off the main actor
    /// by `CacheCleaner`. They are gone once this ends.
    private(set) var cleanTask: Task<Void, Never>?
    /// The add started last. What it adds is read off the main actor, so it is
    /// there once this ends.
    public private(set) var addTask: Task<Bool, Never>?
    /// Adds started and not yet done. Nothing is saved before what they are
    /// reading is in the archive.
    private var pendingAdds = 0
    /// Stops the add that is reading right now.
    private var addCancel: ExtractionCancelFlag?
    /// Bumped by a cancel, so the adds waiting their turn go with the one that
    /// was reading: several files dropped together are one add each.
    private var addCancellations = 0
    /// Bumped whenever the archive in the window is replaced or closed, so an
    /// add that was reading for the one before can tell.
    private var contentGeneration = 0
    private var archiveLoader: ArchiveLoader?

    /// Hands a copy of an entry to the editor chosen in Settings. The app wires
    /// this to `NSWorkspace`; the default is a no-op, as for `openFileExternally`.
    public var openInEditor: (URL) -> Void = { _ in }
    /// The copies handed to an editor, which `takeBackEdits` reads back.
    private var editedCopies: [EditedCopy] = []
    /// Their folders. Not in `tempDirectories`: the editor still has the files
    /// open after the reload that follows a save.
    private var editDirectories: [URL] = []
    /// One on each copy's folder: a save in the editor comes back at once,
    /// also while the window is behind it.
    private var editWatchers: [FolderWatcher] = []

    public init(catalog: ArchiveTypeCatalog, engineSelector: ArchiveEngineSelectorProtocol) {
        self.catalog = catalog
        self.archiveEngineSelector = engineSelector
        self.archiveTypeDetector = ArchiveTypeDetector(catalog: catalog)
    }
}

extension ArchiveState {
    
    /// - Parameter asking: off for the open on hover, where a prompt would end
    ///   the drag: a password given earlier in the window is used all the
    ///   same. Its own, so that it asks for none in its place: a preview's
    ///   extraction running at the same time still asks.
    func makePasswordResolver(asking: Bool = true) -> ArchivePasswordResolver {
        return { @MainActor [weak self] request in
            guard let self else { return nil }

            // A repeat request means the password we last handed out did not
            // work, so the cached one is stale — drop it and ask again.
            // Serving the cache unconditionally used to spin the engine's retry
            // loop at full speed against the same wrong password, with no
            // prompt and no error: the "stuck at 0%, 100% CPU" report.
            if request.attempt > 1 {
                self.passwords.removeValue(forKey: request.url)
            } else if let password = passwords[request.url] {
                return password
            }

            // a drag opening an archive inside on hover can't be asked
            guard asking else {
                self.passwordWasWanted = true
                return nil
            }

            // if not cached, ask the user to provide the password
            passwordLog.notice("Password requested", context: [
                "archive": request.url.lastPathComponent,
                "attempt": String(request.attempt)
            ])
            let password = await self.passwordProvider?(request)
            if let password {
                self.passwords[request.url] = password
                passwordLog.info("Password accepted", context: ["archive": request.url.lastPathComponent])
            } else {
                passwordLog.notice("Password entry cancelled", context: ["archive": request.url.lastPathComponent])
            }

            return password
        }
    }

    /// How a `passwordCancelled` should be reported.
    ///
    /// Dismissing the prompt is the user's own choice, so the job just ends as
    /// cancelled. Having no prompt at all is different: an ArchiveState built
    /// with no `passwordProvider`, as Finder's "Extract Here" and QuickLook once
    /// were, used to fail on an encrypted archive with nothing shown and nothing
    /// extracted. That needs to be a failure with a message that says what to do.
    private func passwordCancelledOutcome() -> ExtractionJob.State {
        guard passwordProvider == nil else { return .cancelled }
        let openInApp = String(localized: "commonPasswordOpenInApp", defaultValue: "Open this archive in MacPacker to enter the password.", bundle: .main)
        // an archive being extracted is open, and has its name; without one the second sentence says it
        guard let name else { return .failed(openInApp) }
        return .failed(String(localized: "commonPasswordProtectedMessage", defaultValue: "“\(name)” is password protected.", bundle: .main) + " " + openInApp)
    }

    private func makeFolderAccessResolver() -> ArchiveFolderAccessResolver {
        return { @MainActor [weak self] fileURL in
            guard let self, let provider = self.folderAccessProvider else { return false }
            return await provider(fileURL)
        }
    }

    private func updateStatus(_ status: ArchiveStateStatus) {
        if status == .done {
            onStatusChange?(.done)
            updateStatus(.idle)
            return
        }
        self.status = status
        onStatusChange?(status)
    }
    
    private func updateStatusText(_ text: String?) {
        self.statusText = text
        onStatusTextChange?(text)
    }
    
    /// Resets the state of the archive
    private func reset() {
        // whatever is still being read for an add was meant for what goes now
        contentGeneration += 1
        addCancel?.cancel()
        addCancel = nil

        self.hasArchive = false
        self.canBeEdited = false
        self.nestedDiffs = [:]
        self.editableNested = []
        self.lockedNested = []
        // A failed open sets its reason after this, so its alert still shows.
        self.openError = nil
        self.saveError = nil

        self.url = nil
        self.openedFile = nil
        self.name = nil
        self.type = nil
        self.compositionType = nil
        self.ext = nil
        self.uncompressedSize = nil
        self.isEncrypted = nil
        self.diff = []
        self.accessToUnsaved = []

        self.root = nil
        // A reopen (e.g. after saving) reloads with fresh UUID-keyed entries.
        // Without clearing here the previous load's entries linger and merge
        // in, inflating counts and the tree — reset is a full teardown.
        self.entries = [:]

        updateStatusText(nil)
        
        self.isBusy = false
        self.isReloadNeeded = true
        
        self.selectedItem = nil
        self.selectedItems = []
        self.searchText = ""

        self.childItems = nil
        
        self.archiveLoader = nil
        
        self.passwords = [:]
        self.pinnedEngines = [:]
        self.activeEngine = nil
        self.nameEncoding = nil
        self.chosenNameEncoding = nil
        // The file it shows goes with the temp directories below.
        self.previewItemUrl = nil
        
        updateStatus(.idle)

        // saved, or the archive is gone; the copies stay unless `forgetEdits` ran
        cleanTask = Task { [tempDirectories] in await CacheCleaner().remove(tempDirectories) }
        tempDirectories = []
    }

    /// The window no longer shows the archive the copies were handed out for:
    /// nothing to take them back into. They go with the temporary files.
    private func forgetEdits() {
        tempDirectories += editDirectories
        editDirectories = []
        editedCopies = []
        editWatchers = []
    }
    
    /// Closing the window or the Quick Look preview: a load still running
    /// stops, so it can't bring its files back after they are gone.
    public func clean() {
        cancelCurrentOperation()
        forgetEdits()
        reset()
    }

    /// Dismisses the failed-open message once the user has seen it.
    public func clearOpenError() {
        openError = nil
    }

    /// Dismisses the failed-save message once the user has seen it.
    public func clearSaveError() {
        saveError = nil
    }
    
    /// Cancels the current operation which can be either loading the archive or extracting
    /// anything from the archive
    public func cancelCurrentOperation() {
        // also on every window close, when nothing is running
        if isBusy {
            log.notice("Stopping the running operation", context: [
                "file": url?.lastPathComponent ?? "-",
                "adding": "\(addCancel != nil)"
            ])
        }
        // Files being read for an add: stop reading, and leave the archive as
        // it is. Below is for a load, and ends in a reset.
        if let addCancel {
            addCancellations += 1
            addCancel.cancel()
            return
        }
        // An archive inside being unpacked in place: stop that, and nothing
        // more. The reset below emptied the whole window (#251 G6).
        if let inPlaceCancel {
            inPlaceCancel.cancel()
            return
        }
        // A save can't be stopped halfway, and the archive is open: the reset
        // below emptied the window while the save went on (#251 G6).
        if isSaving { return }

        openTask?.cancel()

        // Capture what is being cancelled before suspending. Awaiting the loader
        // is a suspension point, and a new open can start during it — that open
        // owns the state and has its own loader by the time this resumes, so
        // clearing and resetting blindly would wipe an archive the user just
        // opened successfully.
        let cancelledLoader = archiveLoader
        let generation = openGeneration

        Task {
            await cancelledLoader?.cancel()

            guard generation == openGeneration,
                  archiveLoader === cancelledLoader else { return }

            archiveLoader = nil
            reset()
        }
    }
    
    //
    // MARK: Search
    //

    public var isSearching: Bool { !searchText.isEmpty }

    /// Whether there is an enclosing folder to go up to.
    public var canGoUp: Bool {
        guard let selectedItem else { return false }
        return selectedItem.type != .root
    }

    /// Updates the live search. Every change re-filters the entries; clearing
    /// the text returns the table to the folder that was being browsed.
    public func search(_ text: String) {
        guard text != searchText else { return }
        searchText = text
        selectedItems = []
        isReloadNeeded = true
        loadChildren()
    }

    /// Navigation leaves search mode — going into a folder (or up) shows that
    /// folder, not the stale result list.
    private func clearSearch() {
        guard isSearching else { return }
        searchText = ""
    }

    /// All entries (any level) whose name contains the search text. Sorted
    /// like the browse view — dictionary order would make the results jump
    /// around on every keystroke.
    private func searchResults() -> [ArchiveItem] {
        let matches = entries.values.filter {
            $0.type != .root && $0.name.localizedCaseInsensitiveContains(searchText)
                && (showsHiddenFiles || !isInHiddenPath($0))
        }
        return sortedForDisplay(matches)
    }

    /// Settles two entries the chosen column cannot separate. Ties are the rule,
    /// not the exception — same name in two folders, same size, same timestamp —
    /// and `sorted(by:)` is free to order equal elements any way it likes, so
    /// without this the rows reshuffle as the search set narrows.
    private func isBeforeByPath(_ a: ArchiveItem, _ b: ArchiveItem) -> Bool {
        let cmp = (a.virtualPath ?? a.name).localizedStandardCompare(b.virtualPath ?? b.name)
        if cmp != .orderedSame { return cmp == .orderedAscending }
        return a.id.uuidString < b.id.uuidString
    }

    /// Whether `item` is hidden, or inside a folder that is. A search over all
    /// entries would find what hidden folders hold; browsing does not list
    /// them, though a window already inside one stays there.
    private func isInHiddenPath(_ item: ArchiveItem) -> Bool {
        var node: ArchiveItem? = item
        while let current = node, current.type != .root {
            if current.isHidden { return true }
            node = current.parent.flatMap { entries[$0] }
        }
        return false
    }

    /// The children of `node` the list shows: all of them, or all but the
    /// hidden ones. The archive window and the Quick Look outline both list
    /// through this.
    public func listedChildren(of node: ArchiveItem) -> [ArchiveItem] {
        let children = (node.children ?? []).compactMap { entries[$0] }
        return showsHiddenFiles ? children : children.filter { !$0.isHidden }
    }

    /// `listedChildren(of:)` in the order the list shows them, at any level:
    /// the folder the window shows, a folder opened below it, and every level
    /// of the Quick Look preview.
    public func displayedChildren(of node: ArchiveItem) -> [ArchiveItem] {
        sortedForDisplay(listedChildren(of: node))
    }

    public func loadChildren() {
        guard let selectedItem else { return }

        if isSearching {
            childItems = searchResults()
            return
        }

        childItems = displayedChildren(of: selectedItem)
    }

    /// Sorted by the column the user chose last, in the window or in Quick
    /// Look; until then by name, folders first (`Keys.sortOrder`).
    private func sortedForDisplay(_ items: [ArchiveItem]) -> [ArchiveItem] {
        let sortOrder = Keys.sortOrder(in: listDefaults)
        let defaultOrderColumn = sortOrder.column.rawValue
        let defaultOrderColumnAscending = sortOrder.ascending

        return items.sorted { a, b in
                switch defaultOrderColumn {
                case ArchiveSortOrder.name.rawValue:
                    if a.isFolder != b.isFolder {
                        return a.isFolder
                    }

                    let cmp = a.name.localizedStandardCompare(b.name)
                    if cmp != .orderedSame {
                        return defaultOrderColumnAscending ? cmp == .orderedAscending : cmp == .orderedDescending
                    }

                case ArchiveSortOrder.modificationDate.rawValue:
                    let lhs = a.modificationDate ?? .distantPast
                    let rhs = b.modificationDate ?? .distantPast

                    if lhs != rhs {
                        return defaultOrderColumnAscending ? lhs < rhs : lhs > rhs
                    }

                case ArchiveSortOrder.uncompressedSize.rawValue:
                    if a.uncompressedSize != b.uncompressedSize {
                        return defaultOrderColumnAscending
                        ? a.uncompressedSize < b.uncompressedSize
                        : a.uncompressedSize > b.uncompressedSize
                    }

                case ArchiveSortOrder.compressedSize.rawValue:
                    if a.compressedSize != b.compressedSize {
                        return defaultOrderColumnAscending
                        ? a.compressedSize < b.compressedSize
                        : a.compressedSize > b.compressedSize
                    }

                case ArchiveSortOrder.posixPermissions.rawValue:
                    let lhs = a.posixPermissions ?? 0
                    let rhs = b.posixPermissions ?? 0

                    if lhs != rhs {
                        return defaultOrderColumnAscending ? lhs < rhs : lhs > rhs
                    }

                default:
                    break
                }

                // the column above left them equal — settle it the same way every time
                return isBeforeByPath(a, b)
        }
    }

    /// This stream is the only way to get status from any engine in a concurrency safe way
    /// - Parameter stream: the stream from the engine
    /// - Returns: handler task that can be used for different actions like loading, extracting, ...
    private func receiveStatusUpdates(from stream: AsyncStream<EngineStatus>) -> Task<Void, Never> {
        let statusTask = Task {
            for await status in stream {
                switch status {
                case .cancelled:
                    updateStatusText(nil)
                    self.progress = nil
                    log.debug("status: cancelled")
                case .idle:
                    updateStatusText(nil)
                    self.progress = nil
                    log.debug("status: idle")
                case .processing(let progress, let activity):
                    switch activity {
                    case .buildingTree:
                        updateStatusText(String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main))
                    case .loadingEngine(_),
                         .engineLoaded(_, _),
                         .temporaryDirectoryCreated(_),
                         .entriesFound(_),
                         .entryExtracted(_),
                         .splitFirstVolume(_),
                         .archiveURLLost(typeID: _),
                         .invalidArchiveType(typeID: _):
                        updateStatusText(String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main))
                    }
                    if let progress {
                        self.progress = Int(progress)
                    }
                case .done:
                    updateStatusText(String(localized: "commonDone", defaultValue: "Done", bundle: .main))
                    self.progress = nil
                    log.debug("status: done")
                case .error(let error):
                    updateStatusText(error.localizedDescription)
                    self.progress = nil
                    log.error("engine status error", context: ["error": error.localizedDescription])
                }
            }
        }
        return statusTask
    }
    
    /// Checks if the given URL is an archive that we support
    /// - Parameter url: url to check
    /// - Returns: true in case it is a supported archive, false otherwise
    public func isSupportedArchive(url: URL) -> Bool {
        return archiveTypeDetector.detect(for: url) != nil
    }

    /// Extension-only check, for saying up front what a *drag* would do. The file
    /// isn't readable while it hovers — the sandbox grants access on the drop — so
    /// its content can't be sniffed and the name is all there is to go on.
    public func looksLikeArchive(url: URL) -> Bool {
        return archiveTypeDetector.detectByExtension(for: url, considerComposition: true) != nil
    }
    
    //
    // MARK: Create / Edit
    //
    
    /// `name` is what the window and the breadcrumb show until the archive is
    /// saved. Core has no string catalog, so the app passes its localized one.
    public func create(named name: String = "New Archive") {
        forgetEdits()
        reset()

        self.canBeEdited = true
        self.hasArchive = true
        // self.url = nil
        self.name = name
        // of the format new archives start in, until a save picks one; with no
        // file yet, it has no extension
        self.type = self.catalog.type(writtenAs: .newArchive)
        
        // Named like the archive, not "<root>": the breadcrumb shows this item,
        // and a placeholder there is the first thing a new archive shows.
        let root = ArchiveItem(name: self.name ?? "", virtualPath: "/", type: .root)
        self.root = root
        // among the entries, as an opened archive's top: the way up from a
        // row ends there, and a save finds the folder shown and the selection
        self.entries[root.id] = root

        self.isReloadNeeded = true
        
        self.selectedItem = root
        loadChildren()
    }
    
    /// Adds files and folders from disk where the window is; a folder goes in
    /// with everything it holds.
    ///
    /// They are read off the main actor, by `FileScanner`, so what was added
    /// is there once the returned task ends. An add started meanwhile waits its
    /// turn, and what it adds comes after.
    ///
    /// - Returns: the add. Its value is whether all of `urls` was added: a
    ///   folder that can't be read is left out, with the reason in `error`, and
    ///   so is one inside it.
    @discardableResult
    public func add(urls: [URL]) -> Task<Bool, Never> {
        add(urls: urls, cancel: ExtractionCancelFlag())
    }

    @discardableResult
    public func add(url: URL) -> Task<Bool, Never> {
        add(urls: [url])
    }

    /// Adds `urls` into `folder`, wherever the window is: a folder, or the
    /// top of an archive opened within this one that is open already. A file
    /// dropped on a row goes there (#251 G2).
    @discardableResult
    public func add(urls: [URL], into folder: ArchiveItem) -> Task<Bool, Never> {
        add(urls: urls, into: folder, cancel: ExtractionCancelFlag())
    }

    private func add(urls: [URL], into folder: ArchiveItem? = nil, cancel: ExtractionCancelFlag) -> Task<Bool, Never> {
        // Where the window is now is where it goes, wherever the window is by
        // the time it has been read; or the folder it was dropped on.
        let target = folder ?? selectedItem
        let generation = contentGeneration
        let cancellations = addCancellations
        let previous = addTask
        pendingAdds += 1
        let task = Task {
            _ = await previous?.value
            var added = false
            // unless it was cancelled while it waited its turn
            if cancellations == addCancellations {
                added = await scanAndAdd(urls, under: target, of: generation, cancel: cancel)
            }
            pendingAdds -= 1
            return added
        }
        addTask = task
        return task
    }

    /// - Parameters:
    ///   - target: the folder shown when the add was asked for
    ///   - generation: the archive the window held then
    private func scanAndAdd(
        _ urls: [URL],
        under target: ArchiveItem?,
        of generation: Int,
        cancel: ExtractionCancelFlag
    ) async -> Bool {
        guard !isSaving else {
            log.notice("Ignoring add — a save is in progress", context: ["files": "\(urls.count)"])
            return false
        }
        // `create`, `open` or closing the window replaced the archive this was
        // for: whatever the window shows now is not where it goes.
        guard let target, generation == contentGeneration else { return false }
        // An add names no entry by number, so this archive takes one whichever
        // engine read it: every save is 7-Zip's. One opened within it has to be
        // written back, by an engine that writes its format.
        guard archivesInsideCanBeWritten(down: target) else {
            log.notice("Ignoring add — the archive inside here can't be written", context: ["files": "\(urls.count)"])
            return false
        }
        // Paths are the archive's own: at the top of an archive opened within
        // this one, they start there, not at its name in the archive around it.
        let base = (target.archiveTypeId == nil && target.virtualPath?.isEmpty == false && target.virtualPath != "/")
            ? target.virtualPath! + "/" : ""

        isBusy = true
        addCancel = cancel
        updateStatus(.processing)
        updateStatusText(String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main))
        var scan: FileScan?
        var failure: String?
        do {
            scan = try await scanFiles(urls, base, cancel)
        } catch is CancellationError {
            // stopped on request: nothing was added, and nothing went wrong
        } catch {
            // Not swallowed with the cancel: the add would come back empty-handed
            // without a word, and a compress fail for no reason it could name.
            log.error("Failed to read what was to be added", context: ["error": String(describing: error)])
            failure = error.localizedDescription
        }

        // replaced while it was read: the same, and the busy state is no longer
        // this add's to clear
        guard generation == contentGeneration else { return false }
        isBusy = false
        addCancel = nil
        updateStatusText(nil)
        updateStatus(.done)
        if let failure {
            self.error = failure
        }
        // cancelled or failed, or the folder it was going into was removed meanwhile
        guard let scan, target === root || entries[target.id] != nil else { return false }

        put(scan, under: target)
        if let access = scan.access { accessToUnsaved.append(access) }
        if let unreadable = scan.unreadable {
            self.error = unreadable
        }
        self.isReloadNeeded = true
        loadChildren()
        return scan.unreadable == nil
    }

    /// Puts what a scan read under `target`, in one change to `entries` and one
    /// to `diff`. Both are published: changed entry by entry, every change
    /// copies the whole collection, and with 20,000 files that alone took most
    /// of 11 seconds (#278).
    ///
    /// A name the archive already holds is replaced, or the file the user meant
    /// to replace would still be in there next to its replacement. Except a
    /// folder over a folder: that one is merged into, so only the files that
    /// collide inside it are replaced and the rest of what it holds stays.
    private func put(_ scan: FileScan, under target: ArchiveItem) {
        var entries = self.entries
        var replaced = Removal()
        var additions: [ArchiveUpdateItem] = []
        additions.reserveCapacity(scan.entries.count)
        // What each scanned entry ended up as: itself, or the folder already
        // there that it was merged into.
        var placed: [ArchiveItem] = []
        placed.reserveCapacity(scan.entries.count)
        // The names taken in the folders that were there before this add. Only
        // there can anything collide: below a folder the add brought itself,
        // the disk has kept the names apart already.
        var taken: [UUID: [String: ArchiveItem]] = [:]

        for entry in scan.entries {
            let item = entry.item
            let parent = entry.parent.map { placed[$0] } ?? target
            let broughtWithItsFolder = entry.parent.map { placed[$0] === scan.entries[$0].item } ?? false
            if !broughtWithItsFolder {
                // taken out and put back, so that it is changed in place
                var names = taken.removeValue(forKey: parent.id) ?? Dictionary(
                    (parent.children ?? []).compactMap { entries[$0] }.map { ($0.name, $0) },
                    uniquingKeysWith: { first, _ in first })
                defer { taken[parent.id] = names }

                let existing = names[item.name]
                if let existing, existing.isFolder, item.isFolder {
                    placed.append(existing)
                    continue
                }
                if let existing {
                    var gone = Removal()
                    take(existing, outOf: &entries, into: &gone)
                    parent.removeChild(existing.id)
                    // Brought by this very add, by an earlier one of its files
                    // with the same name: not in `diff` yet for `drop` to find.
                    if self.entries[existing.id] == nil {
                        additions.removeAll { $0.addedPath.map(gone.pendingPaths.contains) ?? false }
                    }
                    replaced.formUnion(gone)
                }
                names[item.name] = item
                item.parent = parent.id
                parent.addChild(item.id)
            }
            entries[item.id] = item
            additions.append(entry.update)
            placed.append(item)
        }

        // into the archive the target lies in: this one, or one opened within it
        let owner = archive(holding: target)
        var diff = pendingChanges(of: owner)
        drop(replaced, from: &diff)
        diff.append(contentsOf: additions)
        self.entries = entries
        setPendingChanges(diff, of: owner)
        // an archive inside that was replaced takes its changes with it
        forgetChangesOfArchivesGone()
        if !replaced.isEmpty {
            // a replaced item must not stay selected — it is gone from `entries`
            selectedItems = selectedItems.filter { entries[$0.id] != nil }
        }
    }

    /// How a save ended.
    private enum SaveOutcome {
        case written
        case failed
        case cancelled
    }

    /// Makes this fresh state a new archive at `destination` holding `items`,
    /// written in one go: Quick Compress and the Finder's compress entries.
    ///
    /// Writes nothing once an item can't be read in full. Left out, it would
    /// leave an archive short of what was asked for that still reports done —
    /// for a single folder, an empty one (#278).
    ///
    /// - Parameter showingProgress: for a compress with no window of its own to
    ///   show its progress in — the Finder's entries. It is reported to the
    ///   progress center like an extraction: the progress window comes up once
    ///   it takes long enough, can cancel it, and stays up to say why it failed;
    ///   and the app asks before it quits in the middle of it.
    /// - Returns: whether the archive was written. When it was not, `error` says
    ///   why — unless it was cancelled.
    @discardableResult
    public func compress(
        _ items: [URL],
        to destination: URL,
        options: CompressionOptions? = nil,
        showingProgress: Bool = false
    ) async -> Bool {
        create()

        let cancel = ExtractionCancelFlag()
        // Before anything is read: reading a large folder is part of the wait.
        let job = showingProgress ? progressCenter.begin(
            kind: .compression,
            archiveName: destination.lastPathComponent,
            destination: destination.deletingLastPathComponent(),
            itemCount: items.count,
            totalBytes: nil
        ) : nil
        if let job {
            progressCenter.setOnCancel(job) { cancel.cancel() }
        }

        var outcome = SaveOutcome.failed
        if await add(urls: items, cancel: cancel).value {
            outcome = await startSave(to: destination, options: options, job: job, cancel: cancel)?.value ?? .failed
        } else if cancel.isCancelled {
            outcome = .cancelled
        }

        if let job {
            switch outcome {
            case .written: progressCenter.finish(job, .done)
            case .cancelled: progressCenter.finish(job, .cancelled)
            case .failed: progressCenter.finish(job, .failed(error ?? ""))
            }
        }
        return outcome == .written
    }

    /// Removes the given items (files or folders, including everything below
    /// them) from the archive. The removal is recorded in the diff — `save()`
    /// applies it to the file.
    public func remove(items: [ArchiveItem]) {
        guard canBeEdited else { return }
        guard !isSaving else {
            log.notice("Ignoring delete — a save is in progress", context: ["items": "\(items.count)"])
            return
        }
        guard canRemove(items) else {
            log.notice("Ignoring delete — nothing this archive can remove", context: ["items": "\(items.count)"])
            return
        }

        // One change to `entries` and one to each archive's changes, as for an
        // add: see `put`. Each removal goes to the archive the item lies in.
        var entries = self.entries
        var removals: [UUID?: (archive: ArchiveItem?, removal: Removal)] = [:]
        for item in items {
            let owner = item.parent.flatMap { self.entries[$0] }.flatMap(archive(holding:))
            var removal = removals[owner?.id]?.removal ?? Removal()
            take(item, outOf: &entries, into: &removal)
            removals[owner?.id] = (owner, removal)
            if let parentId = item.parent {
                entries[parentId]?.removeChild(item.id)
            }
        }
        for (archive, removal) in removals.values {
            var diff = pendingChanges(of: archive)
            drop(removal, from: &diff)
            setPendingChanges(diff, of: archive)
        }
        self.entries = entries
        forgetChangesOfArchivesGone()
        let removal = removals.values.reduce(into: Removal()) { $0.formUnion($1.removal) }

        log.notice("Marked items for removal", context: [
            "items": "\(items.count)",
            "archiveEntries": "\(removal.indices.count)",
            "pendingAdds": "\(removal.pendingPaths.count)"
        ])

        selectedItems = []
        isReloadNeeded = true
        loadChildren()
    }

    /// What was pending inside an archive that is gone, removed or replaced,
    /// goes with it: a save would look for it in vain, and refuse.
    private func forgetChangesOfArchivesGone() {
        for id in nestedDiffs.keys where entries[id] == nil {
            nestedDiffs[id] = nil
        }
    }

    /// What taking items out of the tree comes to in the diff.
    private struct Removal {
        /// Entries the archive on disk has: a save removes them.
        var indices: Set<UInt32> = []
        /// Additions not saved yet: dropped from the diff again.
        var pendingPaths: Set<String> = []

        var isEmpty: Bool { indices.isEmpty && pendingPaths.isEmpty }

        mutating func formUnion(_ other: Removal) {
            indices.formUnion(other.indices)
            pendingPaths.formUnion(other.pendingPaths)
        }
    }

    /// Depth-first: takes `item` and all of its descendants out of `entries`,
    /// and notes what that comes to in the diff. An archive opened within this
    /// one goes as the entry it is: what it holds leaves the tree with it, but
    /// belongs to that archive, numbered as that one's entries.
    private func take(
        _ item: ArchiveItem,
        outOf entries: inout [UUID: ArchiveItem],
        into removal: inout Removal,
        inThisArchive: Bool = true
    ) {
        for childId in item.children ?? [] {
            if let child = entries[childId] {
                take(child, outOf: &entries, into: &removal,
                     inThisArchive: inThisArchive && item.archiveTypeId == nil)
            }
        }
        if inThisArchive {
            if let index = item.index {
                removal.indices.insert(index)
            } else if let path = item.virtualPath, path != "/" {
                removal.pendingPaths.insert(path)
            }
        }
        entries.removeValue(forKey: item.id)
    }

    /// Records in `diff` that what `removal` names is gone.
    private func drop(_ removal: Removal, from diff: inout [ArchiveUpdateItem]) {
        // pending (unsaved) additions are simply dropped from the diff
        if !removal.pendingPaths.isEmpty {
            diff.removeAll { $0.addedPath.map(removal.pendingPaths.contains) ?? false }
        }
        // entries that exist in the archive on disk are removed on save
        diff.append(contentsOf: removal.indices.sorted().map { .remove(sourceIndex: $0) })
    }

    /// Opens a dropped file in this window: a supported archive is opened directly,
    /// unless another window has it open already — that one comes forward instead;
    /// anything else becomes the first entry of a new archive. `open`/`create` reset
    /// the state, so this replaces whatever is currently loaded.
    public func openDropped(url: URL) {
        if isSupportedArchive(url: url) {
            guard !focusWindowHolding(url) else { return }
            open(url: url)
        } else {
            create()
            add(url: url)
        }
    }

    /// Whether there are unsaved changes (pending additions/removals).
    public var hasPendingChanges: Bool { !diff.isEmpty || nestedDiffs.values.contains { !$0.isEmpty } }

    /// What is on its way into the pending changes: a save in an editor not
    /// taken back yet, which this takes back now, and files still being read.
    ///
    /// - Returns: a task that ends once they are in, nil if nothing is on its way.
    public func settleChanges() -> Task<Void, Never>? {
        takeBackEdits()
        // the adds run in turn: the last one is over once all are
        guard pendingAdds > 0, let addTask else { return nil }
        return Task { _ = await addTask.value }
    }

    /// `hasPendingChanges` as it changes, from the values published: a
    /// subscriber reading the property instead would see the one before.
    public var pendingChangesPublisher: AnyPublisher<Bool, Never> {
        $diff.combineLatest($nestedDiffs)
            .map { diff, nested in !diff.isEmpty || nested.values.contains { !$0.isEmpty } }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Whether `items` can be removed: each from an archive that can be
    /// written, inside archives that can all be written (#251 G5). The row of
    /// an archive opened within this one is the entry of the archive around it.
    public func canRemove(_ items: [ArchiveItem]) -> Bool {
        // the top level is not always among the entries: a new archive keeps it apart
        !items.isEmpty && items.allSatisfy { item in
            (item.parent.flatMap { entries[$0] } ?? root).map(canChange) ?? false
        }
    }

    /// Whether files can be added where the window is, also inside an archive
    /// opened within this one (#251 G5).
    public var canAddHere: Bool {
        selectedItem.map(canChange) ?? false
    }

    /// What a file dropped outside the list's rows does. Inside an archive
    /// that can't be written it is refused, as the rows refuse it: added
    /// there, it went nowhere without a word.
    public var dropZoneOutsideTheRows: ArchiveDropZone {
        guard hasArchive, canBeEdited else { return .open }
        return canAddHere ? .add : .refused
    }

    /// Whether what `folder` holds can change: this archive can be written, no
    /// save is under way, and so can every archive opened within it on the way
    /// down to `folder`. A zip inside a rar can't: the rar can't take it back.
    public func canChange(_ folder: ArchiveItem) -> Bool {
        canBeEdited && !isSaving && archivesInsideCanBeWritten(down: folder)
    }

    /// Whether every archive within this one on the way down to `folder` can
    /// be written.
    private func archivesInsideCanBeWritten(down folder: ArchiveItem) -> Bool {
        archiveThatCantBeChanged(down: folder) == nil
    }

    /// The outermost archive within this one, on the way down to `folder`, that
    /// can't be written, so nothing below it changes: the one a hint names.
    /// One opened is judged by the engine that read it; one not read yet (still
    /// closed, or locked to a drag), by whether any engine writes its format.
    public func archiveThatCantBeChanged(down folder: ArchiveItem) -> ArchiveItem? {
        pathUp(from: folder).last { current in
            if current.archiveTypeId != nil, current.children != nil {
                return !editableNested.contains(current.id)
            }
            guard current.type == .file, current.children == nil,
                  let detected = archiveTypeDetector.detectByExtension(for: URL(fileURLWithPath: current.name), considerComposition: true)
            else { return false }
            // a compound (tar.gz) is never written in place
            return detected.composition != nil || !detected.type.engines.contains { $0.canEdit }
        }
    }

    /// The archive opened within this one that `folder` lies in, or is: its
    /// changes are written into it. Nil for this archive itself.
    private func archive(holding folder: ArchiveItem) -> ArchiveItem? {
        pathUp(from: folder).first { $0.archiveTypeId != nil }
    }

    /// The pending changes of `archive`, this one's for nil.
    private func pendingChanges(of archive: ArchiveItem?) -> [ArchiveUpdateItem] {
        archive.map { nestedDiffs[$0.id] ?? [] } ?? diff
    }

    private func setPendingChanges(_ changes: [ArchiveUpdateItem], of archive: ArchiveItem?) {
        if let archive {
            nestedDiffs[archive.id] = changes.isEmpty ? nil : changes
        } else {
            diff = changes
        }
    }

    /// Whether there is an archive file to preview, extract or test from: the
    /// start page and a new archive never saved have none, and a save is
    /// rewriting it.
    public var canReadArchive: Bool {
        url != nil && root != nil && !isSaving
    }

    /// Saves the pending changes.
    ///
    /// - For an archive loaded from disk, the changes are applied in place.
    ///   A `destination` makes it a Save As: the archive is written again with
    ///   `options`, onto its own file too.
    /// - For a new archive (never saved), `destination` is required — that's
    ///   where the archive is created.
    ///
    /// After a successful write the archive is reloaded from disk so the
    /// shown entries (and their source indices) match the file again. The
    /// write itself is `ArchiveSaver`'s; this keeps the window's state.
    @discardableResult
    public func save(
        to destination: URL? = nil,
        options: CompressionOptions? = nil
    ) -> Task<Void, Never>? {
        guard let saving = startSave(to: destination, options: options, job: nil, cancel: nil) else { return nil }
        return Task { _ = await saving.value }
    }

    /// - Parameters:
    ///   - job: the progress center's job the write reports its bytes to, if it has one
    ///   - cancel: set to stop the write; what it had written by then is removed
    private func startSave(
        to destination: URL?,
        options: CompressionOptions?,
        job: UUID?,
        cancel: ExtractionCancelFlag?
    ) -> Task<SaveOutcome, Never>? {
        guard !isSaving else {
            log.notice("Ignoring save — a save is already in progress")
            return nil
        }
        // What is still being read is not in `diff` yet: saved now, the archive
        // would be written without it.
        guard pendingAdds == 0 else {
            log.notice("Ignoring save — files are still being added")
            return nil
        }
        guard let target = destination ?? url else { return nil }
        // Save with nothing pending is a no-op. A Save As is not, even of a clean
        // archive onto its own file: its options have to reach every entry.
        guard hasPendingChanges || destination != nil else { return nil }
        // Given no options, the format follows the target's name, and which
        // name is which format's is the catalog's to say — a `jar` is a zip. A
        // name that says nothing is written as a new archive starts out. For a
        // Save in place neither matters: the writer asks 7-Zip what the archive is.
        let format = catalog.writtenFormat(forExtension: target.pathExtension) ?? .newArchive
        // With the changes of this archive, and of the archives opened within
        // it once they are written: known only then.
        let makeSaver = { [self] (items: [ArchiveUpdateItem]) in ArchiveSaver(
            source: url,
            // From the file's name, by the catalog's split patterns — not by
            // comparing it with `name`, which follows an archive opened inside
            // this one.
            splitArchiveName: url.flatMap { url in
                let setName = splitSetName(for: url)
                return setName == url.lastPathComponent ? nil : setName
            },
            sourceAsOpened: openedFile,
            target: target,
            items: items,
            options: options ?? CompressionOptions(
                format: format, excludeMacData: defaults.bool(forKey: Keys.excludeMacData)),
            isSaveAs: destination != nil,
            sourcePassword: url.flatMap { passwords[$0] },
            sourceNameEncoding: chosenNameEncoding,
            passwordResolver: makePasswordResolver(),
            folderAccessProvider: folderAccessProvider,
            onProgress: { [weak self, progressCenter] completed, total, date in
                self?.progress = Int((completed * 100) / total)
                if let job {
                    progressCenter.reportEngineProgress(
                        job, completed: Int64(completed), total: Int64(total), at: date)
                }
            },
            cancel: cancel) }

        isSaving = true
        isBusy = true
        progress = 0
        updateStatus(.processing)
        updateStatusText(String(localized: "archiveStatusSaving", defaultValue: "Saving", bundle: .main))
        log.notice("Saving archive", context: [
            "target": target.lastPathComponent,
            "changes": "\(diff.count)",
            "new": "\(url == nil)"
        ])

        // Where the archives inside are written, gone once the save is over,
        // gone through or not: the next try writes them anew.
        let scratch = scratchDirectory.appendingPathComponent("written-\(UUID().uuidString)")
        return Task {
            defer { try? FileManager.default.removeItem(at: scratch) }
            let outcome: SaveOutcome
            do {
                let items = try await writeBackNestedArchives(into: scratch, cancel: cancel)
                let saved = try await makeSaver(items).save()
                diff.removeAll()
                nestedDiffs.removeAll()
                self.progress = nil
                log.notice("Archive saved", context: ["target": target.lastPathComponent])

                // The list where it was, found again by name: the reload makes
                // every entry anew (#251 G7, C2).
                let shown = selectedItem.flatMap(namesFromTop(of:))
                let selected = selectedItems.compactMap(namesFromTop(of:))
                // And the archives inside that were open, outer ones first,
                // with their passwords: the folder shown, the selection and
                // the rows open may lie in them.
                let openInside = entries.values
                    .filter { $0.type != .root && $0.archiveTypeId != nil && $0.children != nil }
                    .compactMap { inner in
                        namesFromTop(of: inner).map { (names: $0, password: inner.url.flatMap { passwords[$0] }) }
                    }
                    .sorted { $0.names.count < $1.names.count }

                // reload from disk so entries and indices reflect the file
                let engines = pinnedEngines
                let chosenEncoding = chosenNameEncoding
                let readEncoding = nameEncoding
                open(url: saved.url)
                // Known already — reopening must not ask again. Set after open(),
                // which starts by forgetting every password, and before the first
                // await, so the load has not asked yet.
                if let password = saved.password {
                    passwords[saved.url] = password
                }
                // Likewise the engine: it is still the archive the window opened,
                // whatever Settings have said since.
                pinnedEngines = engines
                chosenNameEncoding = chosenEncoding
                _ = try? await openTask?.value
                // Fewer names can tell a different story, while no byte of them
                // changed: `文档` alone reads as Korean.
                // ponytail: for this window. Opened anew, that is what it reads as.
                if let readEncoding, let nameEncoding, nameEncoding != readEncoding {
                    readNames(as: readEncoding)
                    _ = try? await openTask?.value
                }
                // Opened again without a prompt: one whose password isn't
                // known stays closed, and the window stays above it.
                for inner in openInside {
                    guard let item = entry(atNamesFromTop: inner.names), item.children == nil else { continue }
                    try? await openInPlace(item: item, askingForPassword: false, cancel: nil, password: inner.password)
                }
                if let shown, !shown.isEmpty, let folder = entry(atNamesFromTop: shown), folder.isFolder || folder.children != nil {
                    selectedItem = folder
                    loadChildren()
                }
                selectedItems = selected.compactMap(entry(atNamesFromTop:))
                rereadsAfterSave += 1
                isReloadNeeded = true
                self.isSaving = false
                outcome = .written
            } catch SevenZipError.cancelled {
                // Stopped on request, and nothing half-written is left behind:
                // not a failure, and what was pending still is.
                log.notice("Archive save cancelled", context: ["target": target.lastPathComponent])
                self.isBusy = false
                self.isSaving = false
                self.progress = nil
                updateStatusText(nil)
                updateStatus(.done)
                outcome = .cancelled
            } catch {
                log.error("Archive save failed", context: [
                    "target": target.lastPathComponent,
                    "error": String(describing: error)
                ])
                self.error = error.localizedDescription
                self.saveError = error.localizedDescription
                self.isBusy = false
                self.isSaving = false
                self.progress = nil
                updateStatusText(nil)
                updateStatus(.done)
                outcome = .failed
            }
            // saved in the editor meanwhile, and left alone until here, written
            // or not: a window that closes after its save would drop it
            _ = await takeBackEdits()?.value
            return outcome
        }
    }
    
    //
    // MARK: Open
    //
    
    /// Opens the given url.
    /// - Parameter url: url of the archiver to open
    /// The archive's display name. For a split volume, the name the set reassembles
    /// to — the base with the volume suffix replaced by the format's extension
    /// (`split.z02`/`split.zip` → `split.zip`, `x.zip.003` → `x.zip`) — so the title
    /// names the set, not the specific part opened. Purely lexical, no file read;
    /// plain archives keep their file name.
    private func splitSetName(for url: URL) -> String {
        let file = url.lastPathComponent
        for split in catalog.allSplits()
        where file.range(of: split.pattern, options: [.regularExpression, .caseInsensitive]) != nil {
            // the format's extension, not its catalog id: a 7z set is "x.7z", not "x.7zip"
            let ext = catalog.getType(for: split.format)?.extensions.first ?? split.format
            return file.replacingOccurrences(of: split.pattern, with: ".\(ext)",
                                             options: [.regularExpression, .caseInsensitive])
        }
        return file
    }

    public func open(url: URL) {
        // A second open supersedes the first. Without cancelling, the earlier
        // task keeps running against the same state.
        openTask?.cancel()
        openGeneration += 1
        let generation = openGeneration

        // Another archive. A reload of this one keeps the copies an editor has
        // open: after a save, also a Save As to another name, or with other
        // name encodings.
        if url != self.url && !isSaving {
            forgetEdits()
        }
        reset()
        updateStatus(.processing)
        
        self.hasArchive = true
        self.isBusy = true
        self.error = nil
        self.url = url
        // before the load reads it, so a write during the load counts too
        self.openedFile = FileStamp(url)
        self.name = splitSetName(for: url)
        self.ext = url.pathExtension
        // The steps of an open are notices, the level macOS keeps for the logs
        // a user exports: where they stop is where a load hung (#413).
        log.notice("Opening archive", context: ["file": url.lastPathComponent, "ext": url.pathExtension])
        let start = Date()

        openTask = Task {
            do {
                let passwordResolver = makePasswordResolver()
                let archiveLoader = ArchiveLoader(
                    archiveTypeDetector: self.archiveTypeDetector,
                    archiveEngineSelector: self.effectiveEngineSelector,
                    passwordResolver: passwordResolver,
                    folderAccessResolver: makeFolderAccessResolver()
                )
                self.archiveLoader = archiveLoader
                
                let stream = await archiveLoader.statusStream()
                let statusTask = receiveStatusUpdates(from: stream)
                defer { statusTask.cancel() }
                
                updateStatusText(String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main))
                let loaderResult = try await archiveLoader.loadEntries(url: url)
                // why does root have itself as child here?
                if let tempDirectory = loaderResult.tempDirectory {
                    tempDirectories.append(tempDirectory)
                }
                
                try Task.checkCancellation()
                guard generation == self.openGeneration else { return }

                if loaderResult.error != nil {
                    updateStatusText(String(localized: "errorOpenArchive", defaultValue: "Could not open archive", bundle: .main))
                    self.error = loaderResult.error
                    log.error("Archive load reported an error", context: ["file": url.lastPathComponent, "error": loaderResult.error ?? "?"])
                }
                self.root = loaderResult.root
                self.selectedItem = loaderResult.root
                
                self.type = loaderResult.type
                self.compositionType = loaderResult.compositionType
                // Split archive: show the canonical first volume as the window
                // identity, whichever part the user actually opened.
                if let firstVolume = loaderResult.firstVolumeURL {
                    self.url = firstVolume
                }
                // Changed only by an engine that writes the format, since a
                // change names entries by the numbers of the engine that listed
                // them. XAD only reads, and 7-Zip's writer would take its numbers
                // for other entries.
                if let type, let used = loaderResult.engineType,
                   type.engines.contains(where: { $0.id == used.configId && $0.canEdit }) {
                    canBeEdited = true
                }
                
                self.uncompressedSize = loaderResult.uncompressedSize
                self.isEncrypted = loaderResult.isEncrypted
                self.nameEncoding = loaderResult.nameEncoding
                // The archive stays with the engine that read it (see
                // `pinnedEngines`). That may be a fallback, when the configured
                // engine cannot read this archive: the first extraction would
                // otherwise resolve the failing engine all over again.
                self.activeEngine = loaderResult.engineType
                if let used = loaderResult.engineType {
                    pinnedEngines[loaderResult.type.id] = used
                    if used != archiveEngineSelector.engineType(for: loaderResult.type.id) {
                        log.notice("Engine pinned for this archive", context: [
                            "file": url.lastPathComponent,
                            "type": loaderResult.type.id,
                            "engine": used.configId
                        ])
                    }
                }

                updateStatusText(String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main))
                
                try Task.checkCancellation()
                
                // buildTree synthesizes the directories the archive has no entry
                // for, so its result carries the entries — loaderResult.entries
                // is a snapshot from before and misses them.
                var loadedEntries = loaderResult.entries
                if !loaderResult.hasTree {
                    let builderResult = await archiveLoader.buildTree(at: loaderResult.root)
                    // keep a load error — a clean tree build does not undo it
                    self.error = builderResult.error ?? self.error
                    loadedEntries = builderResult.entries
                    if let treeError = builderResult.error {
                        log.error("Tree build failed", context: ["file": url.lastPathComponent, "error": treeError])
                    }
                }
                self.entries.merge(loadedEntries, uniquingKeysWith: { lhs, _ in lhs })
                self.entries[loaderResult.root.id] = root

                loadChildren()
                log.notice("Archive ready to display", context: [
                    "file": url.lastPathComponent,
                    "entries": "\(self.entries.count)",
                    "topLevelItems": "\(self.childItems?.count ?? 0)",
                    "hasTree": "\(loaderResult.hasTree)",
                    "seconds": String(format: "%.3f", Date().timeIntervalSince(start))
                ])

                updateStatusText(nil)
                
                self.selectedItems = []
                
                self.isBusy = false
                self.isReloadNeeded = true
                self.archiveLoader = nil
                
                try Task.checkCancellation()
            } catch is CancellationError {
                log.notice("Archive load stopped", context: [
                    "file": url.lastPathComponent,
                    "superseded": "\(generation != self.openGeneration)",
                    "seconds": String(format: "%.3f", Date().timeIntervalSince(start))
                ])
                // Cancelled because a newer open replaced this one: that open now
                // owns the state, so leave it alone.
                guard generation == self.openGeneration else { return }
                reset()
            } catch ArchiveError.passwordCancelled {
                // Dismissing the prompt is the user's choice, not a failed
                // open. In particular, do not present "Could not open archive".
                log.notice("Archive open stopped at a cancelled password prompt", context: [
                    "file": url.lastPathComponent,
                    "seconds": String(format: "%.3f", Date().timeIntervalSince(start))
                ])
                guard generation == self.openGeneration else { return }
                reset()
            } catch ArchiveError.invalidArchive(let message) {
                // Half a dozen different failures land here — undetectable type,
                // no engine for the type, an engine that can't read this variant,
                // declined folder access. Logging just "unsupported" made them
                // indistinguishable in a bug report, so carry the reason.
                log.notice("Unsupported or invalid archive", context: [
                    "file": url.lastPathComponent,
                    "reason": message
                ])
                guard generation == self.openGeneration else { return }
                reset()
                self.error = message
                self.openError = message
            } catch {
                log.error("Failed to open archive", context: ["file": url.lastPathComponent, "error": error.localizedDescription])
                guard generation == self.openGeneration else { return }
                reset()
                self.error = error.localizedDescription
                self.openError = error.localizedDescription
            }
            
            updateStatus(.done)
        }
    }
    
    /// Lists the archive again with its names read in `encoding`, or as detected
    /// for `nil`, from here on and for everything extracted from it. Nothing
    /// changes in the file. Refused with changes pending: the listing they are
    /// about goes.
    public func readNames(as encoding: ArchiveNameEncoding?) {
        guard let url, !hasPendingChanges, !isBusy, runningExtractions == 0, encoding != chosenNameEncoding
        else { return }
        let known = passwords
        let engines = pinnedEngines
        open(url: url)
        // Like the password and the engine after a save: set after open(), which
        // forgets them, and before the load gets to run.
        passwords = known
        pinnedEngines = engines
        chosenNameEncoding = encoding
    }

    public func open(item: ArchiveItem) {
        Task {
            do {
                try await openAsync(item: item)
            } catch is CancellationError {
                finishOpeningItemAfterCancellation()
            } catch ArchiveError.passwordCancelled {
                finishOpeningItemAfterCancellation()
            } catch {
                self.error = error.localizedDescription

                self.isBusy = false
                self.isReloadNeeded = true
                self.selectedItems = []

                updateStatusText(nil)
                updateStatus(.done)
            }
        }
    }

    private func finishOpeningItemAfterCancellation() {
        // Keep the row and current archive as they were. Cancelling a password
        // prompt or the open itself needs no error alert or status failure.
        isBusy = false
        isReloadNeeded = true
        selectedItems = []
        updateStatusText(nil)
        updateStatus(.done)
    }
    
    public func openAsync(item: ArchiveItem) async throws {
        updateStatus(.processing)
        
        switch item.type {
        case .file:
            // If it is a file, check first if it has children > this can
            // only happen if the file is an archive and if the archive
            // was temporarily extracted before
            if item.children == nil {
                // If the children is nil, then we need to figure out if this
                // is an archive that we actually support, or whether it is
                // a regular file.
                //
                // 1. Regular File: Open the file using the system default editor
                // 2. Archive File: Extract the archive to a temporary internal
                //                  location, and extend the hiearchy accordingly.
                //                  Then set the item.
                self.isBusy = true
                self.error = nil
                updateStatusText(String(localized: "commonExtracting", defaultValue: "Extracting", bundle: .main))
                
                try await openFile(item)
            } else {
                // Do nothing here. It is an archive. It is extracted already.
                // We have updated the hierarchy already. Just select the item
                clearSearch()
                self.selectedItem = item
                loadChildren()
            }
        case .archive:
            // TODO: This can never happen as each archive is also of type .file > Remove .archive as a type
            break
        case .virtual:
            clearSearch()
            self.selectedItem = item
            loadChildren()
            break
        case .directory:
            clearSearch()
            self.selectedItem = item
            loadChildren()
            break
        case .root:
            clearSearch()
            self.selectedItem = item
            loadChildren()
            break
        case .unknown:
            log.error("Unhandled ArchiveItem.Type: \(item.name)")
            break
        }
        
        self.isBusy = false
        self.isReloadNeeded = true
        self.selectedItems = []
        
        updateStatusText(nil)
        updateStatus(.done)
    }
    
    /// Opens the parent of the current view
    public func openParent() {
        updateStatus(.processing)

        let endsSearch = isSearching
        clearSearch()

        if selectedItem?.type == .root {
            // Nothing above. A search ends anyway: show the top level again.
            if endsSearch {
                selectedItems = []
                loadChildren()
                isReloadNeeded = true
            }
            updateStatus(.done)
            return
        }
        
        let previousItem = selectedItem
        
        selectedItem = entries.first(where: { $0.key == selectedItem?.parent })?.value
        loadChildren()
        
        self.isReloadNeeded = true
        
        if let previousItem {
            self.selectedItems = [previousItem]
        } else {
            self.selectedItems = []
        }
        
        updateStatus(.done)
    }
    
    /// Opens an item upon double click (typical use case). When the double clicked item is
    /// an archive that we know, we're extracting it into a temp folder and extending our current tree
    /// and show the content seamlessly in the archive window. If this is a regular file, we're extracting
    /// it still, but also open the file using the system editor.
    ///
    /// NOTE: The item has to be a .file.
    ///
    /// - Parameter item: file to open
    public func openFile(_ item: ArchiveItem) async throws {
        try await openFile(item, navigating: true)
    }

    /// Opens an archive inside the archive where it is listed, on its triangle:
    /// what it holds hangs below its row, and the window stays where it is,
    /// in its folder, with its title, selection and search (#251 B15). The
    /// Quick Look preview opens one the same way. A file that turns out to be
    /// no archive is left alone: nothing opens in another app.
    ///
    /// - Parameters:
    ///   - askingForPassword: off while a drag opens it on hover, where a
    ///     prompt would end the drag. One that needs a password nobody gave yet
    ///     then stays closed and joins `lockedNested` (#251 G2).
    ///   - cancel: set when the drag has moved on before it was unpacked: the
    ///     extraction stops, and so does the rest.
    public func openInPlace(item: ArchiveItem, askingForPassword: Bool = true, cancel: ExtractionCancelFlag? = nil) async throws {
        try await openInPlace(item: item, askingForPassword: askingForPassword, cancel: cancel, password: nil)
    }

    /// - Parameter password: the one it was opened with before a save read
    ///   the archive anew: its file is new, and `passwords` has it no more.
    private func openInPlace(item: ArchiveItem, askingForPassword: Bool, cancel: ExtractionCancelFlag?, password: String?) async throws {
        // One after the other: a drop on an archive a hover is still opening
        // waits for that open, and finds it open, or locked.
        let previous = openingInPlace
        let opening = Task { @MainActor [weak self] () throws -> Void in
            await previous?.value
            try await self?.openInPlaceNow(item: item, askingForPassword: askingForPassword, cancel: cancel, password: password)
        }
        openingInPlace = Task { _ = await opening.result }
        try await opening.value
    }

    private func openInPlaceNow(item: ArchiveItem, askingForPassword: Bool, cancel: ExtractionCancelFlag?, password: String?) async throws {
        guard item.type == .file, item.children == nil else { return }
        // what the status bar's Cancel stops, there before its button shows
        let stop = cancel ?? ExtractionCancelFlag()
        inPlaceCancel = stop
        updateStatus(.processing)
        isBusy = true
        error = nil
        updateStatusText(String(localized: "commonExtracting", defaultValue: "Extracting", bundle: .main))
        passwordWasWanted = false
        defer {
            inPlaceCancel = nil
            isBusy = false
            updateStatusText(nil)
            updateStatus(.done)
        }
        do {
            try await openFile(item, navigating: false, asking: askingForPassword, cancel: stop, password: password)
        } catch {
            // unpacking it wanted the password of the archive around it, which
            // a hover doesn't ask for: locked all the same
            if passwordWasWanted { lockedNested.insert(item.id) }
            throw error
        }
        if item.children == nil, passwordWasWanted {
            lockedNested.insert(item.id)
        } else {
            lockedNested.remove(item.id)
        }
    }


    /// A temporary folder no longer needed, deleted now rather than when the
    /// window closes.
    private func forget(_ directory: URL) async {
        tempDirectories.removeAll { $0 == directory }
        await CacheCleaner().remove([directory])
    }

    /// - Parameters:
    ///   - navigating: whether the window goes into an archive it finds, or
    ///     opens it in place below its row.
    ///   - asking: off for the open on hover, which asks for no password
    ///   - password: the archive's own, known already
    private func openFile(
        _ item: ArchiveItem,
        navigating: Bool,
        asking: Bool = true,
        cancel: ExtractionCancelFlag? = nil,
        password: String? = nil
    ) async throws {
        // We check by extension here because we don't want to end up
        // opening files like .xlsx as an archive. An Excel file (or any
        // other archived file that is basically a .zip file) should be
        // extracted and treated like an Excel file instead of an archive
        //
        // A name without an extension doesn't say what a file is, so its bytes
        // do: what an installer package installs is an archive, `Payload`.
        //
        // TODO: Add the possibility via right click menu in MacPacker
        //       to open the file as archive instead.
        let archiveType = { [self] (url: URL) in
            let detected = url.pathExtension.isEmpty
                ? archiveTypeDetector.detect(for: url, considerComposition: true)
                : archiveTypeDetector.detectByExtension(for: url, considerComposition: true)
            return detected.map(\.type.id)
        }

        let passwordResolver = makePasswordResolver(asking: asking)
        let tempDirs = ExtractionTempDirectories()
        let archiveExtractor = ArchiveExtractor(
            archiveEngineSelector: self.effectiveEngineSelector,
            passwordResolver: passwordResolver,
            onTempDirectoryCreated: { tempDirs.add($0) }
        )

        // Added but not saved yet: an archive opens from a copy, as one in the
        // archive does from what it is unpacked to, so that what is changed in
        // it later is not changed on disk. Any other file is where it is.
        if let disk = item.diskURL, item.isUnsavedLink || archiveType(disk) == nil {
            try await archiveExtractor.requireOnDisk(disk)
            if navigating { openFileExternally(disk) }
            return
        }

        // Extract the item first as we have to either open it in the system
        // default preview or treat it as an archive
        let batchResolver = ArchiveBatchResolver()
        guard let batch = try batchResolver.resolveBatches(for: [item], in: entries, using: self.effectiveEngineSelector).first else {
            throw ArchiveError.extractionFailed("Could not resolve batch for extraction")
        }
        // stopped when a drag has moved on before it was unpacked
        var stopWhenCancelled: ArchiveExtractionProgress?
        if let cancel {
            stopWhenCancelled = { _, _ in !cancel.isCancelled }
        }
        let archiveExtractionResult: SingleExtractionResult
        do {
            archiveExtractionResult = try await archiveExtractor.extract(
                batch: batch,
                onProgress: stopWhenCancelled
            )
        } catch {
            // stopped, or failed: what there is of it goes now
            await CacheCleaner().remove(tempDirs.all)
            throw error
        }
        let tempDir = archiveExtractionResult.tempDir
        let tempUrl = archiveExtractionResult.url
            
        tempDirectories.append(tempDir)
        if cancel?.isCancelled == true {
            await forget(tempDir)
            throw CancellationError()
        }
        if let password { passwords[tempUrl] = password }

        if let typeId = archiveType(tempUrl), let engine = effectiveEngineSelector.engine(for: typeId) {
            
            // set the services required for this nested archive
            if navigating { clearSearch() }
            item.set(
                url: tempUrl,
                typeId: typeId
            )

            // nested archive is extracted > time to parse its hierarchy
            do {
                try await unfold(item, using: engine, navigating: navigating, asking: asking, cancel: cancel)
            } catch let stopped as CancellationError {
                // cancelled while listed, or its row removed: its unpacked
                // copy goes now, not when the window closes
                await forget(tempDir)
                throw stopped
            }

            // set the nested archive as item
            if navigating {
                selectedItem = item
                loadChildren()
            }
        } else if navigating {
            // Could not detect any archive, just open the file in the system
            // editor — via the app-injected opener (no-op under tests).
            openFileExternally(tempUrl)
        } else {
            log.notice("Opened in place, but no archive", context: ["name": item.name])
        }
    }
    
    /// This func is called with an item that is an archive (typed as .file, but detected as supported
    /// archive) to be unfold in the sense that its hiearchy is loaded into the given hierarchy.
    /// - Parameters:
    ///   - archiveItem: item to load as archive
    ///   - engine: engine to use
    ///   - navigating: whether the window goes into it, taking its name as the
    ///     title, or keeps its place while the archive opens below its row
    ///   - asking: off for the open on hover, which asks for no password
    ///   - cancel: set while it is listed: it stays closed
    private func unfold(
        _ archiveItem: ArchiveItem,
        using engine: ArchiveEngine,
        navigating: Bool,
        asking: Bool,
        cancel: ExtractionCancelFlag?
    ) async throws {
        if let url = archiveItem.url {
            self.isBusy = true
            self.error = nil
            if navigating {
                self.name = url.lastPathComponent
                self.ext = url.pathExtension
            }
            
            do {
                let passwordResolver = makePasswordResolver(asking: asking)
                let archiveLoader = ArchiveLoader(
                    archiveTypeDetector: self.archiveTypeDetector,
                    archiveEngineSelector: self.effectiveEngineSelector,
                    passwordResolver: passwordResolver,
                    folderAccessResolver: makeFolderAccessResolver()
                )
                
                let stream = await archiveLoader.statusStream()
                let statusTask = receiveStatusUpdates(from: stream)
                defer { statusTask.cancel() }
                
                updateStatusText(String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main))
                let loaderResult = try await archiveLoader.loadEntries(url: url)
                // Stays with the engine that read it, like the archive around it.
                // One of that archive's format keeps its pin: the pin is per
                // format, and moving it would hand the outer archive's entries to
                // an engine that numbers them otherwise.
                if let used = loaderResult.engineType, pinnedEngines[loaderResult.type.id] == nil {
                    pinnedEngines[loaderResult.type.id] = used
                }
                // changed only by an engine that writes the format, as the
                // archive around it (see `canBeEdited`)
                if let used = loaderResult.engineType,
                   loaderResult.type.engines.contains(where: { $0.id == used.configId && $0.canEdit }) {
                    editableNested.insert(archiveItem.id)
                }
                
                if let tempDirectory = loaderResult.tempDirectory {
                    tempDirectories.append(tempDirectory)
                }
                
                if loaderResult.error != nil {
                    updateStatusText(String(localized: "errorOpenArchive", defaultValue: "Could not open archive", bundle: .main))
                    // no alert for the password a drag could not ask for: the row says it
                    if asking || !passwordWasWanted { self.error = loaderResult.error }
                }
                if navigating { self.selectedItem = archiveItem }
                
                updateStatusText(String(localized: "archiveStatusLoading", defaultValue: "Loading", bundle: .main))
                
                var loadedEntries = loaderResult.entries
                if loaderResult.hasTree {
                    // listed as a tree, like a disk image: its top level lies in this row
                    for id in loaderResult.root.children ?? [] {
                        loadedEntries[id]?.parent = archiveItem.id
                        archiveItem.addChild(id)
                    }
                } else {
                    let builderResult = await archiveLoader.buildTree(at: archiveItem)
                    // keep a load error — a clean tree build does not undo it
                    self.error = builderResult.error ?? self.error
                    loadedEntries = builderResult.entries
                }
                // Cancelled while it was listed, or its row removed meanwhile:
                // it stays closed, as it was, and what the listing found stays
                // out, the tar a tar.gz unpacked to too (#251 G6).
                if cancel?.isCancelled == true || entries[archiveItem.id] !== archiveItem {
                    archiveItem.close()
                    editableNested.remove(archiveItem.id)
                    if let tempDirectory = loaderResult.tempDirectory { await forget(tempDirectory) }
                    throw CancellationError()
                }
                // A tar.gz lists the tar it unpacks to, and its entries come out
                // of that tar, as for the archive the window opened
                if let listed = loaderResult.root.url {
                    archiveItem.set(url: listed, typeId: loaderResult.type.id)
                }
                self.entries.merge(loadedEntries) { (current, _) in current }
                
                loadChildren()
                
                updateStatusText(nil)
                
                self.isBusy = false
                self.isReloadNeeded = true
                if navigating { self.selectedItems = [] }
            } catch let stopped as CancellationError {
                self.isBusy = false
                throw stopped
            } catch ArchiveError.passwordCancelled {
                // The nested row stays closed and can be opened again. Cancel
                // already closed the prompt; it is not an archive error.
                self.isBusy = false
            } catch {
                if asking || !passwordWasWanted { self.error = error.localizedDescription }
                self.isBusy = false
            }
        }
    }
    
    //
    // MARK: Extraction
    //
    
    /// Extracts the given item (file) to a temporary location return the url
    /// - Parameter item: item to extract
    /// - Returns: url of the extracted item in the temp location
    public func extractToTemp(item: ArchiveItem) async throws -> URL {
        let result = try await extractCopy(of: item)
        tempDirectories.append(result.tempDir)
        return result.url
    }

    /// Extracts `item` into a temporary folder of its own, which the caller
    /// keeps track of.
    private func extractCopy(of item: ArchiveItem) async throws -> SingleExtractionResult {
        let batchResolver = ArchiveBatchResolver()
        let batches = try batchResolver.resolveBatches(for: [item], in: entries, using: effectiveEngineSelector)
        guard let batch = batches.first else {
            throw ArchiveError.extractionFailed("Could not resolve batch")
        }
        let extractor = ArchiveExtractor(
            archiveEngineSelector: effectiveEngineSelector,
            passwordResolver: makePasswordResolver()
        )
        return try await extractor.extract(batch: batch)
    }

    //
    // MARK: Edit in another app
    //

    /// A file handed to an editor, and where it goes back.
    struct EditedCopy {
        let url: URL
        /// The path of the folder the entry is in: the folder's item is
        /// another one after every reload.
        let folderPath: String
        /// The copy as handed out or last taken back.
        var stamp: FileStamp?
    }

    /// Whether `item` can be edited in another app and taken back: a file of
    /// this archive, which the format can write. Not yet one inside an archive
    /// opened within it.
    public func canEdit(_ item: ArchiveItem) -> Bool {
        // in the archive's file: an add not saved yet is still only on disk.
        // Not while busy: a copy still being extracted is not handed out yet,
        // and a second request for it would bring a second copy.
        guard item.type == .file, item.children == nil, item.index != nil, canBeEdited, canReadArchive, !isBusy,
              let folder = item.parent.flatMap({ entries[$0] }) else { return false }
        return !isWithinOpenedArchive(folder)
    }

    // ponytail: inner archives are editable since #251, Edit there is not built yet
    private func isWithinOpenedArchive(_ item: ArchiveItem) -> Bool {
        var current: ArchiveItem? = item
        while let node = current, node.type != .root {
            if node.archiveTypeId != nil { return true }
            current = node.parent.flatMap { entries[$0] }
        }
        return false
    }

    /// Extracts `item` and hands the copy to the editor (`openInEditor`). What
    /// is saved there comes back with `takeBackEdits`, as soon as it is saved.
    public func edit(item: ArchiveItem) {
        Task {
            do {
                try await editAsync(item: item)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    public func editAsync(item: ArchiveItem) async throws {
        guard canEdit(item), let folder = item.parent.flatMap({ entries[$0] }) else { return }
        let folderPath = folder.virtualPath ?? "/"
        // handed out before: its editor brings the file forward, no second copy
        if let copy = editedCopies.first(where: { $0.folderPath == folderPath && $0.url.lastPathComponent == item.name }),
           FileManager.default.fileExists(atPath: copy.url.path) {
            openInEditor(copy.url)
            return
        }
        // the window may have closed or show another archive once the copy is out
        let generation = contentGeneration
        isBusy = true
        updateStatusText(String(localized: "commonExtracting", defaultValue: "Extracting", bundle: .main))
        let result: SingleExtractionResult
        do {
            result = try await extractCopy(of: item)
        } catch {
            // for an archive no longer shown, there is nothing to report
            guard generation == contentGeneration else { return }
            isBusy = false
            updateStatusText(nil)
            throw error
        }
        // nothing to take it back into, and nothing else removes it
        guard generation == contentGeneration else {
            log.notice("Edit dropped — the window changed meanwhile")
            await CacheCleaner().remove([result.tempDir])
            return
        }
        isBusy = false
        updateStatusText(nil)
        editDirectories.append(result.tempDir)
        editedCopies.append(EditedCopy(url: result.url, folderPath: folderPath, stamp: FileStamp(result.url)))
        if let watcher = FolderWatcher(result.tempDir, changed: { [weak self] in _ = self?.takeBackEdits() }) {
            editWatchers.append(watcher)
        }
        log.notice("Handed a file to the editor", context: ["copies": "\(editedCopies.count)"])
        openInEditor(result.url)
    }

    /// An editor saved, or the window is in front again: each copy saved in
    /// its editor since replaces its entry, as a file of the same name dropped
    /// there would. A save then writes it into the archive.
    ///
    /// - Returns: the last copy's take-back, whether it was added; the adds
    ///   run in turn.
    @discardableResult
    public func takeBackEdits() -> Task<Bool, Never>? {
        guard canBeEdited, !isSaving, root != nil else { return nil }
        var last: Task<Bool, Never>?
        var taken = 0
        for index in editedCopies.indices {
            let copy = editedCopies[index]
            guard let stamp = FileStamp(copy.url), stamp != copy.stamp else { continue }
            // by path: the folder's item is a new one after each reload
            let folder = copy.folderPath == (root?.virtualPath ?? "/") ? root : entries.values.first {
                $0.virtualPath == copy.folderPath && $0.isFolder && !isWithinOpenedArchive($0)
            }
            guard let folder else {
                log.notice("Edited file not taken back — its folder is gone")
                continue
            }
            // Marked now, so coming back twice meanwhile takes it once. Unmarked
            // if the add fails: the next time in front tries again.
            editedCopies[index].stamp = stamp
            let add = add(urls: [copy.url], into: folder, cancel: ExtractionCancelFlag())
            taken += 1
            last = Task {
                guard await add.value else {
                    if let i = editedCopies.firstIndex(where: { $0.url == copy.url }), editedCopies[i].stamp == stamp {
                        editedCopies[i].stamp = copy.stamp
                    }
                    return false
                }
                return true
            }
        }
        if taken > 0 {
            log.notice("Taking back edited files", context: ["files": "\(taken)"])
        }
        return last
    }
    
    /// Builds the engine byte-progress callback for a job: throttled,
    /// timestamped-at-emission forwarding to the center, plus cooperative
    /// abort through the cancel flag (stops the C extraction mid-flight).
    private func makeEngineProgress(
        jobId: UUID,
        cancelFlag: ExtractionCancelFlag
    ) -> ArchiveExtractionProgress {
        let center = progressCenter
        let throttle = ProgressThrottle()
        return { completed, total in
            let now = Date()
            if throttle.shouldEmit(at: now) {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        center.reportEngineProgress(jobId, completed: completed, total: total, at: now)
                    }
                }
            }
            return !cancelFlag.isCancelled
        }
    }

    /// Sum of the known uncompressed sizes of the given file items.
    /// ponytail: folders are resolved during extraction, so folder-heavy
    /// selections under-count and fall back to an indeterminate bar (nil).
    private static func plannedBytes(of items: [ArchiveItem]) -> Int64? {
        let known = items
            .filter { $0.type == .file && $0.uncompressedSize > 0 }
            .map { Int64($0.uncompressedSize) }
        guard !known.isEmpty else { return nil }
        return known.reduce(0, +)
    }

    /// Fulfills a drag-out file promise: extracts the item and moves it to
    /// the location the drop target chose. Reported to the progress center
    /// like every other user-visible extraction, so dragging a large file
    /// out to Finder shows the extraction window too.
    /// - Parameters:
    ///   - item: item being dragged out
    ///   - url: full target url provided by the file promise
    public func fulfillDrag(item: ArchiveItem, to url: URL) async throws {
        let tempDirs = ExtractionTempDirectories()
        let jobId = progressCenter.begin(
            archiveName: name ?? self.url?.lastPathComponent ?? "Archive",
            destination: url.deletingLastPathComponent(),
            itemCount: 1,
            totalBytes: Self.plannedBytes(of: [item])
        )

        // own task so the window's cancel button can stop the extraction
        let cancelFlag = ExtractionCancelFlag()
        let work = Task {
            let batchResolver = ArchiveBatchResolver()
            guard let batch = try batchResolver.resolveBatches(for: [item], in: entries, using: effectiveEngineSelector).first else {
                throw ArchiveError.extractionFailed("Could not resolve batch")
            }
            let extractor = ArchiveExtractor(
                archiveEngineSelector: effectiveEngineSelector,
                passwordResolver: makePasswordResolver(),
                onTempDirectoryCreated: { tempUrl in
                    tempDirs.add(tempUrl)
                }
            )
            let result = try await extractor.extract(
                batch: batch,
                as: url,
                onProgress: makeEngineProgress(jobId: jobId, cancelFlag: cancelFlag)
            )
            tempDirectories.append(result.tempDir)
        }
        progressCenter.setOnCancel(jobId) {
            cancelFlag.cancel()
            work.cancel()
        }

        do {
            try await work.value
            progressCenter.finish(jobId, .done)
        } catch is CancellationError {
            // partial temp output of the aborted extraction must not
            // linger — register it for the regular cache cleanup
            tempDirectories.append(contentsOf: tempDirs.all)
            progressCenter.finish(jobId, .cancelled)
            throw CancellationError()
        } catch ArchiveError.passwordCancelled {
            tempDirectories.append(contentsOf: tempDirs.all)
            let outcome = passwordCancelledOutcome()
            if case .failed(let message) = outcome { self.error = message }
            progressCenter.finish(jobId, outcome)
            throw ArchiveError.passwordCancelled
        } catch {
            extractLog.error(error)
            tempDirectories.append(contentsOf: tempDirs.all)
            progressCenter.finish(jobId, .failed(error.localizedDescription))
            throw error
        }
    }

    /// True when `items` selects every top-level entry of the archive — the
    /// selection is the whole archive, so extraction behaves like
    /// "Extract archive" and the smart folder rule applies. Hidden files the
    /// list leaves out cannot be selected, so they are not asked for.
    private func coversWholeArchive(_ items: [ArchiveItem]) -> Bool {
        guard let root else { return false }
        let topLevel = entries.values.filter {
            ($0.parent == root.id || ($0.parent == nil && $0.type != .root))
                && (showsHiddenFiles || !$0.isHidden)
        }
        guard !topLevel.isEmpty else { return false }
        let selectedIDs = Set(items.map(\.id))
        return topLevel.allSatisfy { selectedIDs.contains($0.id) }
    }

    /// Extracts the given set of items to the given destination. This is usually triggered by the
    /// user from within the UI
    /// - Parameters:
    ///   - items: items to extract
    ///   - destination: destination folder
    ///   - smart: whether to decide for the user that the extraction needs a
    ///     container folder named after the archive. The caller owns that
    ///     decision: a menu entry that already names the folder it creates
    ///     passes `false`, everything else passes `Keys.smartExtractionEnabled()`.
    public func extract(
        items: [ArchiveItem],
        to destination: URL,
        smart: Bool
    ) {
        updateStatus(.processing)

        let tempDirs = ExtractionTempDirectories()
        let extractor = ArchiveExtractor(
            archiveEngineSelector: effectiveEngineSelector,
            passwordResolver: makePasswordResolver(),
            onTempDirectoryCreated: { url in
                tempDirs.add(url)
            }
        )
        let batchResolver = ArchiveBatchResolver()

        let jobId = progressCenter.begin(
            archiveName: name ?? url?.lastPathComponent ?? "Archive",
            destination: destination,
            itemCount: items.count,
            totalBytes: Self.plannedBytes(of: items)
        )

        let cancelFlag = ExtractionCancelFlag()
        runningExtractions += 1
        let task = Task {
            defer { runningExtractions -= 1 }
            do {
                let batches = try batchResolver.resolveBatches(for: items, in: entries, using: effectiveEngineSelector)
                // "Extract selected" with the whole archive selected behaves
                // like "Extract archive": the smart folder rule applies. A
                // partial selection is extracted as picked, into the destination
                // as-is — the user chose exactly those entries.
                // The smart folder is created below, before the extractor starts
                // access on it — so the user-picked destination has to be held
                // accessible from here on, or the directory creation fails for
                // sandboxed destinations. A folder granted on an earlier launch
                // is reached through its stored bookmark: on its own, the plain
                // url grants nothing.
                let scopedDestination = Sandbox.securityScopedURL(for: destination) ?? destination
                let didAccessDestination = scopedDestination.startAccessingSecurityScopedResource()
                defer { if didAccessDestination { scopedDestination.stopAccessingSecurityScopedResource() } }

                var target = destination
                if smart, coversWholeArchive(items), SmartExtraction.needsContainer(entries) {
                    let archiveName = url.map { archiveTypeDetector.getNameWithoutExtension(for: $0) } ?? "Archive"
                    target = destination.appending(
                        component: SmartExtraction.freeName(archiveName, in: destination, isDirectory: true))
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                }
                let result = try await extractor.extract(
                    batches: batches,
                    to: target,
                    onProgress: makeEngineProgress(jobId: jobId, cancelFlag: cancelFlag)
                )
                tempDirectories.append(contentsOf: result.tempDirs)
                progressCenter.finish(jobId, .done)
            } catch is CancellationError {
                // partial temp output of the aborted extraction must not
                // linger — register it for the regular cache cleanup
                tempDirectories.append(contentsOf: tempDirs.all)
                progressCenter.finish(jobId, .cancelled)
            } catch ArchiveError.passwordCancelled {
                tempDirectories.append(contentsOf: tempDirs.all)
                let outcome = passwordCancelledOutcome()
                if case .failed(let message) = outcome { self.error = message }
                progressCenter.finish(jobId, outcome)
            } catch {
                extractLog.error(error)
                self.error = error.localizedDescription
                self.isBusy = false
                tempDirectories.append(contentsOf: tempDirs.all)
                progressCenter.finish(jobId, .failed(error.localizedDescription))
            }
            
            updateStatus(.done)
        }
        progressCenter.setOnCancel(jobId) {
            cancelFlag.cancel()
            task.cancel()
        }
    }
    
    /// Extracts the whole archive to the given destination.
    /// - Parameters:
    ///   - destination: destination folder
    ///   - smart: see `extract(items:to:smart:)`
    public func extract(to destination: URL, smart: Bool) {
        isBusy = true
        updateStatus(.processing)

        let jobId = progressCenter.begin(
            archiveName: name ?? url?.lastPathComponent ?? "Archive",
            destination: destination,
            itemCount: entries.values.count(where: { $0.type == .file }),
            totalBytes: (uncompressedSize ?? 0) > 0 ? uncompressedSize : nil
        )

        let cancelFlag = ExtractionCancelFlag()
        let task = Task {
            do {
                guard let root else {
                    throw ArchiveError.extractionFailed("No root item set")
                }
                guard let (archiveTypeId, archiveUrl) = ArchiveSupportUtilities().findHandlerAndUrl(for: root, in: entries) else {
                    throw ArchiveError.extractionFailed("No archive handler found")
                }

                // The extractor creates its own folder in the destination before
                // it starts access on it — so the user-picked destination has to
                // be held accessible from here on, or that fails for sandboxed
                // destinations. A folder granted on an earlier launch is reached
                // through its stored bookmark: on its own, the plain url grants
                // nothing.
                let scopedDestination = Sandbox.securityScopedURL(for: destination) ?? destination
                let didAccessDestination = scopedDestination.startAccessingSecurityScopedResource()
                defer { if didAccessDestination { scopedDestination.stopAccessingSecurityScopedResource() } }

                // Folder name from the archive file, extension stripped —
                // compounds (tar.gz) and split parts included — so it matches
                // the "Extract to …" folder naming.
                let containerName = smart && SmartExtraction.needsContainer(entries)
                    ? archiveTypeDetector.getNameWithoutExtension(for: archiveUrl)
                    : nil

                let extractor = ArchiveExtractor(
                    archiveEngineSelector: effectiveEngineSelector,
                    passwordResolver: makePasswordResolver()
                )
                try await extractor.extractAll(
                    archiveUrl,
                    archiveTypeId: archiveTypeId,
                    to: destination,
                    containerName: containerName,
                    onProgress: makeEngineProgress(jobId: jobId, cancelFlag: cancelFlag)
                )
                progressCenter.finish(jobId, .done)
            } catch is CancellationError {
                progressCenter.finish(jobId, .cancelled)
            } catch ArchiveError.passwordCancelled {
                let outcome = passwordCancelledOutcome()
                if case .failed(let message) = outcome { self.error = message }
                progressCenter.finish(jobId, outcome)
            } catch {
                extractLog.error(error)
                self.error = error.localizedDescription
                progressCenter.finish(jobId, .failed(error.localizedDescription))
            }

            self.isBusy = false
            updateStatus(.done)
        }
        progressCenter.setOnCancel(jobId) {
            cancelFlag.cancel()
            task.cancel()
        }
    }
    
    //
    // MARK: Test
    //

    /// Tests the archive at `url`: every entry has to decompress and match its
    /// checksum, and nothing is written. The File menu tests the window's own
    /// archive, Finder's "Test Archive" a file no window has open — it is never
    /// listed, so a compound is not decompressed to disk first. The verdict goes
    /// to the progress center, and stays there until the window showing it is
    /// closed.
    @discardableResult
    public func test(_ url: URL) -> Task<Void, Never> {
        let jobId = progressCenter.begin(
            kind: .test,
            // not `name`: with a nested archive open, that is the nested one's
            archiveName: splitSetName(for: url),
            destination: nil,
            itemCount: 0,
            totalBytes: nil
        )
        let loader = ArchiveLoader(
            archiveTypeDetector: archiveTypeDetector,
            archiveEngineSelector: effectiveEngineSelector,
            passwordResolver: makePasswordResolver(),
            folderAccessResolver: makeFolderAccessResolver()
        )
        let cancelFlag = ExtractionCancelFlag()
        let progress = makeEngineProgress(jobId: jobId, cancelFlag: cancelFlag)
        let task = Task {
            do {
                let result = try await loader.test(url: url, onProgress: progress)
                // a notice, so that it is in the logs a user exports
                log.notice("Archive tested", context: [
                    "file": url.lastPathComponent,
                    "damagedEntries": "\(result.damagedEntries.count)",
                    "uncheckedEntries": "\(result.uncheckedEntries.count)",
                    "archiveDamage": result.archiveDamage?.rawValue ?? "none"
                ])
                progressCenter.finish(jobId, testedAs: result)
            } catch is CancellationError {
                progressCenter.finish(jobId, .cancelled)
            } catch ArchiveError.passwordCancelled {
                progressCenter.finish(jobId, passwordCancelledOutcome())
            } catch {
                log.error("Archive test failed", context: ["file": url.lastPathComponent, "error": error.localizedDescription])
                progressCenter.finish(jobId, .failed(error.localizedDescription))
            }
        }
        progressCenter.setOnCancel(jobId) {
            cancelFlag.cancel()
            task.cancel()
        }
        return task
    }

    /// Updates the quick look preview URL. The previewer we're using is the default systems
    /// preview that is called Quick Look and that can be reached via Space in Finder
    ///
    /// When Space is pressed by the user while any item is selected, we're opening this default
    /// preview to support any file type that is supported by the system anyways. This might
    /// also override any previously selected item in which case quick look will just adopt.
    ///
    /// In case no item is selected then set the preview url to nil to make sure Quick Look is closing.
    public func updateSelectedItemForQuickLook() {
        updateStatus(.processing)
        
        let extractor = ArchiveExtractor(
            archiveEngineSelector: effectiveEngineSelector,
            passwordResolver: makePasswordResolver()
        )
        let batchResolver = ArchiveBatchResolver()
        Task {
            do {
                // added but not saved yet, it is shown from where it is on disk
                if let disk = self.selectedItems.first?.diskURL {
                    try await extractor.requireOnDisk(disk)
                    self.previewItemUrl = disk
                } else if
                    let selectedItem = self.selectedItems.first,
                    let batch = try batchResolver.resolveBatches(
                        for: [selectedItem],
                        in: entries,
                        using: effectiveEngineSelector
                    ).first
                {
                    
                    let result = try await extractor.extract(
                        batch: batch
                    )
                    
                    tempDirectories.append(result.tempDir)
                    
                    self.previewItemUrl = result.url
                    
                } else if self.selectedItems.isEmpty {
                    self.previewItemUrl = nil
                }
            } catch {
                extractLog.error(error)
                self.error = error.localizedDescription
                self.isBusy = false
            }
            
            updateStatus(.done)
        }
    }
    
    /// Writes the changes of each archive opened within this one into a copy of
    /// it, the deepest first; each such copy then takes the place of its entry
    /// in the archive around it (#251 G5), or of the file added, which stays as
    /// it is, when it isn't saved yet (#450). Returns this archive's changes
    /// with those replacements. What is pending stays as it is until the whole
    /// save has gone through: a failure anywhere leaves it to be saved again.
    private func writeBackNestedArchives(into scratch: URL, cancel: ExtractionCancelFlag?) async throws -> [ArchiveUpdateItem] {
        var nested = nestedDiffs.filter { !$0.value.isEmpty }
        var own = diff
        let depth = { [self] (id: UUID) in entries[id].map { pathUp(from: $0).count } ?? 0 }
        while let id = nested.keys.max(by: { depth($0) < depth($1) }), let changes = nested.removeValue(forKey: id) {
            guard let inner = entries[id], let source = inner.url, let path = inner.virtualPath else {
                throw ArchiveError.saveRefused("An archive inside this one could not be written back.")
            }
            // a folder each: two archives inside can share a name
            let folder = scratch.appendingPathComponent(UUID().uuidString)
            let written = folder.appendingPathComponent(source.lastPathComponent)
            let saver = ArchiveSaver(
                source: source,
                splitArchiveName: nil,
                sourceAsOpened: nil,
                target: written,
                items: changes,
                options: CompressionOptions(
                    format: catalog.writtenFormat(forExtension: source.pathExtension) ?? .newArchive,
                    excludeMacData: defaults.bool(forKey: Keys.excludeMacData)),
                isSaveAs: false,
                sourcePassword: passwords[source],
                passwordResolver: makePasswordResolver(),
                folderAccessProvider: nil,
                onProgress: { _, _, _ in },
                cancel: cancel)
            _ = try await saver.save()
            log.notice("Archive inside written back", context: ["name": inner.name, "changes": "\(changes.count)"])

            // in the archive around it, the written file in place of its entry,
            // or of the file added
            let around = inner.parent.flatMap { entries[$0] }.flatMap(archive(holding:))
            var changesAround = around.map { nested[$0.id] ?? [] } ?? own
            if let index = inner.index {
                changesAround.append(.remove(sourceIndex: index))
            } else {
                changesAround.removeAll { $0.addedPath == path }
            }
            changesAround.append(.addFile(archivePath: path, diskPath: written))
            if let around { nested[around.id] = changesAround } else { own = changesAround }
        }
        return own
    }

    /// The names from the top level down to `item`, `["docs", "sub"]`; empty
    /// for the top itself. Nil for an entry no longer in the archive.
    public func namesFromTop(of item: ArchiveItem) -> [String]? {
        let path = pathUp(from: item)
        guard let outermost = path.last else { return [] }
        // the way up reaches the top, unless an entry on it is gone
        guard outermost.parent.flatMap({ entries[$0] })?.type == .root else { return nil }
        return path.reversed().map(\.name)
    }

    /// `item` and each folder and archive inside above it, nearest first, the
    /// top level left out: the way up the tree. It stops at an entry no longer
    /// in the archive.
    public func pathUp(from item: ArchiveItem) -> [ArchiveItem] {
        sequence(first: item) { [entries] in $0.parent.flatMap { entries[$0] } }
            .prefix { $0.type != .root }
    }

    /// The entry those names lead to from the top level, if it is there.
    public func entry(atNamesFromTop names: [String]) -> ArchiveItem? {
        var node = root
        for name in names {
            node = (node?.children ?? []).lazy.compactMap { self.entries[$0] }.first { $0.name == name }
        }
        return node
    }

    /// `items` without those inside a folder or an archive also among them. A
    /// tree lets a folder be selected together with rows below it, and what
    /// the folder brings must not come a second time on its own (#251 C4):
    /// dragged out, each row is extracted on its own. Extracting a selection
    /// needs none of this, its batches take each entry once already.
    public func withoutNested(_ items: [ArchiveItem]) -> [ArchiveItem] {
        let ids = Set(items.map(\.id))
        return items.filter { item in !pathUp(from: item).dropFirst().contains { ids.contains($0.id) } }
    }

    /// What the list has selected, by entry rather than by row: the toolbar,
    /// the status bar and the Quick Look panel act on it, and it stays with its
    /// entries when the rows around them change (#251 C1, C2). With the Quick
    /// Look panel open, the panel follows.
    public func select(_ items: [ArchiveItem]) {
        guard items.map(\.id) != selectedItems.map(\.id) else { return }
        selectedItems = items
        if previewItemUrl != nil {
            updateSelectedItemForQuickLook()
        }
    }
}

