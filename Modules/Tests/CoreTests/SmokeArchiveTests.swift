//
//  SmokeArchiveTests.swift
//  Modules
//

import Foundation
import Testing
@testable import Core

/// Whether the MacPacker-TestArchives submodule is checked out. Where it is not,
/// its folder is empty: every suite that needs it is marked
/// `.enabled(if: testArchivesAvailable)` and skipped, and `SmokeArchiveTests`
/// keeps a few formats running.
let testArchivesAvailable =
    Bundle.module.url(forResource: "defaultArchives", withExtension: nil, subdirectory: "TestArchives") != nil

extension AllCoreTests {

    /// One archive per engine and common format, kept in this repository, so a
    /// clone without the test archives still opens and extracts something on
    /// each engine. Each holds `SmokeArchives/content`; rebuild them with
    /// `SmokeArchives/make_smoke_archives.sh`.
    @MainActor struct SmokeArchiveTests {

        enum Engine: Sendable {
            case sevenZip, xad

            var selector: any ArchiveEngineSelectorProtocol {
                switch self {
                case .sevenZip: ArchiveEngineSelector7zip()
                case .xad: ArchiveEngineSelectorXad()
                }
            }
        }

        private let folder = Bundle.module.url(forResource: "SmokeArchives", withExtension: nil)!

        @Test(arguments: [
            // ext, engine, type id
            ("zip", Engine.sevenZip, "zip"),
            ("7z", .sevenZip, "7zip"),
            ("tar.gz", .sevenZip, "tar"),
            ("tar.bz2", .sevenZip, "tar"),
            ("zip", .xad, "zip"),
            ("7z", .xad, "7zip"),
            ("tar.bz2", .xad, "tar")
        ])
        func lists(ext: String, engine: Engine, id: String) async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: engine.selector)
            state.open(url: folder.appendingPathComponent("smoke.\(ext)"))
            try await state.openTask?.value

            #expect(state.type?.id == id)
            #expect(state.entries.count == 4) // root, folder, folder/README.md, hello world.txt
            #expect(state.root?.children?.count == 2)
        }

        /// The SWCompression engine unpacks LZ4 to the one file inside.
        @Test func listsLz4OnSwc() async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelectorSwc())
            state.open(url: folder.appendingPathComponent("smoke.tar.lz4"))
            try await state.openTask?.value

            #expect(state.type?.id == "tar")
            #expect(state.entries.count == 2) // 1 item + root
        }

        @Test(arguments: ["zip", "7z", "tar.gz", "tar.bz2"])
        func extracts(ext: String) async throws {
            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.open(url: folder.appendingPathComponent("smoke.\(ext)"))
            try await state.openTask?.value
            let root = try #require(state.root)
            let (typeId, url) = try #require(ArchiveSupportUtilities().findHandlerAndUrl(for: root, in: state.entries))

            let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: destination) }
            let extractor = ArchiveExtractor(archiveEngineSelector: ArchiveEngineSelector7zip(), passwordResolver: { _ in nil })
            try await extractor.extractAll(url, archiveTypeId: typeId, to: destination)

            for file in ["hello world.txt", "folder/README.md"] {
                let extracted = try Data(contentsOf: destination.appendingPathComponent(file))
                let source = try Data(contentsOf: folder.appendingPathComponent("content/\(file)"))
                #expect(extracted == source, "\(file)")
            }
        }
    }
}
