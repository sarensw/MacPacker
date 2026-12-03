//
//  UnsavedFilesTests.swift
//  Modules
//
//  Files added to an archive and not saved yet: they show in the list at once
//  and behave like those already in it (#450). Until it is saved they are not
//  in the archive, and every read looked them up there.
//

import Foundation
import Swift7zip
import Testing
@testable import Core

extension AllCoreTests {

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct UnsavedFilesTests {

        // MARK: Fixtures

        private func makeState() -> ArchiveState {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.progressCenter = ExtractionProgressCenter()
            state.defaults = isolatedDefaults("UnsavedFilesTests")
            state.listDefaults = state.defaults
            return state
        }

        /// Writes `text` to the file `path` in `dir`, with the folders on the way.
        @discardableResult
        private func write(_ text: String, to path: String, in dir: URL) throws -> URL {
            let url = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            return url
        }

        /// An archive of files that each hold their own path, written by 7-Zip.
        private func archive(_ name: String, of paths: [String], in dir: URL) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SevenZipArchive.writeArchive(
                destination: url,
                items: paths.map { .addData(archivePath: $0, data: Data($0.utf8)) },
                options: .init(format: url.pathExtension == "7z" ? .sevenZ : .zip))
            return url
        }

        /// The window an add goes into: an archive of `docs/a.txt` and `top.txt`
        /// opened from disk, or a new one, which no file stands behind yet.
        enum Window: String, CaseIterable, Sendable {
            case opened, new
        }

        private func open(_ window: Window, in dir: URL) async throws -> ArchiveState {
            let state = makeState()
            switch window {
            case .opened:
                state.open(url: try archive("outer.zip", of: ["docs/a.txt", "top.txt"], in: dir))
                try await state.openTask?.value
            case .new:
                state.create()
            }
            return state
        }

        /// Saves in place, or a new archive as `outer.zip`.
        private func save(_ state: ArchiveState, in dir: URL) async throws -> URL {
            let outer = dir.appendingPathComponent("outer.zip")
            let saving = try #require(state.save(to: state.url == nil ? outer : nil))
            await saving.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            return outer
        }

        private func row(_ name: String, in state: ArchiveState) throws -> ArchiveItem {
            try #require(state.entries.values.first { $0.name == name && $0.type != .root }, "no row \(name)")
        }

        private func eventually(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<500 {
                if condition() { return true }
                try await Task.sleep(for: .milliseconds(10))
            }
            return condition()
        }

        /// What Space shows of `item`.
        private func quickLook(_ item: ArchiveItem, in state: ArchiveState) async throws -> URL {
            state.previewItemUrl = nil
            state.select([item])
            state.updateSelectedItemForQuickLook()
            #expect(try await eventually { state.previewItemUrl != nil || state.error != nil })
            return try #require(state.previewItemUrl, "nothing to show: \(state.error ?? "")")
        }

        private func text(_ url: URL) throws -> String {
            try String(contentsOf: url, encoding: .utf8)
        }

        /// The files and folders in `folder`, at every depth, by path.
        private func tree(_ folder: URL) throws -> [String] {
            try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()
        }

        private func samePlace(_ one: URL?, _ other: URL) -> Bool {
            one?.resolvingSymlinksInPath().path == other.resolvingSymlinksInPath().path
        }

        /// The archive `name` of `outer`, unpacked by the system's own tool.
        private func unpacked(_ name: String, from outer: URL, in dir: URL) throws -> URL {
            let out = dir.appendingPathComponent("out-\(UUID().uuidString)")
            try systemExtract(outer, to: out)
            return out.appendingPathComponent(name)
        }

        // MARK: Space and double click

        /// #450. Space on a file added but not saved shows it, from where it is
        /// on disk. It was looked up in the archive, where it isn't yet:
        /// "Extraction of item failed, but no url was returned". In a new
        /// archive, with no file behind it, there was nowhere to look at all.
        @Test(arguments: Window.allCases)
        func spaceShowsAnUnsavedFile(in window: Window) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(window, in: dir)
            let notes = try write("notes", to: "notes.txt", in: dir)
            #expect(await state.add(url: notes).value)

            let shown = try await quickLook(try row("notes.txt", in: state), in: state)

