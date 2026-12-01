//
//  ArchiveExtractor.swift
//  Modules
//
//  Created by Stephan Arenswald on 24.12.25.
//

import Foundation

struct SingleExtractionResult {
    let url: URL
    let tempDir: URL
}

struct MultiExtractionResult {
    let urls: [UUID: URL]
    let tempDirs: [URL]
}

/// What `copyfile` asks while it copies: whether to go on.
private final class CopyWatch {
    let goesOn: (Int64) -> Bool
    init(goesOn: @escaping (Int64) -> Bool) { self.goesOn = goesOn }
}

final actor ArchiveExtractor {
    private let archiveEngineSelector: ArchiveEngineSelectorProtocol
    private let passwordResolver: ArchivePasswordResolver
    /// Fired for every temp directory an extraction writes into, so callers
    /// can register it for cleanup if the run is cancelled or fails.
    private let onTempDirectoryCreated: (@Sendable (URL) -> Void)?
    /// Moves an extracted item into place: `FileManager.moveItem`, unless a
    /// test watches where the moves run.
    private let moveItem: @Sendable (_ from: URL, _ to: URL) throws -> Void

    init(
        archiveEngineSelector: ArchiveEngineSelectorProtocol,
        passwordResolver: @escaping ArchivePasswordResolver,
        onTempDirectoryCreated: (@Sendable (URL) -> Void)? = nil,
        moveItem: @escaping @Sendable (_ from: URL, _ to: URL) throws -> Void = {
            try FileManager.default.moveItem(at: $0, to: $1)
        }
    ) {
        self.archiveEngineSelector = archiveEngineSelector
        self.passwordResolver = passwordResolver
        self.onTempDirectoryCreated = onTempDirectoryCreated
        self.moveItem = moveItem
    }

    /// Moves the given set of extracted temporary files to another destination.
    ///
    /// This is usually used to move extracted file(s) from their temporary location
    /// to the final target directory. Into another volume each move is a copy
    /// that takes as long as the item is big, so it runs off the cooperative
    /// pool, like the engines' own calls (#300).
    ///
    /// - Parameters:
    ///   - extractedURLs: The extracted item urls keyed by item id.
    ///   - destination: The target directory.
    ///   - items: List of items relevant for being moved.
    private func moveExtractedItems(
        _ extractedURLs: [UUID: URL],
        to destination: URL,
        items: [ArchiveItem]
    ) async throws {
        _ = destination.startAccessingSecurityScopedResource()
        defer { destination.stopAccessingSecurityScopedResource() }
        
        let itemsById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })

        // Finally, move the file from the temp location to the actual destination.
        for (id, sourceURL) in extractedURLs {
            guard let item = itemsById[id] else { continue }

            // `ArchiveBatchResolver` expanded every selected folder into its
            // descendants so the engine could extract them by index — but only
            // what the user actually selected belongs in the destination. Moving
            // a directory takes its whole subtree along, so the descendants ride
            // with it; moving them separately would flatten the tree into the
            // destination and collide on any repeated leaf name (#175).
            if let parentID = item.parent, itemsById[parentID] != nil { continue }

            let isDirectory = item.type == .directory || item.type == .virtual
            let targetURL = destination.appending(
                component: SmartExtraction.freeName(item.name, in: destination, isDirectory: isDirectory))
            try await runBlocking { [moveItem] in try moveItem(sourceURL, targetURL) }
        }
    }

    /// Extracts a single batch into a newly created temp directory.
    ///
    /// - Parameters:
    ///   - batch: The batch to extract.
    ///   - onProgress: Engine byte progress, forwarded when the engine supports it.
    /// - Returns: The extracted urls keyed by item id and the temp directory used for extraction.
    private func extract(
        batch: ResolvedBatch,
        onProgress: ArchiveExtractionProgress? = nil
    ) async throws -> ([UUID: URL], URL) {
        let utilities = ArchiveSupportUtilities()

        guard let temp = utilities.createTempDirectory() else {
            throw ArchiveError.extractionFailed("Could not create temp directory")
        }
        onTempDirectoryCreated?(temp.url)

        // A folder `ArchiveLoader.buildTree` made up, because the archive lists
        // `folder/file` and nothing for `folder/`, is not an entry an engine can
        // be asked for. Nor is what was added but not saved yet.
        let entries = batch.items.filter { $0.type != .virtual && $0.diskURL == nil }
        let hasUnsaved = batch.items.contains { $0.diskURL != nil }

        var extractedURLs: [UUID: URL] = [:]
        if let archiveURL = batch.archiveURL, let engineType = batch.engineType, !entries.isEmpty || !hasUnsaved {
            let engine = archiveEngineSelector.engine(for: engineType)
            extractedURLs = try await Sandbox.access(url: archiveURL) {
                try await engine.extract(
                    items: entries,
                    from: archiveURL,
                    to: temp.url,
                    passwordResolver: passwordResolver,
                    onProgress: onProgress
                )
            }.urlsByItemID
        }

        // It is on disk all the same, as the directory holding what was extracted
        // below it: one level up from each entry, and on up for as long as the
        // level above is made up too. Without a url of its own a dragged folder
        // came out as one of its files, and a selected one was not moved at all
        // (#306).
        let itemsById = Dictionary(batch.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var urls = extractedURLs
        for (id, url) in extractedURLs {
            var place = url
            var parent = itemsById[id]?.parent.flatMap { itemsById[$0] }
            while let folder = parent, folder.type == .virtual, urls[folder.id] == nil {
                place = place.deletingLastPathComponent()
                urls[folder.id] = place
                parent = folder.parent.flatMap { itemsById[$0] }
            }
        }

        if hasUnsaved {
            urls = try await copyUnsaved(in: batch.items, to: temp.url, beside: urls, onProgress: onProgress)
        }
        return (urls, temp.url)
    }

    /// Throws when what was added from `url` and isn't saved yet is no longer
    /// there, for Quick Look or the app a file opens in to read (#450).
    func requireOnDisk(_ url: URL) async throws {
        guard try await runBlocking({ FileManager.default.fileExists(atPath: url.path) }) else {
            throw ArchiveError.loadFailed("\(url.lastPathComponent) no longer exists.")
        }
    }

    /// Copies what was added but not saved yet from where it is on disk: into
    /// its folder, when that is in the batch too, else into `directory`, under a
    /// name still free there (#450).
    ///
    /// - Parameter extracted: where the batch's entries of the archive are now
    /// - Returns: where all of the batch is now
    private func copyUnsaved(
        in items: [ArchiveItem],
        to directory: URL,
        beside extracted: [UUID: URL],
        onProgress: ArchiveExtractionProgress?
    ) async throws -> [UUID: URL] {
        try await runBlocking {
            let itemsById = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let size = { (item: ArchiveItem) in item.diskURL == nil ? 0 : Int64(max(0, item.uncompressedSize)) }
            let total = items.reduce(0) { $0 + size($1) }
            var copied: Int64 = 0
            var urls = extracted
            var folders: [(source: URL, url: URL)] = []

            // Its folder first, whichever of the two comes first. One the archive
            // has no entry for is made too, when nothing of it came out of there.
            func place(_ item: ArchiveItem) throws -> URL {
                if let url = urls[item.id] { return url }
                let folder = try item.parent.flatMap { itemsById[$0] }.map(place) ?? directory
                let url = folder.appending(
                    component: SmartExtraction.freeName(item.name, in: folder, isDirectory: item.isFolder))
                if item.isFolder {
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                    if let source = item.diskURL { folders.append((source, url)) }
                } else if let source = item.diskURL {
                    try Self.copy(source, to: url) { [copied] in onProgress?(copied + $0, total) ?? true }
                }
                copied += size(item)
                urls[item.id] = url
                return url
            }

            for item in items where item.diskURL != nil {
                _ = try place(item)
            }
            // Once they hold what they do, which changes a folder's date: that,
            // permissions, tags, and the flag that gives one an icon of its own.
            for folder in folders {
                try Self.copy(folder.source, to: folder.url, flags: COPYFILE_STAT | COPYFILE_XATTR) { _ in true }
            }
            return urls
        }
    }

    /// Copies a file, as a clone where the volume makes one, and a link as the
    /// link it is.
    ///
    /// - Parameters:
    ///   - flags: what `copyfile` copies: of a folder, all but what it holds. A
    ///     test has it copy byte by byte, as from another volume.
    ///   - goesOn: asked before and during the copy, with the bytes copied so
    ///     far. Once it says no, the copy stops and nothing is left of it.
    static func copy(
        _ source: URL, to target: URL, flags: Int32 = COPYFILE_CLONE, goesOn: @escaping (Int64) -> Bool
    ) throws {
        guard goesOn(0) else { throw CancellationError() }
        let watch = CopyWatch(goesOn: goesOn)
        let report: copyfile_callback_t = { what, stage, state, _, _, context in
            guard what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS, let context else { return COPYFILE_CONTINUE }
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            let watch = Unmanaged<CopyWatch>.fromOpaque(context).takeUnretainedValue()
            return watch.goesOn(copied) ? COPYFILE_CONTINUE : COPYFILE_QUIT
        }
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(report, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), Unmanaged.passUnretained(watch).toOpaque())
        let failure = withExtendedLifetime(watch) {
            copyfile(source.path, target.path, state, copyfile_flags_t(flags)) == 0 ? 0 : errno
        }
        guard failure != ECANCELED else { throw CancellationError() }
        guard failure == 0 else {
            throw ArchiveError.extractionFailed(
                "\(source.lastPathComponent) could not be copied: \(String(cString: strerror(failure)))")
        }

        // Locked in Finder, or a folder nothing can be put into: as it is, the
        // copy could be neither moved into place nor deleted.
        var status = stat()
        guard lstat(target.path, &status) == 0 else { return }
        let locks = UInt32(UF_IMMUTABLE | UF_APPEND)
        if status.st_flags & locks != 0 { lchflags(target.path, status.st_flags & ~locks) }
        if status.st_mode & S_IFMT == S_IFDIR { chmod(target.path, status.st_mode | S_IRWXU) }
    }

    /// Extracts a single item from a resolved batch through a temp directory,
    /// and moves it to `target` when one is given.
    ///
    /// `target` is the item's new url, its name included: the place a file
    /// promise names. The app the item was dropped on chose it and expects the
    /// item there, so it is used as it is; extracting into a folder picks a free
    /// name instead. Into another volume the move is a copy that takes as long
    /// as the item is big, so it runs off the cooperative pool, like the
    /// engines' own calls, and off the main thread (#300).
    ///
    /// - Parameters:
    ///   - batch: A resolved batch containing the item, its archive URL, and engine type.
    ///   - target: Where the item goes, name included. If `nil`, it stays in temp.
    /// - Returns: Where the item is now, and the temp directory used.
    public func extract(
        batch: ResolvedBatch,
        as target: URL? = nil,
        onProgress: ArchiveExtractionProgress? = nil
    ) async throws -> SingleExtractionResult {
        guard let item = batch.items.first else {
            throw ArchiveError.extractionFailed("Cannot extract: no items provided")
        }
        let (extractedURLs, tempDirectory) = try await extract(batch: batch, onProgress: onProgress)

        // For single-item extraction, we expect exactly one extracted result.
        guard let extractedURL = extractedURLs[item.id] ?? extractedURLs.values.first else {
            throw ArchiveError.extractionFailed("Extraction of item failed, but no url was returned")
        }

        guard let target else {
            return SingleExtractionResult(url: extractedURL, tempDir: tempDirectory)
        }
        try Task.checkCancellation()
        try await runBlocking { [moveItem] in try moveItem(extractedURL, target) }
        return SingleExtractionResult(url: target, tempDir: tempDirectory)
    }

    /// Extracts items from multiple resolved batches to the target directory through temp directories.
    ///
    /// Each batch is extracted to its own temp directory, then moved to the target.
    /// This avoids sandboxing issues when extracting directly to a user-chosen destination.
    ///
    /// - Parameters:
    ///   - batches: Resolved batches, each containing items grouped by archive URL and engine type.
    ///   - destination: Destination folder. If `nil`, extracted files stay in temp.
    /// - Returns: All extracted file URLs keyed by item ID, and the temp directories used.
    public func extract(
        batches: [ResolvedBatch],
        to destination: URL? = nil,
        onProgress: ArchiveExtractionProgress? = nil
    ) async throws -> MultiExtractionResult {
        var allExtractedURLs: [UUID: URL] = [:]
        var tempDirectories: [URL] = []

        // Engine progress counters restart per batch, so a global byte
        // callback is only meaningful for a single batch — the usual case.
        // Multi-batch selections fall back to directory sampling.
        let batchProgress = batches.count == 1 ? onProgress : nil

        for batch in batches {
            try Task.checkCancellation()
            let (extractedURLs, tempDirectory) = try await extract(batch: batch, onProgress: batchProgress)

            tempDirectories.append(tempDirectory)
            allExtractedURLs.merge(extractedURLs) { current, _ in current }

            // Only if there is a target directory then we move the files there,
            // otherwise we keep them in the temp spot.
            if let destination {
                try await moveExtractedItems(extractedURLs, to: destination, items: batch.items)
            }
        }

        return MultiExtractionResult(
            urls: allExtractedURLs,
            tempDirs: tempDirectories
        )
    }
    
    /// Extracts the given archive fully, leaving alone what `destination`
    /// already holds. The engine writes into a hidden folder of its own inside
    /// `destination`, and what it extracted moves out from there under names
    /// still free: the same volume, so moving is a rename, and a failed or
    /// cancelled extraction, a wrong password included, only ever loses that
    /// folder. The engine itself deletes an entry that did not decode, which in
    /// `destination` would be a file of the same name that was there before.
    /// - Parameters:
    ///   - url: archive to extract
    ///   - archiveEngineType: type of engine
    ///   - destination: destination directory
    ///   - containerName: when given, all of it goes into one folder of that
    ///     name: the container of smart extraction.
    public func extractAll(
        _ url: URL,
        archiveTypeId: String,
        to destination: URL,
        containerName: String? = nil,
        onProgress: ArchiveExtractionProgress? = nil
    ) async throws {
        _ = destination.startAccessingSecurityScopedResource()
        defer { destination.stopAccessingSecurityScopedResource() }

        guard let engine = archiveEngineSelector.engine(for: archiveTypeId) else {
            throw ArchiveError.extractionFailed("Could not determine archive engine for \(archiveTypeId).")
        }

        let staging = destination.appending(component: ".MacPacker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: staging) }

        try await Sandbox.access(url: url) {
            try await engine.extract(url, to: staging, passwordResolver: passwordResolver, onProgress: onProgress)
        }

        if let containerName {
            let name = SmartExtraction.freeName(containerName, in: destination, isDirectory: true)
            try FileManager.default.moveItem(at: staging, to: destination.appending(component: name))
            return
        }
        for item in try allItems(in: staging) {
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let name = SmartExtraction.freeName(item.lastPathComponent, in: destination, isDirectory: isDirectory)
            try FileManager.default.moveItem(at: item, to: destination.appending(component: name))
        }
    }

    /// Everything in `directory`. Foundation's listings leave out every name
    /// that starts with "._", and an archive can hold files named like that:
    /// one that is no AppleDouble, or the sidecar of a file it does not hold.
    private func allItems(in directory: URL) throws -> [URL] {
        guard let stream = opendir(directory.path) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { closedir(stream) }
        var items: [URL] = []
        while true {
            // nil is the end and an error alike: only errno tells them apart
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return items
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." {
                items.append(directory.appending(component: name))
            }
        }
    }
}
