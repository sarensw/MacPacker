//
//  ArchiveStateTests.swift
//  Modules
//
//  Created by Claude on 31.03.26.
//

import Testing
import Foundation
import Swift7zip
@testable import Core

extension AllCoreTests {

    // MARK: - Open (basic)

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateOpenTests {

        @Test func openZipFile() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.url == url)
            #expect(state.name == "defaultArchive.zip")
            #expect(state.type?.id == "zip")
            #expect(state.ext == "zip")
            #expect(!state.entries.isEmpty)
            #expect(state.root != nil)
            #expect(state.selectedItem === state.root)
            #expect(state.isBusy == false)
            #expect(state.error == nil)
        }

        /// Preview, Extract and Test read the archive file, which only an opened
        /// archive has: not the start page, not a new archive never saved.
        @Test func onlyAnOpenedArchiveCanBeRead() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            #expect(!state.canReadArchive)

            state.create(named: "New Archive")
            #expect(state.root != nil)
            #expect(!state.canReadArchive)

            let opened = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            opened.open(url: Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
                .appendingPathComponent("defaultArchive.zip"))
            try await opened.openTask?.value
            #expect(opened.canReadArchive)
        }

        @Test func open7zFile() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.7z")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.type?.id == "7zip")
            #expect(state.root != nil)
            #expect(state.selectedItem === state.root)
        }

        @Test func openTarGzCompound() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.tar.gz")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.type?.id == "tar")
            #expect(state.compositionType != nil)
            #expect(state.root != nil)
        }

        @Test func openInvalidFilePath() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let url = URL(fileURLWithPath: "/tmp/nonexistent_file_that_does_not_exist.zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.error != nil)
        }
    }

    // MARK: - Open with different engine selectors

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateEngineSelectorTests {

        @Test func openWith7zipEngine() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.type?.id == "zip")
            #expect(state.entries.count == 5)
            #expect(state.root != nil)
        }

        @Test func openWithXadEngine() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelectorXad())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.type?.id == "zip")
            #expect(state.entries.count == 5)
            #expect(state.root != nil)
        }
    }

    // MARK: - loadChildren(sortedBy:)

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateLoadChildrenTests {

        @Test func loadChildrenWithNilSort() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            state.loadChildren()

            #expect(state.childItems != nil)
            #expect(!state.childItems!.isEmpty)
        }

        @Test func loadChildrenAscendingByName() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value
            
            UserDefaults.standard.set(ArchiveSortOrder.name.rawValue, forKey: Keys.defaultOrderColumn)
            UserDefaults.standard.set(true, forKey: Keys.defaultOrderColumnAscending)

            state.loadChildren()

            let items = state.childItems!
            #expect(items.count == 2)
            // Directories come first, then files
            #expect(items[0].type == .directory)
            #expect(items[0].name == "folder")
            #expect(items[1].type == .file)
            #expect(items[1].name == "hello world.txt")
        }

        @Test func loadChildrenDescendingByName() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            UserDefaults.standard.set(ArchiveSortOrder.name.rawValue, forKey: Keys.defaultOrderColumn)
            UserDefaults.standard.set(false, forKey: Keys.defaultOrderColumnAscending)

            state.loadChildren()

            let items = state.childItems!
            #expect(items.count == 2)
            // Directories still come before files even in descending sort
            #expect(items[0].type == .directory)
            #expect(items[1].type == .file)
        }

        @Test func loadChildrenDefaultsToNameSortOnFirstLaunch() async throws {
            // Regression for #126: simulate a first launch where no header click has
            // ever persisted a sort — only the registration-domain defaults seeded at
            // startup. The list must already be name-ascending with folders on top,
            // matching the header arrow, instead of falling back to insertion order.
            UserDefaults.standard.removeObject(forKey: Keys.defaultOrderColumn)
            UserDefaults.standard.removeObject(forKey: Keys.defaultOrderColumnAscending)
            Keys.registerDefaults()

            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            state.loadChildren()

            let items = state.childItems!
            #expect(items.count == 2)
            #expect(items[0].type == .directory)
            #expect(items[0].name == "folder")
            #expect(items[1].type == .file)
            #expect(items[1].name == "hello world.txt")
        }

        @Test func directoriesBeforeFilesInSortedOrder() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            UserDefaults.standard.set(ArchiveSortOrder.name.rawValue, forKey: Keys.defaultOrderColumn)
            UserDefaults.standard.set(true, forKey: Keys.defaultOrderColumnAscending)

            state.loadChildren()

            let items = state.childItems!
            let directoryItems = items.filter { $0.type == .directory }
            let fileItems = items.filter { $0.type == .file }

            if let lastDirIndex = items.lastIndex(where: { $0.type == .directory }),
               let firstFileIndex = items.firstIndex(where: { $0.type == .file }) {
                #expect(lastDirIndex < firstFileIndex)
            }
            #expect(!directoryItems.isEmpty)
            #expect(!fileItems.isEmpty)
        }
    }

    // MARK: - openParent()

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateOpenParentTests {

        @Test func openParentNavigatesBackToRoot() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            // Navigate into the "folder" directory
            let dirChild = state.root!.children!
                .compactMap { state.entries[$0] }
                .first(where: { $0.type == .directory })!

            try await state.openAsync(item: dirChild)
            #expect(state.selectedItem === dirChild)

            // Navigate back
            state.openParent()
            #expect(state.selectedItem === state.root)
            #expect(state.selectedItems.contains(where: { $0 === dirChild }))
        }

        @Test func openParentOnRootStaysOnRoot() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.selectedItem === state.root)

            state.openParent()
            #expect(state.selectedItem === state.root)
        }

        /// At the top level there is nothing to go up to, but ⌘↑ still ends a
        /// search there: the list shows the top level again, not the results
        /// of a search whose text is gone.
        @Test func openParentOnRootEndsTheSearch() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value
            let topLevel = state.childItems?.map(\.name)

            state.search("README")
            #expect(state.childItems?.map(\.name) == ["README.md"])
            state.selectedItems = state.childItems ?? []
            state.isReloadNeeded = false

            state.openParent()

            #expect(state.searchText == "")
            #expect(state.childItems?.map(\.name) == topLevel)
            #expect(state.isReloadNeeded, "the list is not asked to show the top level")
            #expect(state.selectedItems.isEmpty, "a result the top level does not list is still selected")
        }

        /// Back and ⌘↑ go up from a folder, not from the top level.
        @Test func onlyAFolderCanGoUp() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.canGoUp == false)

            let dirChild = state.root!.children!
                .compactMap { state.entries[$0] }
                .first(where: { $0.type == .directory })!
            try await state.openAsync(item: dirChild)

            #expect(state.canGoUp)
        }
    }

    // MARK: - open(item:) for directory

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateOpenItemDirectoryTests {

        @Test func openDirectoryItem() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            let dirChild = state.root!.children!
                .compactMap { state.entries[$0] }
                .first(where: { $0.type == .directory })!

            try await state.openAsync(item: dirChild)

            #expect(state.selectedItem === dirChild)
            #expect(state.childItems != nil)
            #expect(!state.childItems!.isEmpty)

            // Verify children are the directory's children
            let childIds = Set(dirChild.children!.map { $0 })
            for child in state.childItems! {
                #expect(childIds.contains(child.id))
            }
        }
    }

    // MARK: - clean()

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateCleanTests {

        @Test func cleanResetsAllState() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            // Verify state is populated
            #expect(state.url != nil)
            #expect(state.root != nil)
            #expect(!state.entries.isEmpty)

            state.clean()

            #expect(state.url == nil)
            #expect(state.name == nil)
            #expect(state.type == nil)
            #expect(state.root == nil)
            #expect(state.selectedItem == nil)
            #expect(state.childItems == nil)
            #expect(state.error == nil)
            #expect(state.isBusy == false)
        }

        /// Closing a window, or opening another archive in it, hands its
        /// temporary files to the cleaner and goes on. They can be thousands of
        /// files, and removed on the main thread they kept the window from
        /// drawing (#301).
        @Test func cleanLeavesTheTemporaryFilesToTheCleaner() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            state.open(url: folderURL.appendingPathComponent("defaultArchive.zip"))
            try await state.openTask?.value
            let file = try #require(state.entries.values.first { $0.type == .file })
            let extracted = try await state.extractToTemp(item: file)

            state.clean()
            // The test holds the main actor until it awaits: what is gone by now
            // went on the main actor.
            #expect(FileManager.default.fileExists(atPath: extracted.path))

            await state.cleanTask?.value
            #expect(!FileManager.default.fileExists(atPath: extracted.path))
        }
    }

    // MARK: - cancelCurrentOperation()

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateCancelTests {

        @Test func cancelResetsState() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            state.cancelCurrentOperation()

            // Give the cancellation a moment to propagate
            try await Task.sleep(nanoseconds: 500_000_000)

            // After cancel, state should be reset
            #expect(state.root == nil)
            #expect(state.selectedItem == nil)
            #expect(state.entries.isEmpty)
        }
    }

    // MARK: - extractToTemp(item:)

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateExtractToTempTests {

        @Test func extractFileItemToTemp() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            let fileItem = state.entries.values.first(where: { $0.type == .file })!
            let extractedUrl = try await state.extractToTemp(item: fileItem)

            #expect(FileManager.default.fileExists(atPath: extractedUrl.path))
        }

        @Test func extractDirectoryItemToTemp() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            let dirItem = state.entries.values.first(where: { $0.type == .directory })!
            let extractedUrl = try await state.extractToTemp(item: dirItem)

            #expect(FileManager.default.fileExists(atPath: extractedUrl.path))
        }
    }

    // MARK: - extract(items:to:)

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateExtractItemsTests {

        @Test func extractItemsToDestination() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            let tempDest = FileManager.default.temporaryDirectory
                .appendingPathComponent("ArchiveStateTest_extractItems_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDest, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDest) }

            let fileItem = state.entries.values.first(where: { $0.type == .file })!

            state.extract(items: [fileItem], to: tempDest, smart: false)

            // Wait for the internal Task to complete
            try await Task.sleep(nanoseconds: 2_000_000_000)

            let contents = try FileManager.default.contentsOfDirectory(at: tempDest, includingPropertiesForKeys: nil)
            #expect(!contents.isEmpty)
        }
    }

    // MARK: - extract(to:) full archive

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateExtractFullTests {

        @Test func extractFullArchiveDoesNotCrash() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.root != nil)
            // Verify that the root has archiveTypeId and url set (needed for extract(to:))
            #expect(state.root?.archiveTypeId != nil)
            #expect(state.root?.url != nil)

            let tempDest = FileManager.default.temporaryDirectory
                .appendingPathComponent("ArchiveStateTest_extractFull_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDest, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDest) }

            // Use onStatusChange to detect when the internal Task finishes
            await withCheckedContinuation { continuation in
                state.onStatusChange = { status in
                    if status == .done {
                        continuation.resume()
                    }
                }
                state.extract(to: tempDest, smart: false)
            }

            #expect(state.error == nil)
            #expect(state.status == .idle)

            // Full-archive extraction produces the archive's files.
            let contents = try FileManager.default.contentsOfDirectory(at: tempDest, includingPropertiesForKeys: nil)
            #expect(!contents.isEmpty)
        }
    }

    // MARK: - select(_:)

    /// #251 C1. The selection is a set of entries, not of row numbers: the
    /// `..` row and the rows a tree opens no longer shift what a number means.
    /// Where the rows sit is the list's business (`ArchiveOutlineTests`).
    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateSelectTests {

        @Test func selectingAnEntrySelectsIt() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            state.open(url: folderURL.appendingPathComponent("defaultArchive.zip"))
            try await state.openTask?.value
            state.loadChildren()

            state.select([state.childItems![0]])

            #expect(state.selectedItems.count == 1)
            #expect(state.selectedItems[0] === state.childItems![0])
        }

        @Test func selectingSeveralEntriesSelectsThemAll() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            state.open(url: folderURL.appendingPathComponent("defaultArchive.zip"))
            try await state.openTask?.value
            state.loadChildren()

            state.select(state.childItems!)

            #expect(state.selectedItems.count == 2)
            state.select([])
            #expect(state.selectedItems.isEmpty)
        }
    }

    // MARK: - Status tracking

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateStatusTests {

        @Test func statusCallbackFiresDuringOpen() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            var statuses: [ArchiveStateStatus] = []
            state.onStatusChange = { status in
                statuses.append(status)
            }

            state.open(url: url)
            try await state.openTask?.value

            #expect(statuses.contains(.processing))
            #expect(statuses.contains(.done))
        }

        @Test func statusIsIdleAfterOpen() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            // After done fires, status resets to idle
            #expect(state.status == .idle)
        }
    }

    // MARK: - Error handling

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateErrorTests {

        @Test func openNonexistentFileProducesError() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let url = URL(fileURLWithPath: "/tmp/absolutely_does_not_exist_\(UUID().uuidString).zip")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.error != nil)
        }

        @Test func openInvalidArchiveProducesError() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let zipFolder = Bundle.module.url(forResource: "zip", withExtension: nil, subdirectory: "TestArchives")!
            let url = zipFolder.appendingPathComponent("zipVariantInvalid.png")

            state.open(url: url)
            try await state.openTask?.value

            // A PNG is not a valid archive; this should either set an error or have no entries
            let hasError = state.error != nil
            let noEntries = state.entries.isEmpty
            #expect(hasError || noEntries)
        }
    }

    // MARK: - Multiple opens

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateMultipleOpenTests {

        @Test func openSecondArchiveResetsAndLoads() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!

            // Open first archive
            let zipUrl = folderURL.appendingPathComponent("defaultArchive.zip")
            state.open(url: zipUrl)
            try await state.openTask?.value

            #expect(state.type?.id == "zip")
            let firstEntryCount = state.entries.count

            // Open second archive
            let sevenzUrl = folderURL.appendingPathComponent("defaultArchive.7z")
            state.open(url: sevenzUrl)
            try await state.openTask?.value

            #expect(state.type?.id == "7zip")
            #expect(state.url == sevenzUrl)
            #expect(state.name == "defaultArchive.7z")
            #expect(state.root != nil)
            #expect(state.selectedItem === state.root)
            #expect(state.error == nil)
        }

        @Test func openSameArchiveTwice() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value
            let firstRoot = state.root

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.root != nil)
            // Root is a new instance after re-open
            #expect(state.root !== firstRoot)
            #expect(state.type?.id == "zip")
        }

        /// One window per archive (issue #256). The start page's recents and a
        /// drop on an empty window open through here: an archive another window
        /// has open brings that window forward instead of loading a second time.
        @Test func anArchiveOpenInAnotherWindowBringsThatWindowForward() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let url = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
                .appendingPathComponent("defaultArchive.zip")
            var asked: [URL] = []
            state.focusWindowHolding = { asked.append($0); return true }

            state.openDropped(url: url)
            #expect(asked == [url])
            #expect(!state.hasArchive, "opened a second time")

            // open in no other window: it opens here
            state.focusWindowHolding = { _ in false }
            state.openDropped(url: url)
            try await state.openTask?.value
            #expect(state.url == url)
        }
    }

    // MARK: - Password handling

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStatePasswordTests {

        @Test func openPasswordProtectedArchiveWithProvider() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            // Was defaultArchive_password.zip, whose password nobody knows —
            // these tests only ever "passed" because a wrong password used to
            // write empty files and report success. Fixture since deleted.
            let zipFolder = Bundle.module.url(forResource: "password", withExtension: nil, subdirectory: "TestArchives")!
            let url = zipFolder.appendingPathComponent("zip_zipcrypto.zip")

            state.passwordProvider = { _ in
                return "password"
            }

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.root != nil)
            #expect(!state.entries.isEmpty)
        }

        @Test func openPasswordProtectedArchiveWithoutProvider() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            // Was defaultArchive_password.zip, whose password nobody knows —
            // these tests only ever "passed" because a wrong password used to
            // write empty files and report success. Fixture since deleted.
            let zipFolder = Bundle.module.url(forResource: "password", withExtension: nil, subdirectory: "TestArchives")!
            let url = zipFolder.appendingPathComponent("zip_zipcrypto.zip")

            // No password provider set - should either error or have empty/partial entries
            state.open(url: url)
            try await state.openTask?.value

            // The archive may still open (listing may work without password on some formats)
            // but extraction would fail. At minimum, verify no crash occurred.
            let opened = state.root != nil
            let hasError = state.error != nil
            #expect(opened || hasError)
        }
    }

    // MARK: - open(item:) for nested archive

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateNestedArchiveTests {

        @Test func openNestedArchiveItem() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            // Navigate into "folder" directory
            let dirChild = state.root!.children!
                .compactMap { state.entries[$0] }
                .sorted { $0.name < $1.name }
                .first(where: { $0.type == .directory })!

            try await state.openAsync(item: dirChild)

            // Find NestedArchive.zip inside "folder"
            let nestedArchive = state.childItems!
                .first(where: { $0.name == "NestedArchive.zip" })!

            #expect(nestedArchive.type == .file)

            // Opening the nested archive should unfold it
            try await state.openAsync(item: nestedArchive)

            #expect(state.selectedItem === nestedArchive)
            #expect(state.childItems != nil)
            #expect(!state.childItems!.isEmpty)

            // Verify the nested archive's children are present
            let nestedNames = state.childItems!.map { $0.name }.sorted()
            #expect(nestedNames.contains("keynote.pdf"))
            #expect(nestedNames.contains("photo.psd"))
            #expect(nestedNames.contains("taxes.xlsx"))
        }

        /// A nested archive that has been opened is still an entry of the
        /// archive around it, and extracting it has to write that file out.
        ///
        /// Opening one gives the item its own `url` and `archiveTypeId`, and the
        /// handler lookup used to start at the item itself — so MacPacker tried
        /// to extract NestedArchive.zip out of NestedArchive.zip and wrote
        /// nothing at all.
        @Test func extractOpenedNestedArchiveItself() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            state.open(url: folderURL.appendingPathComponent("defaultArchive.zip"))
            try await state.openTask?.value

            let dirChild = state.root!.children!
                .compactMap { state.entries[$0] }
                .first(where: { $0.type == .directory })!
            try await state.openAsync(item: dirChild)

            let nestedArchive = state.childItems!.first(where: { $0.name == "NestedArchive.zip" })!
            try await state.openAsync(item: nestedArchive)   // unfolds it

            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("ExtractNestedArchive_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: destination) }

            // wait for the extraction task, the same way extractFullArchive does
            await withCheckedContinuation { continuation in
                state.onStatusChange = { status in
                    if status == .done {
                        continuation.resume()
                    }
                }
                state.extract(items: [nestedArchive], to: destination, smart: false)
            }

            // Byte-compare against the fixture: the extracted file is named after
            // the item no matter what the engine produced, so a name check alone
            // passes even when the wrong entry was read.
            let written = destination.appendingPathComponent("NestedArchive.zip")
            #expect(FileManager.default.fileExists(atPath: written.path),
                    "the nested archive itself was not extracted")
            let fixture = Bundle.module.url(forResource: "defaultArchiveContent", withExtension: nil, subdirectory: "TestArchives")!
                .appendingPathComponent("folder/NestedArchive.zip")
            #expect(try Data(contentsOf: written) == Data(contentsOf: fixture),
                    "the extracted file is not the nested archive")

            // and only that: its entries belong to a different archive, so they
            // must not be unpacked into the destination alongside it
            let names = try FileManager.default
                .contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
                .map(\.lastPathComponent)
            #expect(names == ["NestedArchive.zip"], "unexpected extra output: \(names)")
        }

        /// A zip holding jar/aar/apk packages: double-clicking one must unfold
        /// it in place (browse into it) instead of handing it to the system.
        @Test(arguments: ["jar", "aar", "apk"])
        func opensZipBasedPackageInsideZip(ext: String) async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("NestedPackageTests-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }

            let fixtures = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            // The defaultArchives fixture set only ships a .jar; aar and apk are
            // the same zip payload under a different extension, so derive them
            // from it — no extra fixtures to keep in the TestArchives submodule.
            try FileManager.default.copyItem(
                at: fixtures.appendingPathComponent("defaultArchive.jar"),
                to: dir.appendingPathComponent("lib.\(ext)")
            )

            let outer = dir.appendingPathComponent("outer.zip")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            p.arguments = ["-r", outer.path, "lib.\(ext)"]
            p.currentDirectoryURL = dir
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)

            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.open(url: outer)
            try await state.openTask?.value

            let package = try #require(
                state.entries.values.first { $0.type == .file && $0.name == "lib.\(ext)" }
            )
            try await state.openAsync(item: package)

            #expect(state.selectedItem === package)
            #expect(state.childItems?.isEmpty == false)
            #expect(state.childItems?.contains { $0.name == "hello world.txt" } == true)
        }

        private func row(_ name: String, in state: ArchiveState) throws -> ArchiveItem {
            try #require(state.entries.values.first { $0.name == name && $0.type != .root }, "no row \(name)")
        }

        /// An archive that comes with a folder tree of its own, as disk images do,
        /// lists inside another archive what it lists when it is opened itself,
        /// and its files come out of it. Its rows hung off an item that was not
        /// in the window: it opened, and was empty.
        @Test(arguments: ["dmg", "fat", "qcow2", "vdi", "vhd", "vhdx", "vmdk", "wim", "xar"])
        func anArchiveWithATreeOfItsOwnOpensInsideAnother(ext: String) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let name = "defaultArchive.\(ext)"
            let fixture = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!.appendingPathComponent(name)
            let alone = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            alone.open(url: fixture)
            try await alone.openTask?.value
            let zip = dir.appendingPathComponent("outer.zip")
            try SevenZipArchive.writeArchive(
                destination: zip, items: [.addFile(archivePath: name, diskPath: fixture)], options: .init(format: .zip))
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.open(url: zip)
            try await state.openTask?.value
            let item = try row(name, in: state)

            try await state.openInPlace(item: item)

            let names = state.displayedChildren(of: item).map(\.name).sorted()
            #expect(names == alone.displayedChildren(of: try #require(alone.root)).map(\.name).sorted(), "\(state.error ?? "")")
            #expect(names.contains("hello world.txt"))
            let readme = try row("README.md", in: state)
            #expect(state.namesFromTop(of: readme) == [name, "folder", "README.md"])
            let aloneReadme = try await alone.extractToTemp(item: try row("README.md", in: alone))
            #expect(try Data(contentsOf: await state.extractToTemp(item: readme)) == Data(contentsOf: aloneReadme))

            // a double click goes into it
            try await state.openAsync(item: item)
            #expect(state.childItems?.map(\.name).sorted() == names)
        }

        // MARK: Archives without an extension

        /// Where an installer package is: opened itself, as it is or by the name
        /// of what it is, or within another archive.
        enum PackagePlace: CaseIterable, Sendable {
            case opened, calledXar, inAZip
        }

        /// A window that shows what `package`, of `pkg/`, holds.
        private func open(
            _ package: String, _ place: PackagePlace, in dir: URL, opening: @escaping (URL) -> Void
        ) async throws -> ArchiveState {
            let fixture = Bundle.module.url(forResource: "pkg", withExtension: nil, subdirectory: "TestArchives")!.appendingPathComponent(package)
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.openFileExternally = opening
            switch place {
            case .opened:
                state.open(url: fixture)
            case .calledXar:
                let xar = dir.appendingPathComponent("package.xar")
                try FileManager.default.copyItem(at: fixture, to: xar)
                state.open(url: xar)
            case .inAZip:
                let zip = dir.appendingPathComponent("outer.zip")
                try SevenZipArchive.writeArchive(
                    destination: zip, items: [.addFile(archivePath: package, diskPath: fixture)], options: .init(format: .zip))
                state.open(url: zip)
            }
            try await state.openTask?.value
            if place == .inAZip { try await state.openAsync(item: try row(package, in: state)) }
            // 7-Zip reads the gzip of a component's one payload by itself
            for name in package == "component.pkg" ? ["Payload~"] : ["Payload", "Payload~"] {
                try await state.openAsync(item: try row(name, in: state))
            }
            return state
        }

        /// What an installer package installs is an archive in it, `Payload`,
        /// and only its bytes say so. It opens wherever the package is: within
        /// another archive it went to the system, which has no app for it.
        @Test(arguments: ["component.pkg", "distribution.pkg"], PackagePlace.allCases)
        func thePayloadOfAPackageOpens(package: String, place: PackagePlace) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            var opened: [URL] = []
            let state = try await open(package, place, in: dir) { opened.append($0) }

            #expect(opened.isEmpty, "handed to the system: \(opened.map(\.lastPathComponent))")
            #expect(state.selectedItem?.name == "Payload~")
            #expect(state.childItems?.map(\.name).sorted() == ["hello world.txt", "table.xlsx"], "\(state.error ?? "")")
        }

        /// A workbook is a zip by its bytes and a workbook by its name, which is
        /// what counts, in an installer package as anywhere: it opens in its
        /// app. In a package it opened as a zip.
        @Test(arguments: ["component.pkg", "distribution.pkg"], PackagePlace.allCases)
        func aWorkbookInAPackageOpensInItsApp(package: String, place: PackagePlace) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            var opened: [URL] = []
            let state = try await open(package, place, in: dir) { opened.append($0) }

            try await state.openAsync(item: try row("table.xlsx", in: state))
            try await state.openAsync(item: try row("hello world.txt", in: state))

            #expect(opened.map(\.lastPathComponent) == ["table.xlsx", "hello world.txt"])
            #expect(try opened.last.map { try String(contentsOf: $0, encoding: .utf8) } == "Hello World!\n")
            #expect(state.selectedItem?.name == "Payload~", "the window left its folder")
        }

        /// An archive that has no extension opens as what its bytes say, and is
        /// written back as that: a 7z stays a 7z. Any other file without one
        /// goes to its app.
        @Test(arguments: CompressionOptions.Format.allCases, CompressionOptions.Format.allCases)
        func anArchiveWithoutAnExtensionOpensAndIsWrittenBackAsWhatItIs(
            outer outerFormat: CompressionOptions.Format, inner innerFormat: CompressionOptions.Format
        ) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let photos = dir.appendingPathComponent("photos")
            try SevenZipArchive.writeArchive(
                destination: photos, items: [.addData(archivePath: "p1.txt", data: Data("p1".utf8))],
                options: .init(format: innerFormat))
            let outer = dir.appendingPathComponent("outer.\(outerFormat.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: outer,
                items: [.addFile(archivePath: "photos", diskPath: photos),
                        .addData(archivePath: "readme", data: Data("readme".utf8))],
                options: .init(format: outerFormat))
            let dropped = dir.appendingPathComponent("dropped.txt")
            try Data("dropped".utf8).write(to: dropped)
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.defaults = isolatedDefaults()
            var opened: [URL] = []
            state.openFileExternally = { opened.append($0) }
            state.open(url: outer)
            try await state.openTask?.value

            try await state.openAsync(item: try row("readme", in: state))
            #expect(opened.map(\.lastPathComponent) == ["readme"])

            try await state.openAsync(item: try row("photos", in: state))
            #expect(state.childItems?.map(\.name) == ["p1.txt"], "\(state.error ?? "")")
            #expect(await state.add(url: dropped).value)
            await state.save()?.value

            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(state.childItems?.map(\.name).sorted() == ["dropped.txt", "p1.txt"], "the window left its folder")
            #expect(opened.count == 1, "handed to the system: \(opened.map(\.lastPathComponent))")
            let out = dir.appendingPathComponent("out")
            try systemExtract(outer, to: out)
            let saved = out.appendingPathComponent("photos")
            #expect(try archiveFormat(of: saved) == innerFormat.rawValue)
            #expect(try systemEntries(saved).sorted() == ["dropped.txt", "p1.txt"])
        }
    }

    // MARK: - loadChildren edge cases

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateLoadChildrenEdgeCaseTests {

        @Test func loadChildrenWithNoSelectedItem() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())

            // No archive opened, selectedItem is nil
            state.loadChildren()
            #expect(state.childItems == nil)
        }

        @Test func loadChildrenAfterClean() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            state.clean()

            state.loadChildren()
            #expect(state.childItems == nil)
        }
    }

    // MARK: - ArchiveState properties after open

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStatePropertiesTests {

        @Test func propertiesAreCorrectlySetAfterOpen() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.tar")

            state.open(url: url)
            try await state.openTask?.value

            #expect(state.url == url)
            #expect(state.name == "defaultArchive.tar")
            #expect(state.type?.id == "tar")
            #expect(state.ext == "tar")
            #expect(state.root != nil)
            #expect(state.root?.type == .root)
            #expect(state.selectedItem === state.root)
            #expect(state.isBusy == false)
            #expect(state.status == .idle)
        }

        @Test func initialStateIsClean() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())

            #expect(state.url == nil)
            #expect(state.name == nil)
            #expect(state.type == nil)
            #expect(state.ext == nil)
            #expect(state.entries.isEmpty)
            #expect(state.root == nil)
            #expect(state.selectedItem == nil)
            #expect(state.childItems == nil)
            #expect(state.isBusy == false)
            #expect(state.error == nil)
            #expect(state.status == .idle)
        }
    }

    // MARK: - openParent with selectedItems tracking

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateOpenParentSelectedItemsTests {

        @Test func openParentSetsSelectedItemsToPreviousItem() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            let dirChild = state.root!.children!
                .compactMap { state.entries[$0] }
                .first(where: { $0.type == .directory })!

            try await state.openAsync(item: dirChild)

            let previousSelected = state.selectedItem

            state.openParent()

            // selectedItems should contain the previous directory
            #expect(state.selectedItems.count == 1)
            #expect(state.selectedItems[0] === previousSelected)
        }

        @Test func openParentOnRootKeepsEmptyOrUnchangedSelectedItems() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            state.openParent()

            // Root stays root; openParent on root returns early
            #expect(state.selectedItem === state.root)
        }
    }

    // MARK: - Status text tracking

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateStatusTextTests {

        @Test func statusTextCallbackFires() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            var texts: [String?] = []
            state.onStatusTextChange = { text in
                texts.append(text)
            }

            state.open(url: url)
            try await state.openTask?.value

            // At minimum, "Loading" should have been emitted
            let nonNilTexts = texts.compactMap { $0 }
            #expect(!nonNilTexts.isEmpty)
        }

        @Test func statusTextUpdatedDuringOpen() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            var texts: [String?] = []
            state.onStatusTextChange = { text in
                texts.append(text)
            }

            state.open(url: url)
            try await state.openTask?.value

            // Verify that status text was set during loading
            let allTexts = texts.compactMap { $0 }
            #expect(allTexts.contains("Loading"))
        }
    }

    // MARK: - Extract to temp with XAD engine

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchiveStateExtractToTempXadTests {

        @Test func extractFileItemToTempWithXad() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelectorXad())
            let folderURL = Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives")!
            let url = folderURL.appendingPathComponent("defaultArchive.zip")

            state.open(url: url)
            try await state.openTask?.value

            let fileItem = state.entries.values.first(where: { $0.type == .file })!
            let extractedUrl = try await state.extractToTemp(item: fileItem)

            #expect(FileManager.default.fileExists(atPath: extractedUrl.path))
        }
    }

    // MARK: - Search result order

    @MainActor struct ArchiveStateSearchOrderTests {

        /// The same file name in three folders: the sort column cannot tell the
        /// matches apart, so the order has to come from the path — and stay put
        /// while the query narrows, instead of following the entries dictionary.
        @Test func searchResultsWithEqualNamesOrderByPath() async throws {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("SearchOrderTests-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: dir) }
            let src = dir.appendingPathComponent("src")
            for folder in ["c", "a", "b"] {
                try FileManager.default.createDirectory(
                    at: src.appendingPathComponent(folder), withIntermediateDirectories: true)
                try folder.write(to: src.appendingPathComponent("\(folder)/dup.txt"),
                                 atomically: true, encoding: .utf8)
            }
            let zip = dir.appendingPathComponent("dups.zip")
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            p.arguments = ["-r", zip.path, "a", "b", "c"]
            p.currentDirectoryURL = src
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            try p.run()
            p.waitUntilExit()

            UserDefaults.standard.set(ArchiveSortOrder.name.rawValue, forKey: Keys.defaultOrderColumn)
            UserDefaults.standard.set(true, forKey: Keys.defaultOrderColumnAscending)

            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.open(url: zip)
            try await state.openTask?.value

            state.search("dup")
            let paths = state.childItems!.map { $0.virtualPath ?? $0.name }
            #expect(paths == ["a/dup.txt", "b/dup.txt", "c/dup.txt"])

            state.search("dup.")
            #expect(state.childItems!.map { $0.virtualPath ?? $0.name } == paths)
        }
    }
}
