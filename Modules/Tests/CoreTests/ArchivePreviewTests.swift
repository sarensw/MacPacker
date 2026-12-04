//
//  ArchivePreviewTests.swift
//  Modules
//
//  The Quick Look preview without Quick Look: what it says instead of a list,
//  and which engine reads for it (#251 H5, H7).
//

import AppKit
import Testing
import Foundation
@testable import ArchiveUI
@testable import Core

extension AllCoreTests {

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ArchivePreviewTests {

        private func fixture(_ folder: String, _ name: String) -> URL {
            Bundle.module.url(forResource: folder, withExtension: nil, subdirectory: "TestArchives")!.appendingPathComponent(name)
        }

        private func settings() -> UserDefaults {
            UserDefaults(suiteName: "ArchivePreviewTests-\(UUID().uuidString)")!
        }

        private func preview(_ url: URL, with defaults: UserDefaults) async throws -> ArchivePreviewViewController {
            let controller = ArchivePreviewViewController()
            controller.defaults = defaults
            _ = controller.view
            try await controller.loadPreview(of: url)
            return controller
        }

        /// #251 H5. An archive that can't be read says so, in place of a list:
        /// here one MacPacker may not open. (A file that is no archive at all
        /// can't stand in: 7-Zip lists it as one entry of its own name.)
        @Test func anArchiveThatCantBeReadSaysSo() async throws {
            let dir = try makeTempDir()
            let file = try copyOfFixture("defaultArchives", "defaultArchive.zip", in: dir)
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                try? FileManager.default.removeItem(at: dir)
            }

            let controller = try await preview(file, with: settings())

            #expect(controller.message?.hasPrefix("Couldn’t read this archive.") == true, "\(controller.message ?? "no message")")
        }

        /// #251 H5. An empty archive says so, rather than showing an empty list.
        @Test func anEmptyArchiveSaysSo() async throws {
            let controller = try await preview(fixture("zip", "empty.zip"), with: settings())

            #expect(controller.message?.hasPrefix("No entries read from this archive.") == true, "\(controller.message ?? "no message")")
        }

        /// #251 H5. An archive of hidden files alone, with hidden files not
        /// shown, says it has nothing to list; it showed an empty list. Shown,
        /// they are listed.
        @Test func anArchiveOfOnlyHiddenFilesSaysSo() async throws {
            let archive = fixture("zip", "onlyHiddenFiles.zip")

            let hiding = try await preview(archive, with: settings())
            #expect(hiding.message != nil, "an empty list without a word")

            let showing = settings()
            showing.set(true, forKey: Keys.showHiddenFiles)
            let listing = try await preview(archive, with: showing)
            #expect(listing.message == nil, "\(listing.message ?? "")")
        }

        /// #251 H5. An archive that can be read lists, with no message.
        @Test func anArchiveThatCanBeReadShowsNoMessage() async throws {
            let controller = try await preview(fixture("defaultArchives", "defaultArchive.zip"), with: settings())

            #expect(controller.message == nil, "\(controller.message ?? "")")
        }

        /// #251 H7. The preview reads with the engine picked in Settings ▸
        /// Formats, as the window does; left to MacPacker, with the default.
        @Test func thePreviewReadsWithTheEnginePickedInSettings() async throws {
            let zip = fixture("defaultArchives", "defaultArchive.zip")
            let automatic = try await preview(zip, with: settings())
            #expect(automatic.state?.activeEngine?.configId == ArchiveEngineType.`7zip`.configId)

            let picked = settings()
            let store = ArchiveEngineConfigStore(catalog: ArchiveTypeCatalog(), defaults: picked)
            store.isAutomatic = false
            store.setSelectedEngine(.xad, for: "zip")
            let controller = try await preview(zip, with: picked)

            #expect(controller.state?.activeEngine?.configId == ArchiveEngineType.xad.configId)
            #expect(controller.message == nil, "\(controller.message ?? "")")
        }
    }
}