            #expect(samePlace(shown, notes), "not read from where it is on disk: \(shown.path)")
            #expect(state.error == nil)
        }

        /// #450. So does one in a folder added with it, and one added into a
        /// folder the archive has.
        @Test func spaceShowsAnUnsavedFileInAFolder() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let inside = try write("inside", to: "project/src/inside.txt", in: dir)
            let notes = try write("notes", to: "notes.txt", in: dir)
            #expect(await state.add(url: dir.appendingPathComponent("project")).value)
            #expect(await state.add(urls: [notes], into: try row("docs", in: state)).value)

            let shownInside = try await quickLook(try row("inside.txt", in: state), in: state)
            let shownNotes = try await quickLook(try row("notes.txt", in: state), in: state)

            #expect(samePlace(shownInside, inside), "\(shownInside.path)")
            #expect(samePlace(shownNotes, notes), "\(shownNotes.path)")
        }

        /// #450. A double click on a file added but not saved opens that file in
        /// its app, also when its name doesn't say what it is.
        @Test(arguments: Window.allCases, ["notes.txt", "notes"])
        func aDoubleClickOpensAnUnsavedFile(in window: Window, _ name: String) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(window, in: dir)
            var opened: [URL] = []
            state.openFileExternally = { opened.append($0) }
            let notes = try write("notes", to: name, in: dir)
            #expect(await state.add(url: notes).value)

            try await state.openAsync(item: try row(name, in: state))

            #expect(opened.count == 1 && samePlace(opened.first, notes), "opened \(opened.map(\.path))")
            #expect(state.selectedItem === state.root, "the window left its folder")
            #expect(!state.isBusy)
        }

        /// #450. Opened in place, on a triangle, an unsaved file that is no
        /// archive is left alone: nothing opens in another app.
        @Test func anUnsavedFileOpenedInPlaceIsLeftAlone() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            var opened: [URL] = []
            state.openFileExternally = { opened.append($0) }
            #expect(await state.add(url: try write("notes", to: "notes.txt", in: dir)).value)
            let item = try row("notes.txt", in: state)

            try await state.openInPlace(item: item)

            #expect(opened.isEmpty, "opened \(opened.map(\.path))")
            #expect(item.children == nil && state.error == nil)
        }

        /// #450. A link added is an entry of its own, whatever it points at:
        /// opened, it is the file it points at that opens, also when that is an
        /// archive, which a change in here must not reach.
        @Test func aLinkToAnArchiveIsALink() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            var opened: [URL] = []
            state.openFileExternally = { opened.append($0) }
            let photos = try archive("photos.zip", of: ["p1.txt"], in: dir)
            let link = dir.appendingPathComponent("link.zip")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: photos)
            #expect(await state.add(url: link).value)
            let item = try row("link.zip", in: state)

            try await state.openInPlace(item: item)
            #expect(item.children == nil && opened.isEmpty, "opened below its row")
            try await state.openAsync(item: item)

            #expect(opened.map(\.lastPathComponent) == ["link.zip"])
            #expect(state.selectedItem === state.root)
        }

        /// #450. An unsaved file no longer on disk is neither shown nor opened,
        /// and the error says which one it is.
        @Test func anUnsavedFileGoneFromDiskSaysSo() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            var opened: [URL] = []
            state.openFileExternally = { opened.append($0) }
            let notes = try write("notes", to: "notes.txt", in: dir)
            #expect(await state.add(url: notes).value)
            let item = try row("notes.txt", in: state)
            try FileManager.default.removeItem(at: notes)

            state.select([item])
            state.updateSelectedItemForQuickLook()
            #expect(try await eventually { state.error != nil })
            #expect(state.error?.contains("notes.txt") == true, "\(state.error ?? "")")
            #expect(state.previewItemUrl == nil, "shows a file that is gone")

            await #expect(throws: (any Error).self) { try await state.openAsync(item: item) }
            #expect(opened.isEmpty, "opened a file that is gone")
        }

        /// #450. A file in the archive is read out of it as before: what is on
        /// disk under its name is another file.
        @Test func aSavedFileStillComesOutOfTheArchive() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            try write("another", to: "top.txt", in: dir)

            let shown = try await quickLook(try row("top.txt", in: state), in: state)

            #expect(try text(shown) == "top.txt")
        }

        // MARK: Archives

        /// #450. An archive added but not saved opens below its row, the window
        /// staying where it is. It is read from a copy, as an archive inside is
        /// from what it was unpacked to; what it holds comes out of that.
        @Test(arguments: Window.allCases, ["photos.zip", "photos.7z"])
        func anUnsavedArchiveOpensBelowItsRow(in window: Window, _ name: String) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(window, in: dir)
            let title = state.name
            let photos = try archive(name, of: ["summer/p1.txt", "p2.txt"], in: dir)
            #expect(await state.add(url: photos).value)
            let item = try row(name, in: state)

            try await state.openInPlace(item: item)

            #expect(state.displayedChildren(of: item).map(\.name) == ["summer", "p2.txt"], "\(state.error ?? "")")
            #expect(state.selectedItem === state.root && state.name == title, "the window went into it")
            let copy = try #require(item.url)
            #expect(!samePlace(copy, photos), "read from the file that was added, not from a copy")
            #expect(try text(try await quickLook(try row("p1.txt", in: state), in: state)) == "summer/p1.txt")
            #expect(!state.isBusy)
        }

        /// #450. So does a disk image, which lists a folder tree of its own.
        @Test func anUnsavedDiskImageOpensBelowItsRow() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let image = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
                .appendingPathComponent("defaultArchive.dmg")
            #expect(await state.add(url: image).value)
            let item = try row("defaultArchive.dmg", in: state)

            try await state.openInPlace(item: item)

            #expect(state.displayedChildren(of: item).map(\.name) == ["folder", "hello world.txt"], "\(state.error ?? "")")
            let content = Bundle.module.url(forResource: "defaultArchiveContent", withExtension: nil, subdirectory: "TestArchives")!
            #expect(try text(try await quickLook(try row("hello world.txt", in: state), in: state))
                == text(content.appendingPathComponent("hello world.txt")))
            #expect(!state.canChange(item))
        }

        /// #450. A double click on it goes into it, as into an archive inside,
        /// whether its name says that it is one or its bytes do.
        @Test(arguments: ["photos.zip", "photos"])
        func aDoubleClickGoesIntoAnUnsavedArchive(_ name: String) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            var opened: [URL] = []
            state.openFileExternally = { opened.append($0) }
            #expect(await state.add(url: try archive(name, of: ["p1.txt"], in: dir)).value)
            let item = try row(name, in: state)

            try await state.openAsync(item: item)

            #expect(state.selectedItem === item)
            #expect(state.childItems?.map(\.name) == ["p1.txt"])
            #expect(opened.isEmpty, "handed to another app")
        }

        /// #450. Files added to an unsaved archive and deleted from it are
        /// written into its copy, which the save adds in place of the file
        /// itself: that one stays as it was. Whichever of the two is a zip and
        /// whichever a 7z.
        @Test(arguments: CompressionOptions.Format.allCases, CompressionOptions.Format.allCases)
        func anUnsavedArchiveIsChangedInACopy(
            outer outerFormat: CompressionOptions.Format, inner innerFormat: CompressionOptions.Format
        ) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let outer = try archive("outer.\(outerFormat.rawValue)", of: ["a.txt"], in: dir)
            let photos = try archive("photos.\(innerFormat.rawValue)", of: ["p1.txt", "p2.txt"], in: dir)
            let before = try Data(contentsOf: photos)
            let dropped = try write("dropped", to: "dropped.txt", in: dir)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            #expect(await state.add(url: photos).value)
            let item = try row(photos.lastPathComponent, in: state)
            try await state.openInPlace(item: item)

            #expect(state.canChange(item))
            #expect(await state.add(urls: [dropped], into: item).value)
            state.remove(items: [try row("p1.txt", in: state)])
            #expect(state.displayedChildren(of: item).map(\.name) == ["dropped.txt", "p2.txt"])
            #expect(try Data(contentsOf: photos) == before, "the file added changed before any save")
            await state.save()?.value

            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(try systemEntries(outer).sorted() == ["a.txt", photos.lastPathComponent])
            let saved = try unpacked(photos.lastPathComponent, from: outer, in: dir)
            #expect(try systemEntries(saved).sorted() == ["dropped.txt", "p2.txt"])
            #expect(try text(try unpacked("dropped.txt", from: saved, in: dir)) == "dropped")
            #expect(try Data(contentsOf: photos) == before, "the file added was changed")
            #expect(!state.hasPendingChanges)
        }

        /// #450. In a new archive too, whose first save is the first time any of
        /// it is written.
        @Test func anUnsavedArchiveInANewArchiveIsChangedInACopy() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.new, in: dir)
            let photos = try archive("photos.zip", of: ["p1.txt"], in: dir)
            let before = try Data(contentsOf: photos)
            #expect(await state.add(url: photos).value)
            let item = try row("photos.zip", in: state)
            try await state.openInPlace(item: item)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: item).value)

            let outer = try await save(state, in: dir)

            #expect(try systemEntries(outer) == ["photos.zip"])
            #expect(try systemEntries(try unpacked("photos.zip", from: outer, in: dir)).sorted() == ["dropped.txt", "p1.txt"])
            #expect(try Data(contentsOf: photos) == before, "the file added was changed")
        }

        /// #450. An unsaved archive looked into but not changed is saved as the
        /// file it is, byte for byte.
        @Test func anUnsavedArchiveOnlyLookedIntoIsSavedAsItIs() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let photos = try archive("photos.zip", of: ["p1.txt"], in: dir)
            #expect(await state.add(url: photos).value)
            try await state.openInPlace(item: try row("photos.zip", in: state))

            let outer = try await save(state, in: dir)

            #expect(try Data(contentsOf: try unpacked("photos.zip", from: outer, in: dir)) == Data(contentsOf: photos))
        }

        /// #450. What was undone in an unsaved archive is not pending: it is
        /// saved as the file it is.
        @Test func anAddTakenBackLeavesNothingPendingInAnUnsavedArchive() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let photos = try archive("photos.zip", of: ["p1.txt"], in: dir)
            #expect(await state.add(url: photos).value)
            let item = try row("photos.zip", in: state)
            try await state.openInPlace(item: item)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: item).value)
            state.remove(items: [try row("dropped.txt", in: state)])
            #expect(state.nestedDiffs.isEmpty)

            let outer = try await save(state, in: dir)

            #expect(try Data(contentsOf: try unpacked("photos.zip", from: outer, in: dir)) == Data(contentsOf: photos))
        }

        /// #450. Once saved, an unsaved archive that was open is open again, as
        /// one that was in the archive before: the window inside it stays there,
        /// with its selection.
        @Test func aSaveInsideAnUnsavedArchiveKeepsTheFolderAndTheSelection() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            #expect(await state.add(url: try archive("photos.zip", of: ["summer/p1.txt", "p2.txt"], in: dir)).value)
            try await state.openAsync(item: try row("photos.zip", in: state))
            try await state.openAsync(item: try row("summer", in: state))
            #expect(await state.add(url: try write("dropped", to: "dropped.txt", in: dir)).value)
            state.select([try row("p1.txt", in: state)])

            _ = try await save(state, in: dir)

            #expect(state.selectedItem.flatMap(state.namesFromTop(of:)) == ["photos.zip", "summer"], "the window left the folder")
            #expect(state.selectedItems.compactMap(state.namesFromTop(of:)) == [["photos.zip", "summer", "p1.txt"]])
            #expect(state.childItems?.map(\.name) == ["dropped.txt", "p1.txt"])
        }

        /// #450. An unsaved archive deleted from the list, or replaced by a file
        /// of its name, takes what was changed in it along.
        @Test(arguments: [true, false])
        func anUnsavedArchiveThatGoesTakesItsChangesAlong(replaced: Bool) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            #expect(await state.add(url: try archive("photos.zip", of: ["p1.txt"], in: dir)).value)
            let item = try row("photos.zip", in: state)
            try await state.openInPlace(item: item)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: item).value)

            if replaced {
                #expect(await state.add(url: try write("replaced", to: "new/photos.zip", in: dir)).value)
            } else {
                state.remove(items: [item])
            }
            #expect(state.nestedDiffs.isEmpty, "what was changed in it is still pending")
            #expect(!state.entries.values.contains { $0.name == "dropped.txt" })
            #expect(await state.add(url: try write("more", to: "more.txt", in: dir)).value)
            let outer = try await save(state, in: dir)

            #expect(try systemZipList(outer) == Set(["docs/a.txt", "top.txt", "more.txt"] + (replaced ? ["photos.zip"] : [])))
            if replaced {
                #expect(try text(try unpacked("photos.zip", from: outer, in: dir)) == "replaced")
            }
        }

        /// #450. However deep: an archive added into one opened inside the
        /// archive, and one added into an archive that isn't saved itself. Each
        /// is written into the archive around it, and the files on disk stay.
        @Test func unsavedArchivesInsideArchivesAreChangedInCopies() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let inner = try archive("inner.zip", of: ["i.txt"], in: dir)
            let outer = dir.appendingPathComponent("outer.zip")
            try SevenZipArchive.writeArchive(
                destination: outer, items: [.addFile(archivePath: "inner.zip", diskPath: inner)], options: .init(format: .zip))
            let photos = try archive("photos.zip", of: ["p.txt"], in: dir)
            let deep = try archive("deep.zip", of: ["d.txt"], in: dir)
            let before = try [photos, deep].map { try Data(contentsOf: $0) }
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let innerRow = try row("inner.zip", in: state)
            try await state.openInPlace(item: innerRow)

            #expect(await state.add(urls: [photos], into: innerRow).value)
            let photosRow = try row("photos.zip", in: state)
            try await state.openInPlace(item: photosRow)
            #expect(await state.add(urls: [deep], into: photosRow).value)
            let deepRow = try row("deep.zip", in: state)
            try await state.openInPlace(item: deepRow)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: deepRow).value)
            #expect(samePlace(try await quickLook(try row("dropped.txt", in: state), in: state),
                              dir.appendingPathComponent("dropped.txt")))
            await state.save()?.value

            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            let savedInner = try unpacked("inner.zip", from: outer, in: dir)
            #expect(try systemEntries(savedInner).sorted() == ["i.txt", "photos.zip"])
            let savedPhotos = try unpacked("photos.zip", from: savedInner, in: dir)
            #expect(try systemEntries(savedPhotos).sorted() == ["deep.zip", "p.txt"])
            #expect(try systemEntries(try unpacked("deep.zip", from: savedPhotos, in: dir)).sorted() == ["d.txt", "dropped.txt"])
            #expect(try [photos, deep].map { try Data(contentsOf: $0) } == before, "a file added was changed")
            #expect(state.entries.values.contains { $0.name == "dropped.txt" }, "not open again after the save")
        }

        /// #450. An archive in an unsaved one is written back into its copy.
        @Test func anArchiveInAnUnsavedArchiveIsChangedInItsCopy() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let inner = try archive("inner.zip", of: ["i.txt"], in: dir)
            let photos = dir.appendingPathComponent("photos.zip")
            try SevenZipArchive.writeArchive(
                destination: photos, items: [.addFile(archivePath: "inner.zip", diskPath: inner)], options: .init(format: .zip))
            let before = try Data(contentsOf: photos)
            #expect(await state.add(url: photos).value)
            try await state.openInPlace(item: try row("photos.zip", in: state))
            let innerRow = try row("inner.zip", in: state)
            try await state.openInPlace(item: innerRow)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: innerRow).value)

            let outer = try await save(state, in: dir)

            let saved = try unpacked("photos.zip", from: outer, in: dir)
            #expect(try systemEntries(saved) == ["inner.zip"])
            #expect(try systemEntries(try unpacked("inner.zip", from: saved, in: dir)).sorted() == ["dropped.txt", "i.txt"])
            #expect(try Data(contentsOf: photos) == before, "the file added was changed")
        }

        /// #450. A save changes nothing in the copy but what was changed in it,
        /// as in a window of its own: the files it held stay packed as they
        /// were, and the archive keeps its tags and its permissions. Of an
        /// archive inside, too: that was packed anew, all of it, into a file
        /// with neither (#251 G5).
        @Test(arguments: [true, false], [mode_t(0o600), 0o444])
        func aChangedArchiveInsideIsOtherwiseAsItWas(unsaved: Bool, _ mode: mode_t) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try write(String(repeating: "stored", count: 500), to: "source/stored.txt", in: dir)
            try run("/usr/bin/zip", ["-0", "../photos.zip", "stored.txt"], cwd: dir.appendingPathComponent("source"))
            let photos = dir.appendingPathComponent("photos.zip")
            let tag = Array("tagged".utf8)
            #expect(setxattr(photos.path, "com.apple.metadata:test", tag, tag.count, 0, 0) == 0)
            #expect(chmod(photos.path, mode) == 0)
            let outer = try archive("outer.zip", of: ["top.txt"], in: dir)
            if !unsaved {
                try SevenZipArchive.writeArchive(
                    source: outer, destination: outer, items: [.addFile(archivePath: "photos.zip", diskPath: photos)])
            }
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            if unsaved { #expect(await state.add(url: photos).value) }
            let item = try row("photos.zip", in: state)
            try await state.openInPlace(item: item)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: item).value)

            _ = try await save(state, in: dir)

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(outer, to: out)
            let saved = out.appendingPathComponent("photos.zip")
            #expect(try zipMethods(saved)["stored.txt"] == "stor", "packed anew")
            #expect(getxattr(saved.path, "com.apple.metadata:test", nil, 0, 0, 0) == tag.count, "its tags are gone")
            var status = stat()
            #expect(lstat(saved.path, &status) == 0 && status.st_mode & 0o777 == mode, "its permissions are gone")
        }

        /// #450, #251 G5. A link stored in the archive, to one on disk: what is
        /// changed in it is changed in a copy too, not in the archive it points
        /// at, which keeps its permissions as well.
        @Test func whatALinkPointsAtIsNotChanged() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let photos = try archive("elsewhere/photos.zip", of: ["p1.txt"], in: dir)
            #expect(chmod(photos.path, 0o444) == 0)
            let before = try Data(contentsOf: photos)
            try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link.zip"), withDestinationURL: photos)
            let outer = dir.appendingPathComponent("outer.zip")
            try run("/usr/bin/zip", ["-y", outer.path, "link.zip"], cwd: dir)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let item = try row("link.zip", in: state)
            try await state.openInPlace(item: item)
            try #require(item.children != nil, "a link doesn't open at all: nothing to change")
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: item).value)

            _ = try await save(state, in: dir)

            #expect(try Data(contentsOf: photos) == before, "the archive the link points at was changed")
            var status = stat()
            #expect(lstat(photos.path, &status) == 0 && status.st_mode & 0o777 == 0o444, "its permissions were changed")
            #expect(try systemEntries(try unpacked("link.zip", from: outer, in: dir)).sorted() == ["dropped.txt", "p1.txt"])
        }

        /// #450. One with a password of its own is written with it, and the save
        /// asks nobody again.
        @Test func anUnsavedArchiveKeepsItsPassword() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let asked = Count()
            state.passwordProvider = { _ in
                await asked.up()
                return "password"
            }
            #expect(await state.add(url: try copyOfFixture("password", "7z_encrypted_header.7z", in: dir)).value)
            let item = try row("7z_encrypted_header.7z", in: state)
            try await state.openInPlace(item: item)
            #expect(await asked.value == 1)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: item).value)

            let outer = try await save(state, in: dir)

            #expect(await asked.value == 1, "the save asked for the password again")
            let saved = try unpacked("7z_encrypted_header.7z", from: outer, in: dir)
            let opened = makeState()
            opened.passwordProvider = { _ in "password" }
            opened.open(url: saved)
            try await opened.openTask?.value
            #expect(opened.childItems?.contains { $0.name == "dropped.txt" } == true, "\(opened.childItems?.map(\.name) ?? [])")
            let entries = try SevenZipArchive(url: saved, password: "password").entries
            #expect(entries.first { $0.path == "dropped.txt" }?.isEncrypted == true, "what was added is not encrypted")
            let locked = makeState()
            locked.passwordProvider = { _ in nil }
            locked.open(url: saved)
            try? await locked.openTask?.value
            #expect(locked.childItems?.contains { $0.name == "dropped.txt" } != true, "it lists without its password")
        }

        /// #450. One whose password was not given when it opened, only its files
        /// being encrypted, is asked for by the save that adds to it, once: it
        /// is known from then on, though the save writes a copy.
        @Test(arguments: [true, false])
        func aPasswordTheSaveAsksForIsKnownFromThenOn(unsaved: Bool) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let locked = try copyOfFixture("password", "zip_aes256.zip", in: dir)
            let outer = try archive("outer.zip", of: ["top.txt"], in: dir)
            if !unsaved {
                try SevenZipArchive.writeArchive(
                    source: outer, destination: outer, items: [.addFile(archivePath: "zip_aes256.zip", diskPath: locked)])
            }
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            if unsaved { #expect(await state.add(url: locked).value) }
            let item = try row("zip_aes256.zip", in: state)
            state.passwordProvider = { _ in nil }
            try await state.openInPlace(item: item)
            #expect(await state.add(urls: [try write("dropped", to: "dropped.txt", in: dir)], into: item).value)
            let asked = Count()
            state.passwordProvider = { _ in
                await asked.up()
                return "password"
            }

            _ = try await save(state, in: dir)

            #expect(await asked.value == 1)
            #expect(try text(try await quickLook(try row("dropped.txt", in: state), in: state)) == "dropped")
            #expect(try text(try await quickLook(try row("README.md", in: state), in: state)).isEmpty == false)
            #expect(await asked.value == 1, "asked again")
        }

        /// #450. A save that fails leaves the archive as it was and what is
        /// pending pending, in the unsaved archive too; the next one writes it.
        @Test func aFailedSaveLeavesAnUnsavedArchiveToBeSavedAgain() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let outer = dir.appendingPathComponent("outer.zip")
            let before = try Data(contentsOf: outer)
            #expect(await state.add(url: try archive("photos.zip", of: ["p1.txt"], in: dir)).value)
            let item = try row("photos.zip", in: state)
            try await state.openInPlace(item: item)
            let dropped = try write("dropped", to: "dropped.txt", in: dir)
            #expect(await state.add(urls: [dropped], into: item).value)

            try FileManager.default.removeItem(at: dropped)
            await state.save()?.value
            #expect(state.saveError != nil, "saved without the file that is gone")
            #expect(try Data(contentsOf: outer) == before, "the archive changed")
            #expect(state.hasPendingChanges)

            try write("dropped", to: "dropped.txt", in: dir)
            state.clearSaveError()
            _ = try await save(state, in: dir)
            #expect(try systemEntries(try unpacked("photos.zip", from: outer, in: dir)).sorted() == ["dropped.txt", "p1.txt"])
        }

        /// #450. One that can't be written, as a rar, opens and shows what it
        /// holds, and nothing changes in it: as one already in the archive.
        @Test func anUnsavedArchiveThatCantBeWrittenOnlyOpens() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            #expect(await state.add(url: try copyOfFixture("defaultArchives", "defaultArchive.rar", in: dir)).value)
            let item = try row("defaultArchive.rar", in: state)
            #expect(!state.canChange(item), "closed")

            try await state.openInPlace(item: item)

            #expect(!state.displayedChildren(of: item).isEmpty, "\(state.error ?? "")")
            #expect(!state.canChange(item), "opened")
            #expect(state.canRemove([item]), "its row can't go")
        }

        /// #450. A file in an unsaved tar.gz comes out for Quick Look: its
        /// entries are those of the tar it unpacks to.
        @Test func aFileInAnUnsavedTarGzComesOut() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            try write("p1", to: "source/photos/p1.txt", in: dir)
            try run("/usr/bin/tar", ["czf", "../inner.tar.gz", "photos"], cwd: dir.appendingPathComponent("source"))
            #expect(await state.add(url: dir.appendingPathComponent("inner.tar.gz")).value)

            try await state.openInPlace(item: try row("inner.tar.gz", in: state))

            #expect(try text(try await quickLook(try row("p1.txt", in: state), in: state)) == "p1")
        }

        /// #450. Stopped before it is copied, it stays closed and leaves nothing
        /// behind, and it opens later. Nor does an archive inside, stopped while
        /// it is unpacked: what was there by then stayed until the next launch.
        @Test(arguments: [true, false])
        func anArchiveInsideWhoseOpeningIsStoppedStaysClosed(unsaved: Bool) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let photos = try archive("photos.zip", of: ["p1.txt"], in: dir)
            let outer = try archive("outer.zip", of: ["top.txt"], in: dir)
            if !unsaved {
                try SevenZipArchive.writeArchive(
                    source: outer, destination: outer, items: [.addFile(archivePath: "photos.zip", diskPath: photos)])
            }
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            if unsaved { #expect(await state.add(url: photos).value) }
            let item = try row("photos.zip", in: state)
            let movedOn = ExtractionCancelFlag()
            movedOn.cancel()
            let folders = { Set((try? FileManager.default.contentsOfDirectory(atPath: CacheCleaner.launchFolder.path)) ?? []) }
            let before = folders()

            await #expect(throws: CancellationError.self) {
                try await state.openInPlace(item: item, askingForPassword: false, cancel: movedOn)
            }
            #expect(item.children == nil && item.url == nil, "opened though it was stopped")
            let left = folders().subtracting(before)
            #expect(left.isEmpty, "left behind: \(left)")

            try await state.openInPlace(item: item)
            #expect(state.displayedChildren(of: item).map(\.name) == ["p1.txt"])
        }

        /// #450. The copy goes with the window, also of a file Finder has
        /// locked: a copy is locked as the file is, and couldn't be deleted.
        @Test func theCopyOfAnUnsavedArchiveGoesWithTheWindow() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let photos = try archive("photos.zip", of: ["p1.txt"], in: dir)
            #expect(chflags(photos.path, UInt32(UF_IMMUTABLE)) == 0)
            defer { chflags(photos.path, 0) }
            #expect(await state.add(url: photos).value)
            let item = try row("photos.zip", in: state)
            try await state.openInPlace(item: item)
            let copy = try #require(item.url)
            #expect(FileManager.default.fileExists(atPath: copy.path))

            state.clean()
            await state.cleanTask?.value

            #expect(!FileManager.default.fileExists(atPath: copy.path), "the copy stays behind")
            #expect(FileManager.default.fileExists(atPath: photos.path), "the file added went with it")
        }

        // MARK: Extracting

        /// Extracts `items` to a folder of their own and returns it.
        private func extract(_ items: [ArchiveItem], from state: ArchiveState, in dir: URL) async throws -> URL {
            let out = dir.appendingPathComponent("extracted-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            state.extract(items: items, to: out, smart: false)
            #expect(try await eventually { state.progressCenter.jobs.allSatisfy(\.isFinished) })
            #expect(state.progressCenter.jobs.last?.state == .done)
            return out
        }

        /// #450. Extract Selected writes unsaved files out with the rest: they
        /// were left out, and the extraction reported done.
        @Test(arguments: Window.allCases)
        func extractingBringsUnsavedFilesAlong(in window: Window) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(window, in: dir)
            try write("inside", to: "project/src/inside.txt", in: dir)
            try write("", to: "project/empty.txt", in: dir)
            #expect(await state.add(urls: [try write("notes", to: "notes.txt", in: dir), dir.appendingPathComponent("project")]).value)
            let items = try #require(state.root.map(state.displayedChildren(of:)))

            let out = try await extract(items, from: state, in: dir)

            let expected = ["notes.txt", "project", "project/empty.txt", "project/src", "project/src/inside.txt"]
                + (window == .opened ? ["docs", "docs/a.txt", "top.txt"] : [])
            #expect(try tree(out) == expected.sorted())
            #expect(try text(out.appendingPathComponent("notes.txt")) == "notes")
            #expect(try text(out.appendingPathComponent("project/src/inside.txt")) == "inside")
        }

        /// #450. A folder of the archive with unsaved files in it comes out with
        /// both, whichever way it is in there: a folder of its own, or one only
        /// its files name.
        @Test func aFolderComesOutWithTheUnsavedFilesInIt() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try write("a", to: "source/listed/a.txt", in: dir)
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent("source/listed/empty"), withIntermediateDirectories: true)
            let outer = dir.appendingPathComponent("outer.zip")
            try run("/usr/bin/zip", ["-r", outer.path, "listed"], cwd: dir.appendingPathComponent("source"))
            try SevenZipArchive.writeArchive(
                source: outer, destination: outer,
                items: [.addData(archivePath: "named/b.txt", data: Data("b".utf8)),
                        .addData(archivePath: "named/only/c.txt", data: Data("c".utf8))])
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let listed = try row("listed", in: state)
            let named = try row("named", in: state)
            #expect(listed.type == .directory && named.type == .virtual, "not the two kinds of folder")
            try write("new", to: "more/new.txt", in: dir)
            #expect(await state.add(urls: [dir.appendingPathComponent("more")], into: listed).value)
            #expect(await state.add(urls: [try write("first", to: "first.txt", in: dir)], into: try row("empty", in: state)).value)
            #expect(await state.add(urls: [try write("flat", to: "flat.txt", in: dir)], into: named).value)
            // nothing of the archive's own is left in this one, only what is added
            let only = try row("only", in: state)
            #expect(await state.add(urls: [try write("solo", to: "solo.txt", in: dir)], into: only).value)
            state.remove(items: [try row("c.txt", in: state)])

            let out = try await extract([listed, named], from: state, in: dir)

            #expect(try tree(out) == [
                "listed", "listed/a.txt", "listed/empty", "listed/empty/first.txt", "listed/more", "listed/more/new.txt",
                "named", "named/b.txt", "named/flat.txt", "named/only", "named/only/solo.txt",
            ])
            #expect(try text(out.appendingPathComponent("listed/more/new.txt")) == "new")
            #expect(try text(out.appendingPathComponent("named/only/solo.txt")) == "solo")
        }

        /// #450. A file and the folder it is in, both picked, come out once, the
        /// file in its folder, whichever is first: a search lists them by name.
        @Test(arguments: [true, false])
        func anUnsavedFileComesOutInItsFolder(folderFirst: Bool) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            try write("inside", to: "project/src/inside.txt", in: dir)
            #expect(await state.add(url: dir.appendingPathComponent("project")).value)
            let items = [try row("project", in: state), try row("inside.txt", in: state)]

            let out = try await extract(folderFirst ? items : items.reversed(), from: state, in: dir)

            #expect(try tree(out) == ["project", "project/src", "project/src/inside.txt"])
        }

        /// #450. An encrypted archive isn't asked to open for a file that isn't
        /// in it yet: no prompt for its password.
        @Test func anUnsavedFileOfAnEncryptedArchiveAsksForNoPassword() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = makeState()
            state.passwordProvider = { _ in nil }
            state.open(url: try copyOfFixture("password", "zip_aes256.zip", in: dir))
            try await state.openTask?.value
            let asked = Count()
            state.passwordProvider = { _ in
                await asked.up()
                return nil
            }
            #expect(await state.add(urls: [try write("notes", to: "notes.txt", in: dir), try archive("photos.zip", of: ["p1.txt"], in: dir)]).value)

            _ = try await quickLook(try row("notes.txt", in: state), in: state)
            try await state.openInPlace(item: try row("photos.zip", in: state))
            let out = try await extract([try row("notes.txt", in: state)], from: state, in: dir)

            #expect(try tree(out) == ["notes.txt"])
            #expect(await asked.value == 0, "asked for the password")
        }

        /// #450. An unsaved file that is gone fails the extraction, which says
        /// which one it is: also in a folder, which would come out without it.
        @Test(arguments: ["notes.txt", "project"])
        func extractingAnUnsavedFileGoneFromDiskSaysSo(picked: String) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let notes = try write("notes", to: "project/notes.txt", in: dir)
            try write("more", to: "project/more.txt", in: dir)
            #expect(await state.add(url: dir.appendingPathComponent("project")).value)
            try FileManager.default.removeItem(at: notes)
            let out = dir.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

            state.extract(items: [try row(picked, in: state)], to: out, smart: false)

            #expect(try await eventually { state.progressCenter.jobs.allSatisfy(\.isFinished) })
            guard case .failed(let message) = state.progressCenter.jobs.last?.state else {
                Issue.record("ended as \(String(describing: state.progressCenter.jobs.last?.state))")
                return
            }
            #expect(message.contains("notes.txt"), "\(message)")
            let left = try tree(out)
            #expect(left.isEmpty, "came out all the same: \(left)")
        }

        /// #450. A copy that can't be a clone, as from another disk, stops in the
        /// middle of a file, and leaves nothing of it.
        @Test func aCopyStopsInTheMiddleOfAFile() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("big.bin")
            try Data(repeating: 65, count: 20_000_000).write(to: source)
            let target = dir.appendingPathComponent("copy.bin")
            var reports: [Int64] = []

            #expect(throws: CancellationError.self) {
                try ArchiveExtractor.copy(source, to: target, flags: COPYFILE_ALL) {
                    reports.append($0)
                    return $0 < 5_000_000
                }
            }
            #expect(reports.count > 2 && reports.last! < 20_000_000, "\(reports)")
            #expect(!FileManager.default.fileExists(atPath: target.path), "half a file is left")

            try ArchiveExtractor.copy(source, to: target, flags: COPYFILE_ALL) { _ in true }
            #expect(FileManager.default.contentsEqual(atPath: source.path, andPath: target.path))
        }

        /// #450. The extraction's progress counts what is copied, and a cancel is
        /// heard between two files: the copies are clones, which report nothing.
        @Test func copyingUnsavedFilesReportsProgressAndStops() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.new, in: dir)
            #expect(await state.add(urls: [try write("12345", to: "a.txt", in: dir), try write("123", to: "b.txt", in: dir)]).value)
            let items = try ["a.txt", "b.txt"].map { try row($0, in: state) }
            let batches = try ArchiveBatchResolver().resolveBatches(
                for: items, in: state.entries, using: ArchiveEngineSelector7zip())
            let folders = ExtractionTempDirectories()
            defer { for folder in folders.all { try? FileManager.default.removeItem(at: folder) } }
            let extractor = ArchiveExtractor(
                archiveEngineSelector: ArchiveEngineSelector7zip(),
                passwordResolver: { _ in nil },
                onTempDirectoryCreated: { folders.add($0) })

            let reports = Reports(stopAfter: .max)
            let result = try await extractor.extract(batches: batches, onProgress: reports.take)
            #expect(result.urls.count == 2)
            // a byte copy would report more in between
            let completed = reports.taken.map(\.completed)
            #expect(completed.first == 0 && completed.contains(5) && completed == completed.sorted(), "\(completed)")
            #expect(reports.taken.allSatisfy { $0.total == 8 }, "\(reports.taken)")

            let stopped = Reports(stopAfter: 1)
            await #expect(throws: CancellationError.self) {
                try await extractor.extract(batches: batches, onProgress: stopped.take)
            }
            #expect(stopped.taken.count == 2, "went on after the cancel: \(stopped.taken)")
        }

        /// #450. Two unsaved files of one name, from two folders, both come out,
        /// as do an unsaved one and one the archive has.
        @Test func unsavedFilesOfOneNameAllComeOut() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            try write("one", to: "one/top.txt", in: dir)
            try write("two", to: "two/top.txt", in: dir)
            #expect(await state.add(urls: [dir.appendingPathComponent("one"), dir.appendingPathComponent("two")]).value)
            let items = state.entries.values.filter { $0.name == "top.txt" }
            #expect(items.count == 3)

            let out = try await extract(Array(items), from: state, in: dir)

            let names = try tree(out)
            #expect(names.count == 3, "\(names)")
            #expect(Set(try names.map { try text(out.appendingPathComponent($0)) }) == ["one", "two", "top.txt"])
        }

        /// #450. An unsaved file dragged out lands where it was dropped, and
        /// stays where it is on disk. So does an unsaved archive that is open:
        /// the file, not what it holds.
        @Test(arguments: Window.allCases)
        func draggingOutBringsAnUnsavedFile(in window: Window) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(window, in: dir)
            let notes = try write("notes", to: "notes.txt", in: dir)
            let photos = try archive("photos.zip", of: ["p1.txt"], in: dir)
            #expect(await state.add(urls: [notes, photos]).value)
            try await state.openInPlace(item: try row("photos.zip", in: state))
            let out = dir.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

            for name in ["notes.txt", "photos.zip", "p1.txt"] {
                try await state.fulfillDrag(item: try row(name, in: state), to: out.appendingPathComponent(name))
            }

            #expect(try tree(out) == ["notes.txt", "p1.txt", "photos.zip"])
            #expect(try text(out.appendingPathComponent("notes.txt")) == "notes")
            #expect(try Data(contentsOf: out.appendingPathComponent("photos.zip")) == Data(contentsOf: photos))
            #expect(try text(notes) == "notes", "the file added was moved")
        }

        /// #450. An unsaved folder comes out with the permissions and the date it
        /// has: with those of a new folder, others could look into a private one.
        /// One nothing can be put into, or locked in Finder, comes out as one its
        /// owner can change: as it was, it could not be moved into place.
        @Test func aFolderComesOutWithItsPermissionsAndItsDate() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let paths = ["private", "private/sealed", "private/locked", "sealed"]
            for path in paths { try write("inside", to: "\(path)/inside.txt", in: dir) }
            let date = Date(timeIntervalSince1970: 1_000_000_000)
            for (path, mode) in zip(paths.reversed(), [0o555, 0o750, 0o555, 0o700]) {
                try FileManager.default.setAttributes(
                    [.modificationDate: date, .posixPermissions: mode], ofItemAtPath: dir.appendingPathComponent(path).path)
            }
            let locked = dir.appendingPathComponent("private/locked")
            #expect(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
            defer {
                chflags(locked.path, 0)
                // the sealed ones can't be deleted with what they hold
                for path in paths { chmod(dir.appendingPathComponent(path).path, 0o700) }
            }
            #expect(await state.add(urls: ["private", "sealed"].map { dir.appendingPathComponent($0) }).value)

            let out = try await extract(
                [try row("private", in: state), try #require(state.childItems?.first { $0.name == "sealed" })], from: state, in: dir)

            for (path, mode) in zip(paths, [0o700, 0o755, 0o750, 0o755]) {
                let attributes = try FileManager.default.attributesOfItem(atPath: out.appendingPathComponent(path).path)
                #expect(attributes[.posixPermissions] as? Int == mode, "\(path): \(attributes[.posixPermissions] ?? "")")
                #expect(attributes[.modificationDate] as? Date == date, "\(path): \(attributes[.modificationDate] ?? "")")
                #expect(attributes[.immutable] as? Bool == false, "\(path) is locked")
                #expect(try text(out.appendingPathComponent("\(path)/inside.txt")) == "inside")
            }
        }

        /// #450. An unsaved folder that is gone fails the extraction too: it
        /// came out empty, under the name of the one that is gone.
        @Test func extractingAnUnsavedFolderGoneFromDiskSaysSo() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            let empty = dir.appendingPathComponent("empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            #expect(await state.add(url: empty).value)
            try FileManager.default.removeItem(at: empty)
            let out = dir.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

            state.extract(items: [try row("empty", in: state)], to: out, smart: false)

            #expect(try await eventually { state.progressCenter.jobs.allSatisfy(\.isFinished) })
            guard case .failed(let message) = state.progressCenter.jobs.last?.state else {
                Issue.record("ended as \(String(describing: state.progressCenter.jobs.last?.state))")
                return
            }
            #expect(message.contains("empty"), "\(message)")
            let left = try tree(out)
            #expect(left.isEmpty, "came out all the same: \(left)")
        }

        /// #450. A link added comes out as the link it is, and a folder with
        /// the tags it has.
        @Test func linksAndTagsComeOutAsTheyAre() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = try await open(.opened, in: dir)
            try write("inside", to: "project/inside.txt", in: dir)
            let project = dir.appendingPathComponent("project")
            try FileManager.default.createSymbolicLink(
                atPath: project.appendingPathComponent("link.txt").path, withDestinationPath: "inside.txt")
            let tag = Array("tagged".utf8)
            #expect(setxattr(project.path, "com.apple.metadata:test", tag, tag.count, 0, 0) == 0)
            #expect(await state.add(url: project).value)

            let out = try await extract([try row("project", in: state)], from: state, in: dir)

            let extracted = out.appendingPathComponent("project")
            #expect(try FileManager.default.destinationOfSymbolicLink(
                atPath: extracted.appendingPathComponent("link.txt").path) == "inside.txt")
            #expect(getxattr(extracted.path, "com.apple.metadata:test", nil, 0, 0, 0) == tag.count, "the folder lost its tags")
        }
    }
}

private actor Count {
    private(set) var value = 0
    func up() { value += 1 }
}

/// The progress an extraction reports; says stop after so many reports.
private final class Reports: @unchecked Sendable {
    private let lock = NSLock()
    private let stopAfter: Int
    private var reports: [(completed: Int64, total: Int64)] = []

    init(stopAfter: Int) { self.stopAfter = stopAfter }

    var taken: [(completed: Int64, total: Int64)] { lock.withLock { reports } }

    var take: ArchiveExtractionProgress {
        { [self] completed, total in
            lock.withLock {
                reports.append((completed, total))
                return reports.count <= stopAfter
            }
        }
    }
}
