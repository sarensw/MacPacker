//
//  ZipWriteTests.swift
//  Modules
//
//  Created by Stephan Arenswald on 16.07.26.
//
//  Create and edit tests, for zip and for 7z. Fixtures are generated at test
//  time, or are copies of the checked-in test archives — none of those is
//  ever written to.
//

import Testing
import Foundation
import Swift7zip
@testable import Core

// MARK: - Fixture helpers

/// Creates a fresh temp directory for one test.
func makeTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ZipWriteTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Runs a CLI tool and returns stdout. Used to build/verify fixtures with
/// the system zip tools so our writer is verified independently.
@discardableResult
func run(_ tool: String, _ args: [String], cwd: URL? = nil) throws -> String {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    if let cwd { p.currentDirectoryURL = cwd }
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    try p.run()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    let text = String(data: data, encoding: .utf8) ?? ""
    #expect(p.terminationStatus == 0, "\(tool) \(args.joined(separator: " ")) failed: \(text)")
    return text
}

/// The archives MacPacker edits, each built by a tool that shares no code with
/// our writer: `zip`, and 7-Zip's own command line for a 7z.
///
/// 7z comes twice, since it drops an entry in two ways. A solid archive packs
/// its files into one block, and what a removal leaves of that block is
/// decompressed and packed again. Without solid blocks every file is a block of
/// its own, and the ones that stay are copied as they are — as in a zip.
enum EditableArchive: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case zip = "zip"
    case sevenZSolid = "7z, solid"
    case sevenZNonSolid = "7z, not solid"

    var format: CompressionOptions.Format { self == .zip ? .zip : .sevenZ }
    var testDescription: String { rawValue }
}

extension CompressionOptions.Format {
    /// The format's id in the catalog, which the engine settings are kept under.
    var typeId: String { ArchiveTypeCatalog().type(writtenAs: self)!.id }
}

/// Packs `members` of the folder `source` into `archive`, with the format's own
/// command line.
func pack(_ kind: EditableArchive, _ members: [String], of source: URL, into archive: URL) throws {
    switch kind {
    case .zip:
        try run("/usr/bin/zip", ["-r", archive.path] + members, cwd: source)
    case .sevenZSolid, .sevenZNonSolid:
        try sevenZip(sevenZipTool(), ["a", "-ms=\(kind == .sevenZSolid ? "on" : "off")", archive.path] + members,
                     cwd: source)
    }
}

/// Builds a fixture with the format's own CLI (independent of our writer):
/// root.txt, folder/one.txt, folder/two.txt, other/keep.txt
func makeSystemFixture(_ kind: EditableArchive, in dir: URL) throws -> URL {
    let src = dir.appendingPathComponent("src")
    try FileManager.default.createDirectory(at: src.appendingPathComponent("folder"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: src.appendingPathComponent("other"), withIntermediateDirectories: true)
    try "root".write(to: src.appendingPathComponent("root.txt"), atomically: true, encoding: .utf8)
    try "one".write(to: src.appendingPathComponent("folder/one.txt"), atomically: true, encoding: .utf8)
    try "two".write(to: src.appendingPathComponent("folder/two.txt"), atomically: true, encoding: .utf8)
    try "keep".write(to: src.appendingPathComponent("other/keep.txt"), atomically: true, encoding: .utf8)
    let archive = dir.appendingPathComponent("fixture.\(kind.format.rawValue)")
    try pack(kind, ["root.txt", "folder", "other"], of: src, into: archive)
    if kind != .zip {
        // the two kinds of 7z differ in nothing else, so that they do is checked
        let solid = try sevenZip(sevenZipTool(), ["l", "-slt", archive.path]).contains("\nSolid = +")
        #expect(solid == (kind == .sevenZSolid), "\(archive.lastPathComponent) is not a 7z of the kind \(kind)")
    }
    return archive
}

func makeSystemZipFixture(in dir: URL) throws -> URL {
    try makeSystemFixture(.zip, in: dir)
}

/// A checked-in test archive, copied into `dir`. A test that changes one changes
/// the copy: the fixtures themselves are never written to.
func copyOfFixture(_ folder: String, _ name: String, in dir: URL) throws -> URL {
    let copy = dir.appendingPathComponent(name)
    try FileManager.default.copyItem(
        at: Bundle.module.url(forResource: folder, withExtension: nil, subdirectory: "TestArchives")!.appendingPathComponent(name), to: copy)
    return copy
}

/// `zip/appledouble.zip`, copied into `dir`: Finder's sidecars beside their files
/// and under the `__MACOSX/` mirror, and the decoys that only look like them. As
/// a 7z it holds the same entries, taken out of that zip and packed again by
/// 7-Zip's own command line, which folds nothing.
func appleDoubleFixture(_ format: CompressionOptions.Format, in dir: URL) throws -> URL {
    let zip = try copyOfFixture("zip", "appledouble.zip", in: dir)
    guard format == .sevenZ else { return zip }
    let entries = dir.appendingPathComponent("appledouble")
    try sevenZip(sevenZipTool(), ["x", "-y", "-o\(entries.path)", zip.path])
    let sevenZ = dir.appendingPathComponent("appledouble.7z")
    try sevenZip(sevenZipTool(), ["a", sevenZ.path, "payload", "__MACOSX"], cwd: entries)
    return sevenZ
}

/// Entry paths as listed by the independent system tool (`unzip -Z1`), in
/// file order and with duplicates kept — a `Set` would hide exactly the
/// duplicate that an add over an existing name used to leave behind.
func systemZipEntries(_ zip: URL) throws -> [String] {
    let out = try run("/usr/bin/unzip", ["-Z1", zip.path])
    return out.split(separator: "\n").map(String.init)
}

/// Entry paths as listed by the independent system tool (`unzip -Z1`).
func systemZipList(_ zip: URL) throws -> Set<String> {
    Set(try systemZipEntries(zip))
}

/// Entry paths as the format's own tool lists them — `unzip -Z1` for a zip,
/// `7z l -slt` for a 7z — with duplicates kept, and with the sidecars our reader
/// hides. A folder ends in a slash in a zip only.
func systemEntries(_ archive: URL) throws -> [String] {
    guard try archiveFormat(of: archive) == "7z" else { return try systemZipEntries(archive) }
    // a block of properties per entry, after the dashed line that ends the archive's own
    let listing = try sevenZip(sevenZipTool(), ["l", "-slt", archive.path])
    guard let dashes = listing.range(of: "\n----------\n") else { return [] }
    return listing[dashes.upperBound...].split(separator: "\n")
        .filter { $0.hasPrefix("Path = ") }
        .map { String($0.dropFirst("Path = ".count)) }
}

func systemList(_ archive: URL) throws -> Set<String> {
    Set(try systemEntries(archive))
}

/// The format's own tool reads every entry back: `unzip -t`, `7z t`.
func systemTest(_ archive: URL) throws {
    if try archiveFormat(of: archive) == "7z" {
        try sevenZip(sevenZipTool(), ["t", archive.path])
    } else {
        try run("/usr/bin/unzip", ["-t", archive.path])
    }
}

/// Extracts everything with the format's own tool: `unzip`, `7z x`.
func systemExtract(_ archive: URL, to out: URL) throws {
    if try archiveFormat(of: archive) == "7z" {
        try sevenZip(sevenZipTool(), ["x", "-y", "-o\(out.path)", archive.path])
    } else {
        try run("/usr/bin/unzip", [archive.path, "-d", out.path])
    }
}

/// A jar's entries, with the manifest a real one carries — META-INF/MANIFEST.MF,
/// com/example/data.txt, readme.txt — as a jar, a zip by another name, or as a 7z.
private func makeJarFixture(_ kind: EditableArchive, in dir: URL) throws -> URL {
    let src = dir.appendingPathComponent("jarsrc")
    try FileManager.default.createDirectory(at: src.appendingPathComponent("META-INF"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: src.appendingPathComponent("com/example"), withIntermediateDirectories: true)
    try "Manifest-Version: 1.0\n".write(to: src.appendingPathComponent("META-INF/MANIFEST.MF"), atomically: true, encoding: .utf8)
    try "data".write(to: src.appendingPathComponent("com/example/data.txt"), atomically: true, encoding: .utf8)
    try "old".write(to: src.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
    let archive = dir.appendingPathComponent(kind == .zip ? "fixture.jar" : "fixture.7z")
    try pack(kind, ["META-INF", "com", "readme.txt"], of: src, into: archive)
    return archive
}

/// How Info-ZIP prints `name` in a listing: control characters come out in caret
/// notation, so the carriage return ending `Icon\r` is shown as the two ordinary
/// characters `^M`.
///
/// Gone through rather than around, because the independent check is worth
/// keeping. It is also a fair warning about the tool: the same `unzip` silently
/// *drops* that byte when it extracts, writing a file called `Icon`.
private func infoZipListingName(_ name: String) -> String {
    name.replacingOccurrences(of: "\r", with: "^M")
}

/// Extracts everything with our own reader.
///
/// The metadata tests need this rather than `unzip`, because putting the sidecars
/// back onto the files they describe is half of what they are asserting — `unzip`
/// leaves them lying around as literal `._` files instead.
func extractWithOurEngine(_ archive: URL, to destination: URL) async throws {
    let engine = Archive7ZipEngine()
    let loaded = try await engine.loadArchive(url: archive, passwordResolver: { _ in nil })
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    _ = try await engine.extract(
        items: Array(loaded.items.values),
        from: archive,
        to: destination,
        passwordResolver: { _ in nil }
    )
}

// MARK: - Writer-level tests (SevenZipArchive.writeArchive)

extension AllCoreTests {
    @Suite(.enabled(if: testArchivesAvailable))
    struct ZipWriteTests {

        @Test(arguments: CompressionOptions.Format.allCases)
        func createNewArchiveWithFilesAndFolder(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            // input files on disk
            let fileA = dir.appendingPathComponent("a.txt")
            try "hello a".write(to: fileA, atomically: true, encoding: .utf8)

            let dest = dir.appendingPathComponent("new.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: dest,
                items: [
                    .addFile(archivePath: "a.txt", diskPath: fileA),
                    .addDirectory(archivePath: "sub"),
                    .addData(archivePath: "sub/b.txt", data: Data("hello b".utf8)),
                ],
                options: .init(format: format)
            )

            // verify with the independent system tool
            let listed = try systemList(dest)
            #expect(listed.contains("a.txt"))
            #expect(listed.contains("sub/b.txt"))
            // integrity check
            try systemTest(dest)

            // verify contents by extracting with the system tool
            let out = dir.appendingPathComponent("out")
            try systemExtract(dest, to: out)
            #expect(try String(contentsOf: out.appendingPathComponent("a.txt"), encoding: .utf8) == "hello a")
            #expect(try String(contentsOf: out.appendingPathComponent("sub/b.txt"), encoding: .utf8) == "hello b")
        }

        @Test(arguments: EditableArchive.allCases)
        func deleteFile(from kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)

            // find the source index of folder/one.txt with our reader
            let victim = try #require(try SevenZipArchive(url: archive).entries.first { $0.path == "folder/one.txt" })

            try SevenZipArchive.writeArchive(
                source: archive,
                destination: archive,
                items: [.remove(sourceIndex: victim.index)],
                options: .init(format: kind.format)
            )

            let listed = try systemList(archive)
            #expect(!listed.contains("folder/one.txt"))
            #expect(listed.contains("folder/two.txt"))
            #expect(listed.contains("root.txt"))
            #expect(listed.contains("other/keep.txt"))
            try systemTest(archive)

            // The remaining files still extract with their original content. In
            // a solid 7z that is every one of them packed again, not copied.
            let out = dir.appendingPathComponent("out")
            try systemExtract(archive, to: out)
            for (path, content) in [("root.txt", "root"), ("folder/two.txt", "two"), ("other/keep.txt", "keep")] {
                #expect(try String(contentsOf: out.appendingPathComponent(path), encoding: .utf8) == content)
            }
        }

        @Test(arguments: EditableArchive.allCases)
        func deleteFolder(from kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)

            // remove the folder entry and everything below it
            let doomed = try SevenZipArchive(url: archive).entries.filter {
                $0.path == "folder" || $0.path.hasPrefix("folder/")
            }
            #expect(doomed.count == 3) // folder/, one.txt, two.txt

            try SevenZipArchive.writeArchive(
                source: archive,
                destination: archive,
                items: doomed.map { .remove(sourceIndex: $0.index) },
                options: .init(format: kind.format)
            )

            let listed = try systemList(archive)
            #expect(!listed.contains { $0.hasPrefix("folder") })
            #expect(listed.contains("root.txt"))
            #expect(listed.contains("other/keep.txt"))
            try systemTest(archive)
        }

        /// A moved (renamed) entry keeps its original POSIX mode: the writer
        /// recovers it from the source archive rather than storing mode 000.
        @Test(arguments: [EditableArchive.zip, .sevenZSolid])
        func moveKeepsPosixMode(in kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            // a file with a distinctive, non-default mode
            let src = dir.appendingPathComponent("src")
            try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
            let file = src.appendingPathComponent("orig.txt")
            try "hi".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: file.path)

            let archive = dir.appendingPathComponent("fixture.\(kind.format.rawValue)")
            try pack(kind, ["orig.txt"], of: src, into: archive)

            // sanity: the source entry carries 0o750
            let source = try SevenZipArchive(url: archive)
            let orig = try #require(try source.entries.first { $0.path == "orig.txt" })
            #expect(orig.posixPermissions == 0o750)

            // rename it into a new archive
            let dest = dir.appendingPathComponent("out.\(kind.format.rawValue)")
            try SevenZipArchive.writeArchive(
                source: archive,
                destination: dest,
                items: [.move(sourceIndex: orig.index, newPath: "renamed.txt")],
                options: .init(format: kind.format)
            )

            // the renamed entry must still carry 0o750, not 000
            let result = try SevenZipArchive(url: dest)
            let moved = try #require(try result.entries.first { $0.path == "renamed.txt" })
            #expect(moved.posixPermissions == 0o750)
        }

        /// Save As on a clean (unedited) archive writes a full copy to the new
        /// destination, even with no pending changes.
        @MainActor @Test(arguments: EditableArchive.allCases)
        func saveAsCopiesCleanArchive(_ kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)

            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.open(url: archive)
            try await state.openTask?.value
            #expect(!state.hasPendingChanges)   // nothing edited

            let dest = dir.appendingPathComponent("copy.\(kind.format.rawValue)")
            await state.save(to: dest)?.value

            // the copy exists and carries the same entries as the source
            let listed = try systemList(dest)
            #expect(listed.contains("root.txt"))
            #expect(listed.contains("folder/one.txt"))
            #expect(listed.contains("other/keep.txt"))
        }

        /// Collects what a write reports while it runs.
        private final class ProgressSink: @unchecked Sendable {
            var samples: [(completed: UInt64, total: UInt64)] = []
            var total: UInt64 { samples.map(\.total).max() ?? 0 }
            var completed: UInt64 { samples.map(\.completed).max() ?? 0 }
        }

        /// A few MB that are not all the same, so the writer actually spends time
        /// and 7-Zip emits progress checkpoints.
        private func bigFile(in dir: URL) throws -> URL {
            var big = Data(count: 4 * 1024 * 1024)
            for i in stride(from: 0, to: big.count, by: 977) { big[i] = UInt8(i & 0xFF) }
            let payload = dir.appendingPathComponent("big.bin")
            try big.write(to: payload)
            return payload
        }

        @Test(arguments: CompressionOptions.Format.allCases)
        func reportsProgressWhileWriting(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let payload = try bigFile(in: dir)
            let sink = ProgressSink()

            let dest = dir.appendingPathComponent("prog.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: dest,
                items: [.addFile(archivePath: "big.bin", diskPath: payload)],
                options: .init(format: format, level: 1),
                progress: { completed, total in
                    sink.samples.append((completed, total))
                    return true
                }
            )

            // callback fired, total was known, and completion reached it
            #expect(!sink.samples.isEmpty, "no progress callbacks")
            #expect(sink.total > 0, "total bytes never reported")
            #expect(sink.completed == sink.total, "did not reach 100% (\(sink.completed)/\(sink.total))")
            try systemTest(dest)
        }

        /// A removal from a solid 7z is the one save that takes its time: what is
        /// left of the block is decompressed and packed again. The progress counts
        /// that work, so the window's bar moves while it runs.
        @Test func reportsProgressWhileARemovalPacksASolidBlockAgain() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let payload = try bigFile(in: dir)
            let size = UInt64(try Data(contentsOf: payload).count)
            let archive = dir.appendingPathComponent("solid.7z")
            try SevenZipArchive.writeArchive(
                destination: archive,
                items: [.addFile(archivePath: "big.bin", diskPath: payload),
                        .addData(archivePath: "small.txt", data: Data("small".utf8))],
                options: .init(format: .sevenZ, level: 1, solidMode: true)
            )
            let small = try #require(try SevenZipArchive(url: archive).entries.first { $0.path == "small.txt" })
            let sink = ProgressSink()

            try SevenZipArchive.writeArchive(
                source: archive,
                destination: archive,
                items: [.remove(sourceIndex: small.index)],
                options: .init(format: .sevenZ, level: 1),
                progress: { completed, total in
                    sink.samples.append((completed, total))
                    return true
                }
            )

            #expect(sink.total >= size, "the total leaves out the file packed again (\(sink.total) of \(size))")
            #expect(sink.completed == sink.total, "did not reach 100% (\(sink.completed)/\(sink.total))")
            #expect(try systemEntries(archive) == ["big.bin"])
            try systemTest(archive)
        }

        /// The same removal, stopped on the way: the writer says it was cancelled
        /// and not that it failed, and the archive is as it was. What is packed
        /// again goes to another file, which takes the archive's place only once
        /// it is whole.
        @Test func aRemovalStoppedWhileItPacksASolidBlockAgainLeavesTheArchiveAsItWas() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let payload = try bigFile(in: dir)
            let archive = dir.appendingPathComponent("solid.7z")
            try SevenZipArchive.writeArchive(
                destination: archive,
                items: [.addFile(archivePath: "big.bin", diskPath: payload),
                        .addData(archivePath: "small.txt", data: Data("small".utf8))],
                options: .init(format: .sevenZ, level: 1, solidMode: true)
            )
            let small = try #require(try SevenZipArchive(url: archive).entries.first { $0.path == "small.txt" })
            let before = try Data(contentsOf: archive)

            do {
                try SevenZipArchive.writeArchive(
                    source: archive,
                    destination: archive,
                    items: [.remove(sourceIndex: small.index)],
                    options: .init(format: .sevenZ, level: 1),
                    progress: { _, _ in false }
                )
                Issue.record("the removal ran to its end")
            } catch SevenZipError.cancelled {
                // stopped, as asked
            }

            #expect(try Data(contentsOf: archive) == before, "a cancelled save changed the archive")
            #expect(try systemEntries(archive).sorted() == ["big.bin", "small.txt"])
            try systemTest(archive)
        }

        @Test(arguments: EditableArchive.allCases)
        func addFile(to kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)

            try SevenZipArchive.writeArchive(
                source: archive,
                destination: archive,
                items: [.addData(archivePath: "added.txt", data: Data("added".utf8))],
                options: .init(format: kind.format)
            )

            let listed = try systemList(archive)
            #expect(listed.contains("added.txt"))
            #expect(listed.contains("root.txt"))
            try systemTest(archive)
        }

        /// What format a source is in the writer asks 7-Zip, which opened it. The
        /// answer is the name of the handler that read the archive — the name the
        /// writer's own formats go by — and it follows what the file is, not what
        /// it is called.
        @Test(arguments: EditableArchive.allCases)
        func anArchiveSaysWhatSevenZipOpenedItAs(_ kind: EditableArchive) throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)
            #expect(try SevenZipArchive(url: archive).formatName == kind.format.rawValue)

            // under the other format's name
            let renamed = dir.appendingPathComponent("renamed.\(kind == .zip ? "7z" : "zip")")
            try FileManager.default.copyItem(at: archive, to: renamed)
            #expect(try SevenZipArchive(url: renamed).formatName == kind.format.rawValue)
        }

        /// A set of volumes is the archive they make up, whose entries are the ones
        /// listed — not `Split`, which is how 7-Zip reads the set. And a format the
        /// writer does not write keeps 7-Zip's name for it, which is none of the
        /// writer's.
        @Test func aSetOfVolumesAndAFormatNotWrittenSayWhatTheyAre() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try SevenZipArchive.writeArchive(
                destination: dir.appendingPathComponent("set.7z"),
                items: [.addData(archivePath: "noise.bin", data: noise(bytes: 200_000))],
                options: .init(format: .sevenZ, volumeSize: 64 << 10))
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("set.7z.004").path))
            #expect(try SevenZipArchive(url: dir.appendingPathComponent("set.7z.001")).formatName == "7z")

            let rar = try copyOfFixture("defaultArchives", "defaultArchive.rar", in: dir)
            let name = try #require(try SevenZipArchive(url: rar).formatName)
            #expect(CompressionOptions.Format(rawValue: name) == nil, "a rar is taken for \(name)")
        }
    }

    // MARK: - State-level tests (create / delete via ArchiveState)

    @Suite(.enabled(if: testArchivesAvailable))
    @MainActor struct ZipStateEditTests {

        private func makeState() -> ArchiveState {
            ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
        }

        /// Finds the loaded entry with the given in-archive path.
        private func item(_ path: String, in state: ArchiveState) -> ArchiveItem? {
            state.entries.values.first { $0.virtualPath == path }
        }

        @Test(arguments: CompressionOptions.Format.allCases)
        func createNewArchiveViaState(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            // files on disk to pack: a.txt + folder with a nested file
            let fileA = dir.appendingPathComponent("a.txt")
            try "hello a".write(to: fileA, atomically: true, encoding: .utf8)
            let folder = dir.appendingPathComponent("stuff")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "nested".write(to: folder.appendingPathComponent("inner.txt"), atomically: true, encoding: .utf8)

            let state = makeState()
            state.create()
            #expect(state.canBeEdited)
            #expect(await state.add(url: fileA).value)
            #expect(await state.add(url: folder).value)
            #expect(state.hasPendingChanges)

            let dest = dir.appendingPathComponent("created.\(format.rawValue)")
            let saveTask = try #require(state.save(to: dest))
            await saveTask.value

            // the file exists, is a valid archive of the format, and holds all added items
            #expect(try archiveFormat(of: dest) == format.rawValue)
            let listed = try systemList(dest)
            #expect(listed.contains("a.txt"))
            #expect(listed.contains("stuff/inner.txt"))
            try systemTest(dest)

            // the state reloaded the archive from disk
            #expect(state.url == dest)
            #expect(!state.hasPendingChanges)
            #expect(state.entries.values.contains { $0.name == "a.txt" })
            // and what it wrote it can go on changing
            #expect(state.canBeEdited)
        }

        /// A save that is given no options writes the format of the name it is
        /// given, and which names are which format's is the catalog's to say:
        /// every extension it lists for a format the writer writes — `jar`, `apk`
        /// and `cbz` for zip — comes out in that format.
        @Test(arguments: CompressionOptions.Format.allCases)
        func aSaveWithoutOptionsWritesTheFormatTheCatalogHasItsNameUnder(
            _ format: CompressionOptions.Format
        ) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("a.txt")
            try "hello a".write(to: file, atomically: true, encoding: .utf8)
            let extensions = try #require(ArchiveTypeCatalog().type(writtenAs: format)).extensions
            #expect(extensions.contains(format.rawValue))

            for ext in extensions {
                let state = makeState()
                state.create()
                #expect(await state.add(url: file).value)
                let dest = dir.appendingPathComponent("named.\(ext)")
                await state.save(to: dest)?.value
                #expect(state.saveError == nil, "\(ext): \(state.saveError ?? "")")
                let written = try archiveFormat(of: dest)
                #expect(written == format.rawValue, "named.\(ext) was written as \(written)")
            }
        }

        /// A new archive is of one format until a save picks another: the window
        /// calls it that, and a save under a name that says nothing writes it.
        @Test func aNewArchiveIsOfTheFormatNewArchivesStartIn() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let file = dir.appendingPathComponent("a.txt")
            try "hello a".write(to: file, atomically: true, encoding: .utf8)
            let start = CompressionOptions.Format.newArchive

            let state = makeState()
            state.create()
            #expect(state.type?.id == start.typeId)
            #expect(await state.add(url: file).value)
            let dest = dir.appendingPathComponent("no extension")
            await state.save(to: dest)?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(try archiveFormat(of: dest) == start.rawValue)
        }

        @Test(arguments: EditableArchive.allCases)
        func deleteFileViaState(from kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)

            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value
            #expect(state.canBeEdited)

            let victim = try #require(item("folder/one.txt", in: state))
            state.remove(items: [victim])
            #expect(state.hasPendingChanges)

            let saveTask = try #require(state.save())
            await saveTask.value

            // gone from the file (independent verification) and from the state
            let listed = try systemList(archive)
            #expect(!listed.contains("folder/one.txt"))
            #expect(listed.contains("folder/two.txt"))
            try systemTest(archive)
            #expect(item("folder/one.txt", in: state) == nil)
            #expect(item("folder/two.txt", in: state) != nil)

            // The reopen after saving must not leave the previous load's
            // entries behind: the reloaded count matches a fresh open.
            let fresh = makeState()
            fresh.open(url: archive)
            try await fresh.openTask?.value
            #expect(state.itemCount == fresh.itemCount,
                    "stale entries after save-reload: \(state.itemCount) vs \(fresh.itemCount)")
        }

        @Test(arguments: EditableArchive.allCases)
        func deleteFolderViaState(from kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)

            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value

            let folder = try #require(item("folder", in: state))
            state.remove(items: [folder])
            let saveTask = try #require(state.save())
            await saveTask.value

            let listed = try systemList(archive)
            #expect(!listed.contains { $0.hasPrefix("folder") })
            #expect(listed.contains("root.txt"))
            #expect(listed.contains("other/keep.txt"))
            try systemTest(archive)
        }

        /// What can write to an archive while a window has it open.
        enum OutsideWrite: CaseIterable, Sendable {
            /// Another window holding the same archive saves it.
            case anotherWindowSaves
            /// A Save As in another window writes a new archive over it.
            case saveAsOverIt
            /// Another app changes it.
            case anotherApp
        }

        /// A pending removal names entries by their position in the file as the
        /// window read it. Once something else has written to the file, those
        /// positions hold other entries: Save and Save As are refused and say to
        /// open the archive again, and the file stays as the other write left it
        /// (issue #256). The window's own save is no such write.
        @Test(arguments: EditableArchive.allCases, OutsideWrite.allCases)
        func aSaveIsRefusedOnceTheFileChangedSinceItWasOpened(
            _ kind: EditableArchive, _ write: OutsideWrite
        ) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)
            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value

            // two saves in a row: the first does not make the second stale
            for name in ["a.txt", "b.txt"] {
                let file = dir.appendingPathComponent(name)
                try name.write(to: file, atomically: true, encoding: .utf8)
                #expect(await state.add(url: file).value)
                await state.save()?.value
                #expect(state.saveError == nil, "\(state.saveError ?? "")")
            }

            switch write {
            case .anotherWindowSaves:
                let other = makeState()
                other.open(url: archive)
                try await other.openTask?.value
                other.remove(items: [try #require(item("root.txt", in: other))])
                await other.save()?.value
            case .saveAsOverIt:
                let other = makeState()
                other.create()
                #expect(await other.add(url: dir.appendingPathComponent("src/other")).value)
                await other.save(to: archive)?.value
            case .anotherApp:
                if kind == .zip {
                    try run("/usr/bin/zip", ["-d", archive.path, "root.txt"])
                } else {
                    try sevenZip(sevenZipTool(), ["d", archive.path, "root.txt"])
                }
            }
            let written = try systemEntries(archive)
            #expect(!written.contains("root.txt"), "the other write did not happen: \(written)")

            // second in the file, after root.txt — in the changed file its
            // positions hold other entries
            state.remove(items: [try #require(item("folder", in: state))])
            await state.save()?.value
            #expect(state.saveError?.contains("open the archive again") == true, "\(state.saveError ?? "saved")")
            state.clearSaveError()
            let copy = dir.appendingPathComponent("copy.\(kind.format.rawValue)")
            await state.save(to: copy)?.value
            #expect(state.saveError?.contains("open the archive again") == true, "Save As: \(state.saveError ?? "saved")")
            #expect(!FileManager.default.fileExists(atPath: copy.path))
            #expect(try systemEntries(archive) == written, "wrote over the change")
            #expect(state.hasPendingChanges)
        }

        @Test(arguments: CompressionOptions.Format.allCases)
        func mutationsRefusedWhileSaving(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let fileA = dir.appendingPathComponent("a.txt")
            try "a".write(to: fileA, atomically: true, encoding: .utf8)
            let extra = dir.appendingPathComponent("extra.txt")
            try "extra".write(to: extra, atomically: true, encoding: .utf8)

            let state = makeState()
            state.create()
            #expect(await state.add(url: fileA).value)
            let pendingBefore = state.diff.count

            // save() flips isSaving synchronously before handing back its Task,
            // so the window between here and awaiting is a real "saving" state.
            let dest = dir.appendingPathComponent("out.\(format.rawValue)")
            let saveTask = try #require(state.save(to: dest))
            #expect(state.isSaving)

            // every mutating entry point must refuse while a save is running
            #expect(await !state.add(url: extra).value)
            #expect(state.diff.count == pendingBefore, "add slipped in during save")

            if let victim = state.entries.values.first(where: { $0.name == "a.txt" }) {
                state.remove(items: [victim])
            }
            #expect(state.diff.count == pendingBefore, "delete slipped in during save")

            #expect(state.save(to: dest) == nil, "re-entrant save was allowed")

            await saveTask.value
            #expect(!state.isSaving)

            // the archive holds exactly what was pending when the save started
            let listed = try systemList(dest)
            #expect(listed == ["a.txt"], "unexpected contents: \(listed)")
        }

        @Test(arguments: EditableArchive.allCases)
        func removePendingAdditionBeforeSave(in kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)
            let extra = dir.appendingPathComponent("extra.txt")
            try "extra".write(to: extra, atomically: true, encoding: .utf8)

            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value

            // add a file, then remove it again before saving — no net change
            #expect(await state.add(url: extra).value)
            let pending = try #require(item("extra.txt", in: state))
            state.remove(items: [pending])
            #expect(!state.hasPendingChanges)
        }

        /// Adding a file the archive already holds under that name replaces it.
        /// Issue #199: the old entry was kept, so the jar came out with two
        /// entries for one path and the replacement did not take.
        @Test(arguments: EditableArchive.allCases)
        func addingOverAnExistingFileReplacesIt(in kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeJarFixture(kind, in: dir)

            // the replacement, same name, elsewhere on disk
            let newDir = dir.appendingPathComponent("new")
            try FileManager.default.createDirectory(at: newDir, withIntermediateDirectories: true)
            let replacement = newDir.appendingPathComponent("readme.txt")
            try "new".write(to: replacement, atomically: true, encoding: .utf8)

            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value
            #expect(state.canBeEdited)

            #expect(await state.add(url: replacement).value)
            let saveTask = try #require(state.save())
            await saveTask.value
            #expect(state.error == nil)

            let listed = try systemEntries(archive)
            #expect(listed.filter { $0 == "readme.txt" }.count == 1,
                    "duplicate entry after replace: \(listed)")
            #expect(listed.contains("com/example/data.txt"))
            #expect(listed.contains("META-INF/MANIFEST.MF"))
            try systemTest(archive)

            // the entry that survived is the new one
            let out = dir.appendingPathComponent("out")
            try systemExtract(archive, to: out)
            #expect(try String(contentsOf: out.appendingPathComponent("readme.txt"), encoding: .utf8) == "new")

            // and the archive shows one row for it, not two
            #expect(state.entries.values.filter { $0.name == "readme.txt" }.count == 1)
        }

        /// Adding a folder that is already in the archive merges into it:
        /// colliding files are replaced, the rest of the folder survives.
        @Test(arguments: EditableArchive.allCases)
        func addingOverAnExistingFolderMergesIntoIt(in kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try makeSystemFixture(kind, in: dir)   // folder/one.txt, folder/two.txt

            // a folder of the same name on disk: one.txt replaced, three.txt new
            let newFolder = dir.appendingPathComponent("new/folder")
            try FileManager.default.createDirectory(at: newFolder, withIntermediateDirectories: true)
            try "one v2".write(to: newFolder.appendingPathComponent("one.txt"), atomically: true, encoding: .utf8)
            try "three".write(to: newFolder.appendingPathComponent("three.txt"), atomically: true, encoding: .utf8)

            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value

            #expect(await state.add(url: newFolder).value)
            let saveTask = try #require(state.save())
            await saveTask.value
            #expect(state.error == nil)

            let listed = try systemEntries(archive)
            #expect(listed.filter { $0 == "folder/one.txt" }.count == 1,
                    "duplicate entry after replace: \(listed)")
            #expect(listed.filter { $0 == "folder/" || $0 == "folder" }.count == 1,
                    "duplicate folder entry: \(listed)")
            #expect(listed.contains("folder/two.txt"))   // untouched sibling survives
            #expect(listed.contains("folder/three.txt")) // new file arrived
            #expect(listed.contains("root.txt"))
            try systemTest(archive)

            let out = dir.appendingPathComponent("out")
            try systemExtract(archive, to: out)
            #expect(try String(contentsOf: out.appendingPathComponent("folder/one.txt"), encoding: .utf8) == "one v2")
            #expect(try String(contentsOf: out.appendingPathComponent("folder/two.txt"), encoding: .utf8) == "two")
        }

        /// #251 G8. A zip written without folder entries (`zip -D`, as several
        /// download sites serve them) still lists its folders. A file added
        /// inside one is saved in that folder, not at the top level.
        @Test func addingInsideAFolderWithoutAnEntrySavesItThere() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("source")
            try FileManager.default.createDirectory(
                at: source.appendingPathComponent("folder"), withIntermediateDirectories: true)
            try "one".write(to: source.appendingPathComponent("folder/one.txt"), atomically: true, encoding: .utf8)
            let archive = dir.appendingPathComponent("noFolderEntries.zip")
            try run("/usr/bin/zip", ["-D", "-r", archive.path, "folder"], cwd: source)
            #expect(try systemEntries(archive) == ["folder/one.txt"])
            let added = dir.appendingPathComponent("added.txt")
            try "added".write(to: added, atomically: true, encoding: .utf8)

            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value
            let folder = try #require(state.childItems?.first { $0.name == "folder" })
            try await state.openAsync(item: folder)

            #expect(await state.add(url: added).value)
            let saveTask = try #require(state.save())
            await saveTask.value
            #expect(state.error == nil)

            #expect(try systemEntries(archive).sorted() == ["folder/added.txt", "folder/one.txt"])
            try systemTest(archive)
        }

        // MARK: - 7z archives made elsewhere

        /// `appbundle.7z` packs an executable and a symbolic link into one solid
        /// block, and keeps the mode of each the 7z way: in the high bits of the
        /// attribute word (#243). An edit costs neither — whether it only adds a
        /// file, which copies the block, or removes one of the two, which makes
        /// 7-Zip pack the other again.
        @Test(arguments: [nil, "payload/Contents/MacOS/link", "payload/Contents/MacOS/bin"] as [String?])
        func anEdited7zKeepsModesAndLinks(removing victim: String?) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let fm = FileManager.default
            let archive = try copyOfFixture("sevenzip", "appbundle.7z", in: dir)
            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value

            if let victim {
                state.remove(items: [try #require(item(victim, in: state))])
            }
            let added = dir.appendingPathComponent("added.txt")
            try "added".write(to: added, atomically: true, encoding: .utf8)
            #expect(await state.add(url: added).value)
            await state.save()?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            try systemTest(archive)

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(archive, to: out)
            let bin = out.appendingPathComponent("payload/Contents/MacOS/bin")
            let link = out.appendingPathComponent("payload/Contents/MacOS/link")
            if victim?.hasSuffix("/bin") == true {
                #expect((try? fm.attributesOfItem(atPath: bin.path)) == nil, "bin was removed")
            } else {
                let mode = try fm.attributesOfItem(atPath: bin.path)[.posixPermissions] as? Int
                #expect(mode == 0o755, "the execute bit must survive, got \(String(mode ?? 0, radix: 8))")
            }
            if victim?.hasSuffix("/link") == true {
                #expect((try? fm.attributesOfItem(atPath: link.path)) == nil, "link was removed")
            } else {
                #expect(try fm.destinationOfSymbolicLink(atPath: link.path) == "bin", "link must stay a link")
            }
            #expect(try String(contentsOf: out.appendingPathComponent("added.txt"), encoding: .utf8) == "added")
        }

        /// `defaultArchive.7z` was made by 7-Zip on Windows: one solid block, no
        /// Unix modes. Removing its smallest file makes 7-Zip pack the others
        /// again — 52 KB of zip among them, where a stream cut short shows — and
        /// they come out byte for byte as they went in.
        @Test func whatAnEdited7zKeepsComesOutAsItWentIn() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try copyOfFixture("defaultArchives", "defaultArchive.7z", in: dir)
            let before = dir.appendingPathComponent("before")
            try systemExtract(archive, to: before)

            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value
            state.remove(items: [try #require(item("hello world.txt", in: state))])
            await state.save()?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            try systemTest(archive)

            let after = dir.appendingPathComponent("after")
            try systemExtract(archive, to: after)
            #expect(!FileManager.default.fileExists(atPath: after.appendingPathComponent("hello world.txt").path))
            for path in ["folder/NestedArchive.zip", "folder/README.md"] {
                #expect(try Data(contentsOf: after.appendingPathComponent(path))
                        == Data(contentsOf: before.appendingPathComponent(path)), "\(path) came out changed")
            }
        }

        // MARK: - The engine that read the archive

        /// A window with its Settings: the engine picked for a format — by its id
        /// in the catalog — which can change while the window is open.
        private func stateWithSettings(
            _ engine: ArchiveEngineType, for format: String
        ) -> (ArchiveEngineConfigStore, ArchiveState) {
            let catalog = ArchiveTypeCatalog()
            let store = ArchiveEngineConfigStore(catalog: catalog, defaults: isolatedDefaults())
            store.isAutomatic = false
            store.setSelectedEngine(engine, for: format)
            let state = ArchiveState(catalog: catalog, engineSelector: ArchiveEngineSelector(catalog: catalog, configStore: store))
            state.folderAccessProvider = { _ in true }
            return (store, state)
        }

        /// `helper` as 7-Zip finds it by its own path.
        private func helperContents(in url: URL, dir: URL) throws -> Data {
            let archive = try SevenZipArchive(url: url)
            let entry = try #require(try archive.entries.first { $0.path == "payload/Contents/MacOS/helper" })
            let out = dir.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            return try Data(contentsOf: #require(try archive.extract(index: entry.index, to: out)[entry.index]))
        }

        /// Only an engine that writes a format can change an archive it opened,
        /// and for zip and 7z that is 7-Zip. XAD numbers entries its own way — it
        /// folds Mac metadata sidecars into the files they describe — and a delete
        /// made through its listing handed those numbers to 7-Zip's writer:
        /// deleting `helper` removed the sidecar of `icon.png`. An archive XAD
        /// opened is read-only.
        @Test(arguments: CompressionOptions.Format.allCases)
        func anArchiveXADOpenedCannotBeChanged(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (_, state) = stateWithSettings(.xad, for: format.typeId)
            state.open(url: try appleDoubleFixture(format, in: dir))
            try await state.openTask?.value
            #expect(state.activeEngine == .xad)
            #expect(!state.canBeEdited)

            state.remove(items: [try #require(item("payload/Contents/MacOS/helper", in: state))])
            #expect(!state.hasPendingChanges)
        }

        /// The archive a save reloads is still the one the window opened: it keeps
        /// its engine, and a switch to XAD in Settings meanwhile does not turn it
        /// read-only once it is saved.
        @Test(arguments: EditableArchive.allCases)
        func aSaveKeepsTheEngineThatOpenedTheArchive(_ kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (settings, state) = stateWithSettings(.`7zip`, for: kind.format.typeId)
            state.open(url: try makeSystemFixture(kind, in: dir))
            try await state.openTask?.value

            settings.setSelectedEngine(.xad, for: kind.format.typeId)
            state.remove(items: [try #require(item("folder/one.txt", in: state))])
            await state.save()?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(item("folder/one.txt", in: state) == nil)
            #expect(state.activeEngine == .`7zip`)
            #expect(state.canBeEdited)
        }

        /// A window holds one archive's editing at a time: opening one that cannot
        /// be edited — a rar, which nothing here writes — does not carry over the
        /// editing of the one before.
        @Test(arguments: EditableArchive.allCases)
        func editingEndsWithTheArchiveItBelongsTo(_ kind: EditableArchive) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = makeState()
            state.open(url: try makeSystemFixture(kind, in: dir))
            try await state.openTask?.value
            #expect(state.canBeEdited)

            state.open(url: try copyOfFixture("defaultArchives", "defaultArchive.rar", in: dir))
            try await state.openTask?.value
            #expect(state.type?.id == "rar", "\(state.error ?? "not opened as a rar")")
            #expect(!state.canBeEdited)
        }

        /// An outer archive of `a.txt`, `b.txt` and `inner.<format>`, which holds
        /// `x.txt` and `y.txt`, each written by 7-Zip in the format given.
        private func makeNested(outer outerFormat: CompressionOptions.Format, inner innerFormat: CompressionOptions.Format,
                                in dir: URL) throws -> (outer: URL, inner: URL) {
            let inner = dir.appendingPathComponent("inner.\(innerFormat.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: inner,
                items: [.addData(archivePath: "x.txt", data: Data("x".utf8)),
                        .addData(archivePath: "y.txt", data: Data("y".utf8))],
                options: .init(format: innerFormat))
            let outer = dir.appendingPathComponent("outer.\(outerFormat.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: outer,
                items: [.addData(archivePath: "a.txt", data: Data("a".utf8)),
                        .addData(archivePath: "b.txt", data: Data("b".utf8)),
                        .addFile(archivePath: inner.lastPathComponent, diskPath: inner)],
                options: .init(format: outerFormat))
            return (outer, inner)
        }

        /// #251 G5. An archive opened inside the archive is changed like a
        /// folder: a file deleted in it and one added to it are written into it
        /// on Save, and it takes the place of its entry in the outer archive. The
        /// outer archive's own entries stay: once, deleting `x.txt` inside
        /// deleted the outer `a.txt`, since both were entry 0. Whichever of the
        /// two is a zip and whichever a 7z.
        @Test(arguments: CompressionOptions.Format.allCases, CompressionOptions.Format.allCases)
        func anArchiveOpenedInsideIsChangedAndWrittenBack(
            outer outerFormat: CompressionOptions.Format, inner innerFormat: CompressionOptions.Format
        ) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (outer, inner) = try makeNested(outer: outerFormat, inner: innerFormat, in: dir)
            let added = dir.appendingPathComponent("added.txt")
            try Data("added".utf8).write(to: added)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let innerRow = try #require(item(inner.lastPathComponent, in: state))
            try await state.openAsync(item: innerRow)

            let x = try #require(state.entries.values.first { $0.name == "x.txt" })
            #expect(state.canRemove([x]))
            state.remove(items: [x])
            #expect(state.canAddHere)
            #expect(await state.add(url: added).value)
            #expect(state.hasPendingChanges)
            #expect(state.diff.isEmpty, "a change inside went to the outer archive")

            await state.save()?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(try systemEntries(outer).sorted() == ["a.txt", "b.txt", inner.lastPathComponent])
            let out = dir.appendingPathComponent("out")
            try systemExtract(outer, to: out)
            #expect(try systemEntries(out.appendingPathComponent(inner.lastPathComponent)).sorted() == ["added.txt", "y.txt"])
            #expect(try String(contentsOf: out.appendingPathComponent("a.txt"), encoding: .utf8) == "a")
            #expect(!state.hasPendingChanges)
        }

        /// #251 G5. The row of an archive inside is the outer archive's entry:
        /// deleted, it goes on Save, and what was pending inside it goes with it.
        @Test func deletingAnArchiveInsideDropsWhatWasPendingInIt() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (outer, inner) = try makeNested(outer: .zip, inner: .zip, in: dir)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let innerRow = try #require(item(inner.lastPathComponent, in: state))
            try await state.openAsync(item: innerRow)
            state.remove(items: [try #require(state.entries.values.first { $0.name == "x.txt" })])
            #expect(!state.nestedDiffs.isEmpty)

            state.openParent()
            #expect(state.canRemove([innerRow]))
            state.remove(items: [innerRow])
            #expect(state.nestedDiffs.isEmpty, "the changes inside a deleted archive are still pending")

            await state.save()?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(try systemEntries(outer).sorted() == ["a.txt", "b.txt"])
        }

        /// #251 G5. Inside an archive that can't be written, as a rar, nothing
        /// can be added or deleted: the rar couldn't take a change back. Its row
        /// is the outer zip's, and can go.
        @Test func insideAnArchiveThatCantBeWrittenNothingChanges() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let outer = try copyOfFixture("nested", "rarInZip.zip", in: dir)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let innerRow = try #require(state.childItems?.first { $0.name == "inner.rar" })
            try await state.openAsync(item: innerRow)
            let inside = try #require(state.childItems?.first)

            #expect(!state.canRemove([inside]))
            #expect(!state.canAddHere)
            state.openParent()
            #expect(state.canRemove([innerRow]))
        }

        /// #251 G5. An archive inside with a password of its own is written
        /// back with it: the save asks nobody again, and it still lists only
        /// with that password.
        @Test func anArchiveInsideIsWrittenBackWithItsOwnPassword() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("source")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            let locked = try copyOfFixture("password", "7z_encrypted_header.7z", in: source)
            let outer = dir.appendingPathComponent("outer.zip")
            try SevenZipArchive.writeArchive(
                destination: outer,
                items: [.addData(archivePath: "a.txt", data: Data("a".utf8)),
                        .addFile(archivePath: locked.lastPathComponent, diskPath: locked)],
                options: .init(format: .zip))
            let added = dir.appendingPathComponent("added.txt")
            try Data("added".utf8).write(to: added)
            let state = makeState()
            let prompts = Prompts()
            state.passwordProvider = { _ in await prompts.answer("password") }
            state.open(url: outer)
            try await state.openTask?.value
            let row = try #require(item(locked.lastPathComponent, in: state))
            try await state.openAsync(item: row)
            #expect(await prompts.count == 1)
            #expect(await state.add(url: added).value)

            await state.save()?.value

            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(await prompts.count == 1, "the save asked for the password again")
            // open again with the password it had, the window inside it
            #expect(state.selectedItem?.name == locked.lastPathComponent, "the window left the archive inside")
            #expect(state.childItems?.contains { $0.name == "added.txt" } == true, "\(state.childItems?.map(\.name) ?? [])")
            let out = dir.appendingPathComponent("out")
            try systemExtract(outer, to: out)
            let written = out.appendingPathComponent(locked.lastPathComponent)
            let withPassword = makeState()
            withPassword.passwordProvider = { _ in "password" }
            withPassword.open(url: written)
            try await withPassword.openTask?.value
            #expect(withPassword.childItems?.contains { $0.name == "added.txt" } == true,
                    "\(withPassword.childItems?.map(\.name) ?? [])")
            let without = makeState()
            without.passwordProvider = { _ in nil }
            without.open(url: written)
            try? await without.openTask?.value
            #expect(without.childItems?.contains { $0.name == "added.txt" } != true, "it lists without its password")
        }

        /// #251 G5. A save whose write-back of an archive inside fails leaves
        /// the outer archive as it was, and keeps what is pending.
        @Test func aFailedWriteBackLeavesTheOuterArchiveAsItWas() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (outer, inner) = try makeNested(outer: .zip, inner: .zip, in: dir)
            let added = dir.appendingPathComponent("added.txt")
            try Data("added".utf8).write(to: added)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let innerRow = try #require(item(inner.lastPathComponent, in: state))
            try await state.openAsync(item: innerRow)
            #expect(await state.add(url: added).value)
            let before = try Data(contentsOf: outer)
            // the copy of the archive inside that the write-back reads is gone
            try FileManager.default.removeItem(at: try #require(innerRow.url))

            await state.save()?.value

            #expect(state.saveError != nil, "the save went through without the archive inside")
            #expect(try Data(contentsOf: outer) == before, "the outer archive changed")
            #expect(state.hasPendingChanges, "what was pending is gone")
        }

        /// #251 G5. An archive inside that was changed, then replaced by a file
        /// of its name added beside it, takes its changes with it. They stayed
        /// pending, and every save looked for the archive in vain and refused.
        @Test func replacingAChangedArchiveInsideSavesTheReplacement() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (outer, inner) = try makeNested(outer: .zip, inner: .zip, in: dir)
            let replacement = dir.appendingPathComponent("new").appendingPathComponent(inner.lastPathComponent)
            try FileManager.default.createDirectory(at: replacement.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("replaced".utf8).write(to: replacement)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            let innerRow = try #require(item(inner.lastPathComponent, in: state))
            try await state.openAsync(item: innerRow)
            state.remove(items: [try #require(state.entries.values.first { $0.name == "x.txt" })])
            #expect(!state.nestedDiffs.isEmpty)
            state.openParent()

            #expect(await state.add(url: replacement).value)
            #expect(state.nestedDiffs.isEmpty, "the changes of the archive replaced are still pending")
            await state.save()?.value

            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            let out = dir.appendingPathComponent("out")
            try systemExtract(outer, to: out)
            #expect(try String(contentsOf: out.appendingPathComponent(inner.lastPathComponent), encoding: .utf8) == "replaced")
        }

        /// `outer.zip` of `top.txt`, `inner.zip` (`docs/a.txt`, `docs/b.txt`)
        /// and `docs/deep.zip` (`d.txt`).
        private func makeTwoInside(in dir: URL) throws -> URL {
            let inner = dir.appendingPathComponent("inner.zip")
            try SevenZipArchive.writeArchive(
                destination: inner,
                items: [.addData(archivePath: "docs/a.txt", data: Data("a".utf8)),
                        .addData(archivePath: "docs/b.txt", data: Data("b".utf8))],
                options: .init(format: .zip))
            let deep = dir.appendingPathComponent("deep.zip")
            try SevenZipArchive.writeArchive(
                destination: deep,
                items: [.addData(archivePath: "d.txt", data: Data("d".utf8))],
                options: .init(format: .zip))
            let outer = dir.appendingPathComponent("outer.zip")
            try SevenZipArchive.writeArchive(
                destination: outer,
                items: [.addData(archivePath: "top.txt", data: Data("top".utf8)),
                        .addFile(archivePath: "inner.zip", diskPath: inner),
                        .addFile(archivePath: "docs/deep.zip", diskPath: deep)],
                options: .init(format: .zip))
            return outer
        }

        /// #251 G5. The copies a save writes the archives inside to are gone
        /// once it is over, gone through or failed, though one of them was
        /// written before another failed. They stayed until the window closed,
        /// a new set each try.
        @Test func aSaveLeavesNoCopiesOfTheArchivesInsideBehind() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let outer = try makeTwoInside(in: dir)
            let added = dir.appendingPathComponent("added.txt")
            try Data("added".utf8).write(to: added)
            let scratch = dir.appendingPathComponent("scratch")
            let state = makeState()
            state.scratchDirectory = scratch
            state.open(url: outer)
            try await state.openTask?.value
            let inner = try #require(item("inner.zip", in: state))
            let deep = try #require(item("docs/deep.zip", in: state))
            try await state.openInPlace(item: inner)
            try await state.openInPlace(item: deep)
            let left = { (try? FileManager.default.contentsOfDirectory(atPath: scratch.path)) ?? [] }

            #expect(await state.add(urls: [added], into: deep).value)
            await state.save()?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(left().isEmpty, "a save that went through left \(left())")

            // the deeper one written first, then the other fails
            let deepAgain = try #require(item("docs/deep.zip", in: state))
            let innerAgain = try #require(item("inner.zip", in: state))
            #expect(deepAgain.children != nil && innerAgain.children != nil, "the archives inside closed")
            #expect(await state.add(urls: [added], into: deepAgain).value)
            #expect(await state.add(urls: [added], into: innerAgain).value)
            try FileManager.default.removeItem(at: try #require(innerAgain.url))
            await state.save()?.value
            #expect(state.saveError != nil, "the save went through without the archive inside")
            #expect(state.hasPendingChanges, "what was pending is gone")
            #expect(left().isEmpty, "a save that failed left \(left())")
        }

        /// #251 G7. A save made inside an archive inside keeps the window in
        /// the folder it shows there, and the selection: the archive inside
        /// opens again, which the save's reading anew had closed. The window
        /// went back to the top level.
        @Test func aSaveInsideAnArchiveInsideKeepsTheFolderAndTheSelection() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let outer = try makeTwoInside(in: dir)
            let added = dir.appendingPathComponent("added.txt")
            try Data("added".utf8).write(to: added)
            let state = makeState()
            state.open(url: outer)
            try await state.openTask?.value
            try await state.openAsync(item: try #require(item("inner.zip", in: state)))
            try await state.openAsync(item: try #require(state.childItems?.first { $0.name == "docs" }))
            state.select([try #require(state.childItems?.first { $0.name == "a.txt" })])
            #expect(await state.add(url: added).value)

            await state.save()?.value

            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(state.selectedItem.flatMap(state.namesFromTop(of:)) == ["inner.zip", "docs"], "the window left the folder")
            #expect(state.selectedItems.compactMap(state.namesFromTop(of:)) == [["inner.zip", "docs", "a.txt"]])
            #expect(state.childItems?.map(\.name).sorted() == ["a.txt", "added.txt", "b.txt"])
        }

        /// #251 G2. A drop outside the list's rows, on the header or the
        /// scroller, goes where the list's empty space sends it: into the
        /// folder shown, refused where that can't change. Inside a rar it went
        /// to an add that came to nothing, without a word.
        @Test func aDropOutsideTheRowsGoesWhereTheEmptySpaceSendsIt() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let empty = makeState()
            #expect(empty.dropZoneOutsideTheRows == .open)
            let state = makeState()
            state.open(url: try copyOfFixture("nested", "rarInZip.zip", in: dir))
            try await state.openTask?.value
            #expect(state.dropZoneOutsideTheRows == .add)

            try await state.openAsync(item: try #require(state.childItems?.first { $0.name == "inner.rar" }))
            #expect(state.dropZoneOutsideTheRows == .refused, "inside the rar")

            let rar = makeState()
            rar.open(url: try copyOfFixture("defaultArchives", "defaultArchive.rar", in: dir))
            try await rar.openTask?.value
            #expect(rar.dropZoneOutsideTheRows == .open, "a read-only archive's")
        }

        /// The archives of `nested/`: each stores the inner archive as it is.
        nonisolated static let storedInside = [
            ("7zInZip.zip", "inner.7z"), ("rarInZip.zip", "inner.rar"),
            ("cabInZip.zip", "inner.cab"), ("7zInTar.tar", "inner.7z"),
        ]

        /// An archive stored in another as it is opens as one of its entries. The
        /// handlers for 7z, rar and cab look for their signature anywhere in the
        /// first 4 MB, and asked before the outer archive's own handler they took
        /// the file for the archive inside it (#336).
        @Test(arguments: storedInside)
        func anArchiveStoredInsideIsAnEntry(_ name: String, holding inner: String) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let state = makeState()
            state.open(url: try copyOfFixture("nested", name, in: dir))
            try await state.openTask?.value

            #expect(Set(state.entries.values.compactMap(\.virtualPath)) == ["readme.txt", "notes.txt", inner])
            let readme = try #require(item("readme.txt", in: state))
            #expect(try String(contentsOf: await state.extractToTemp(item: readme), encoding: .utf8) == "readme\n")
        }

        /// A save writes the zip, not the archive inside it. Removing a file of a
        /// zip that stored a 7z wrote the 7z over the zip, and what was left had
        /// lost the zip's central directory (#336).
        @Test(arguments: storedInside.filter { $0.0.hasSuffix(".zip") })
        func aSaveKeepsAZipThatStoresAnArchiveAZip(_ name: String, holding inner: String) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try copyOfFixture("nested", name, in: dir)
            let state = makeState()
            state.open(url: archive)
            try await state.openTask?.value

            state.remove(items: [try #require(item("notes.txt", in: state))])
            await state.save()?.value
            #expect(state.saveError == nil, "\(state.saveError ?? "")")
            #expect(try systemZipEntries(archive).sorted() == [inner, "readme.txt"])
            try systemTest(archive)
        }

        /// A switch of engine in Settings applies to the archives opened after it.
        /// The open one stays on the engine that read it and numbered its entries:
        /// 7-Zip extracts by number, and would have taken XAD's number for `helper`
        /// for the sidecar of `icon.png`.
        @Test(arguments: CompressionOptions.Format.allCases)
        func anOpenArchiveKeepsTheEngineThatReadIt(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try appleDoubleFixture(format, in: dir)
            let (settings, state) = stateWithSettings(.xad, for: format.typeId)
            state.open(url: archive)
            try await state.openTask?.value
            let helper = try #require(item("payload/Contents/MacOS/helper", in: state))

            settings.setSelectedEngine(.`7zip`, for: format.typeId)
            let extracted = try await state.extractToTemp(item: helper)
            #expect(try Data(contentsOf: extracted) == helperContents(in: archive, dir: dir))
        }

        /// So does an archive opened inside the archive, with the engine that read
        /// it — not the outer one's, which is another format's.
        @Test func anArchiveOpenedInsideKeepsTheEngineThatReadIt() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let zip = try appleDoubleFixture(.zip, in: dir)
            let outer = dir.appendingPathComponent("outer.7z")
            try SevenZipArchive.writeArchive(
                destination: outer, items: [.addFile(archivePath: "appledouble.zip", diskPath: zip)],
                options: .init(format: .sevenZ))
            let (settings, state) = stateWithSettings(.xad, for: "zip")
            state.open(url: outer)
            try await state.openTask?.value
            try await state.openAsync(item: try #require(item("appledouble.zip", in: state)))
            let helper = try #require(item("payload/Contents/MacOS/helper", in: state))

            settings.setSelectedEngine(.`7zip`, for: "zip")
            let extracted = try await state.extractToTemp(item: helper)
            #expect(try Data(contentsOf: extracted) == helperContents(in: zip, dir: dir))
        }

        // MARK: - macOS metadata (#191, #216)

        // A zip has nowhere to keep a resource fork or an extended attribute, and
        // neither has a 7z, so every Mac archiver smuggles them in as a second
        // entry per file, in AppleDouble format. MacPacker read those back from
        // #189 onwards but never wrote any, so anything added through MacPacker
        // came out stripped: Finder tags gone, comments gone, custom icons gone.
        //
        // Asserted through our own reader rather than `unzip`, because putting
        // the metadata back on the file is the other half of the round trip —
        // `unzip` would leave the sidecars lying around as literal `._` files,
        // which is the behaviour under test rather than a way to test it. What
        // the system tool is asked instead is whether the entries are in the
        // archive at all, which our reader hides by design.
        @Test(arguments: CompressionOptions.Format.allCases)
        func createdArchiveKeepsExtendedAttributes(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let file = dir.appendingPathComponent("tagged.txt")
            try "contents".write(to: file, atomically: true, encoding: .utf8)

            // A Finder tag and a Finder comment are ordinary extended attributes
            // under long names — nothing about them is special to the format, so
            // storing them is storing any attribute. They are named here because
            // they are what a user would notice missing.
            let attributes: [String: Data] = [
                "com.apple.metadata:_kMDItemUserTags": Data("bplist-stand-in-tags".utf8),
                "com.apple.metadata:kMDItemFinderComment": Data("a comment".utf8),
                "com.apple.ResourceFork": Data("RESOURCE-FORK-PAYLOAD".utf8),
                "com.macpacker.test": Data("arbitrary".utf8),
            ]
            for (name, value) in attributes {
                setExtendedAttribute(name, value, at: file)
            }

            let dest = dir.appendingPathComponent("created.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: dest,
                items: [.addFile(archivePath: "tagged.txt", diskPath: file)],
                options: .init(format: format)
            )

            #expect(try systemList(dest).contains("__MACOSX/._tagged.txt"),
                    "the archive should carry a sidecar for a file that has metadata")
            try systemTest(dest)

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(dest, to: out)

            let extracted = out.appendingPathComponent("tagged.txt")
            for (name, value) in attributes {
                #expect(extendedAttribute(name, at: extracted) == value,
                        "\(name) should survive the round trip")
            }
            #expect(try String(contentsOf: extracted, encoding: .utf8) == "contents",
                    "the data fork must come through untouched")
            #expect(FileManager.default.fileExists(
                atPath: out.appendingPathComponent("__MACOSX").path) == false,
                    "the sidecar tree is metadata, not files, and must not survive extraction")
        }

        // Issue #216: a folder with a custom picture came out of MacPacker with a
        // visible `Icon?` file and a generic folder. Three separate pieces of
        // metadata make that icon and all three have to be stored — including the
        // flag on the folder itself, which `ditto` does not write, and which is
        // why a round trip through Finder's "Compress" loses the icon too.
        //
        // Driven through ArchiveState rather than the writer directly: adding a
        // folder is what a user does, and the folder's own URL reaching the entry
        // is the part that was missing.
        @Test(arguments: CompressionOptions.Format.allCases)
        func createdArchiveKeepsACustomFolderIcon(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let fork = Data("ICNS-STAND-IN".utf8)
            let folder = dir.appendingPathComponent("CustomFolder")
            try makeFolderWithCustomIcon(at: folder, fork: fork)
            try "a folder is more than its icon".write(
                to: folder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

            let state = makeState()
            state.create()
            #expect(await state.add(url: folder).value)

            let dest = dir.appendingPathComponent("created.\(format.rawValue)")
            let saveTask = try #require(state.save(to: dest))
            await saveTask.value
            #expect(state.error == nil)

            let listed = try systemList(dest)
            #expect(listed.contains("__MACOSX/._CustomFolder"),
                    "the folder's own metadata carries the custom-icon flag: \(listed)")
            // The name ends in a carriage return, which each tool prints its own
            // way: Info-ZIP as `^M`, 7-Zip as whatever its build makes of it.
            let iconSidecar = "__MACOSX/CustomFolder/._\(customIconFileName)"
            #expect(format == .zip
                        ? listed.contains(infoZipListingName(iconSidecar))
                        : listed.contains { $0.hasPrefix(iconSidecar.dropLast()) },
                    "the icon file's metadata carries the picture: \(listed)")

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(dest, to: out)

            let extractedFolder = out.appendingPathComponent("CustomFolder")
            let extractedIcon = extractedFolder.appendingPathComponent(customIconFileName)

            #expect(finderFlags(at: extractedFolder) == FinderFlag.hasCustomIcon,
                    "without this flag Finder never looks for the icon file")
            #expect(finderFlags(at: extractedIcon) == FinderFlag.invisible,
                    "without this flag the icon file shows up as `Icon?` — the reported symptom")
            #expect(extendedAttribute("com.apple.ResourceFork", at: extractedIcon) == fork,
                    "the picture itself lives in the icon file's resource fork")

            // A folder entry carries a date like any other. Nothing stored one, so
            // every folder in an archive MacPacker made came out stamped 1980 —
            // the zip epoch, which is what "no date" looks like on the way back.
            let sourceDate = try #require(
                folder.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate)
            let extractedDate = try #require(
                extractedFolder.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate)
            #expect(abs(extractedDate.timeIntervalSince(sourceDate)) < 2,
                    "the folder should keep its own date, got \(extractedDate)")
        }

        // The half of #216 that the first fix left open. macOS hides a file in two
        // unrelated ways and only one of them is metadata `copyfile` can pack:
        // `Icon\r` is hidden by a FinderInfo flag, which is an extended attribute
        // and so travelled, while `chflags hidden` sets UF_HIDDEN on the file
        // itself — a filesystem flag no extended attribute mentions, so a file the
        // user had hidden came back out visible.
        //
        // Carried as the FinderInfo flag, which is the same bit and the only place
        // AppleDouble has for it. macOS mirrors that bit onto UF_HIDDEN when the
        // attribute is written, so the flag itself comes back too — asserted here,
        // because it is that mirroring the fix relies on.
        @Test(arguments: CompressionOptions.Format.allCases)
        func createdArchiveKeepsAFileHidden(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let file = dir.appendingPathComponent("secret.txt")
            try "contents".write(to: file, atomically: true, encoding: .utf8)
            #expect(chflags(file.path, UInt32(UF_HIDDEN)) == 0)

            let dest = dir.appendingPathComponent("created.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: dest,
                items: [.addFile(archivePath: "secret.txt", diskPath: file)],
                options: .init(format: format)
            )

            // Being hidden is the only thing this file has to say, so without it
            // reaching the sidecar there is no sidecar at all.
            #expect(try systemList(dest).contains("__MACOSX/._secret.txt"),
                    "a hidden file needs a sidecar to carry the flag")
            try systemTest(dest)

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(dest, to: out)

            let extracted = out.appendingPathComponent("secret.txt")
            #expect(try extracted.resourceValues(forKeys: [.isHiddenKey]).isHidden == true,
                    "the file was hidden before it was archived and should come back hidden")

            var status = stat()
            #expect(lstat(extracted.path, &status) == 0)
            #expect(status.st_flags & UInt32(UF_HIDDEN) != 0,
                    "the FinderInfo flag should have put UF_HIDDEN back on the file")
        }

        // The write path used to `stat` what it was given and open it as a file,
        // so a symlink went into the archive as a full copy of whatever it pointed
        // at. Inside a framework or an .app the version symlinks are what hold the
        // bundle together, and extraction has restored links since #121 — so this
        // was the one direction that still flattened them.
        @Test(arguments: CompressionOptions.Format.allCases)
        func createdArchiveStoresSymlinksAsLinks(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let target = dir.appendingPathComponent("target.txt")
            try "the real file".write(to: target, atomically: true, encoding: .utf8)
            let link = dir.appendingPathComponent("link.txt")
            // By path, not by URL: a URL destination is resolved against the
            // working directory, which would make the link absolute and stop it
            // saying anything about what the archive stored.
            try FileManager.default.createSymbolicLink(
                atPath: link.path, withDestinationPath: "target.txt")

            let dest = dir.appendingPathComponent("created.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: dest,
                items: [
                    .addFile(archivePath: "target.txt", diskPath: target),
                    .addFile(archivePath: "link.txt", diskPath: link),
                ],
                options: .init(format: format)
            )
            try systemTest(dest)

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(dest, to: out)

            let extractedLink = out.appendingPathComponent("link.txt")
            let destination = try? FileManager.default.destinationOfSymbolicLink(
                atPath: extractedLink.path)
            #expect(destination == "target.txt",
                    "link.txt should come back a symlink, got \(String(describing: destination))")
        }

        // Extracting into a folder that already exists writes files into it, and
        // that legitimately changes its date — every tool on the platform does the
        // same. Reverting it would hide a modification the user can see.
        //
        // The archive is built here rather than taken from the corpus because the
        // hazard is an archive whose dates are close to the present: a fixture
        // stamped in 2026 cannot express it. Told apart by proximity to the
        // archive's date, a folder bumped a moment after that archive was made
        // looks exactly like one that was overwritten.
        @Test(arguments: ZipReader.allCases)
        func extractionDoesNotRevertAFolderItWroteInto(reader: ZipReader) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let fm = FileManager.default

            let source = dir.appendingPathComponent("src/Shared")
            try fm.createDirectory(at: source, withIntermediateDirectories: true)
            try "arrived".write(to: source.appendingPathComponent("note.txt"),
                                atomically: true, encoding: .utf8)

            // Written now, so every entry date sits within seconds of the
            // extraction that follows.
            let archive = dir.appendingPathComponent("fresh.zip")
            try SevenZipArchive.writeArchive(
                destination: archive,
                items: [
                    .addDirectory(archivePath: "Shared", diskPath: source),
                    .addFile(archivePath: "Shared/note.txt",
                             diskPath: source.appendingPathComponent("note.txt")),
                ],
                options: .init(format: .zip)
            )

            // The user's own folder, of an age nothing in the archive resembles.
            let destination = dir.appendingPathComponent("out")
            let planted = destination.appendingPathComponent("Shared")
            try fm.createDirectory(at: planted, withIntermediateDirectories: true)
            let plantedDate = Date(timeIntervalSince1970: 1_577_836_800)  // 2020-01-01
            try fm.setAttributes([.modificationDate: plantedDate], ofItemAtPath: planted.path)

            let engine = reader.engine
            let loaded = try await engine.loadArchive(url: archive, passwordResolver: { _ in nil })
            _ = try await engine.extract(
                items: Array(loaded.items.values), from: archive,
                to: destination, passwordResolver: { _ in nil })

            #expect(fm.fileExists(atPath: planted.appendingPathComponent("note.txt").path),
                    "the extraction should have written into the folder")

            let onDisk = try #require(
                planted.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate)
            #expect(
                onDisk.timeIntervalSince(plantedDate) > 60,
                "a file was written into this folder, so its date must move — got \(onDisk)"
            )
        }

        // A directory's own date changes when something is created directly in it,
        // and not when something is created further down: adding a file to `a/b`
        // moves `b` and leaves `a` exactly as it was. So "this extraction wrote
        // somewhere below here" is the wrong question to ask about `a` — it has to
        // be "did this extraction create anything directly in it".
        //
        // Both folders are planted, so neither is ours, and only the deeper one
        // receives a file.
        @Test(arguments: ZipReader.allCases)
        func extractionLeavesAnUntouchedParentFolderAlone(reader: ZipReader) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let fm = FileManager.default

            let source = dir.appendingPathComponent("src/Outer/Inner")
            try fm.createDirectory(at: source, withIntermediateDirectories: true)
            try "arrived".write(to: source.appendingPathComponent("note.txt"),
                                atomically: true, encoding: .utf8)

            let archive = dir.appendingPathComponent("nested.zip")
            try SevenZipArchive.writeArchive(
                destination: archive,
                items: [
                    .addDirectory(archivePath: "Outer",
                                  diskPath: source.deletingLastPathComponent()),
                    .addDirectory(archivePath: "Outer/Inner", diskPath: source),
                    .addFile(archivePath: "Outer/Inner/note.txt",
                             diskPath: source.appendingPathComponent("note.txt")),
                ],
                options: .init(format: .zip)
            )

            // Both already the user's, and of an age nothing in the archive shares.
            let destination = dir.appendingPathComponent("out")
            let outer = destination.appendingPathComponent("Outer")
            let inner = outer.appendingPathComponent("Inner")
            try fm.createDirectory(at: inner, withIntermediateDirectories: true)
            let planted = Date(timeIntervalSince1970: 1_577_836_800)  // 2020-01-01
            for folder in [inner, outer] {
                try fm.setAttributes([.modificationDate: planted], ofItemAtPath: folder.path)
            }

            let engine = reader.engine
            let loaded = try await engine.loadArchive(url: archive, passwordResolver: { _ in nil })
            _ = try await engine.extract(
                items: Array(loaded.items.values), from: archive,
                to: destination, passwordResolver: { _ in nil })

            try #require(fm.fileExists(atPath: inner.appendingPathComponent("note.txt").path))

            let outerDate = try #require(
                outer.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate)
            let innerDate = try #require(
                inner.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate)

            #expect(
                abs(outerDate.timeIntervalSince(planted)) < 2,
                "nothing was created directly in Outer, so its date must not move — got \(outerDate)"
            )
            #expect(
                innerDate.timeIntervalSince(planted) > 60,
                "note.txt was created in Inner, so its date must move — got \(innerDate)"
            )
        }

        // Metadata that cannot be read is not metadata that is not there, and the
        // difference matters: silently writing the archive without it is exactly
        // the bug this whole change fixes, arrived at from another direction. The
        // sandbox makes this concrete — without a security-scoped grant `listxattr`
        // fails with EACCES, and a swallowed error there would drop a folder's
        // custom icon with nobody the wiser.
        //
        // A folder is the subject rather than a file because it isolates the
        // metadata path: a directory entry stores no contents, so nothing else in
        // the write can fail first and pass the test for the wrong reason.
        @Test(arguments: CompressionOptions.Format.allCases)
        func createdArchiveReportsMetadataItCouldNotRead(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            let folder = dir.appendingPathComponent("Unreadable")
            try makeFolderWithCustomIcon(at: folder, fork: Data("ICNS-STAND-IN".utf8))

            // Restored before the directory is removed, or the cleanup cannot
            // descend into it either.
            defer {
                chmod(folder.path, 0o755)
                try? FileManager.default.removeItem(at: dir)
            }
            #expect(chmod(folder.path, 0o000) == 0, "could not make the folder unreadable")

            let dest = dir.appendingPathComponent("created.\(format.rawValue)")
            #expect(throws: (any Error).self) {
                try SevenZipArchive.writeArchive(
                    destination: dest,
                    items: [.addDirectory(archivePath: "Unreadable", diskPath: folder)],
                    options: .init(format: format)
                )
            }
        }

        // Every file would get a sidecar otherwise: `copyfile` packs a header and
        // an empty FinderInfo whether or not there was anything to say, so a naive
        // implementation roughly doubles the entry count of every archive anyone
        // ever makes, to store nothing.
        @Test(arguments: CompressionOptions.Format.allCases)
        func createdArchiveAddsNoSidecarForOrdinaryFiles(_ format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }

            let file = dir.appendingPathComponent("plain.txt")
            try "nothing special".write(to: file, atomically: true, encoding: .utf8)
            let folder = dir.appendingPathComponent("plainfolder")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            let state = makeState()
            state.create()
            #expect(await state.add(url: file).value)
            #expect(await state.add(url: folder).value)

            let dest = dir.appendingPathComponent("created.\(format.rawValue)")
            let saveTask = try #require(state.save(to: dest))
            await saveTask.value
            #expect(state.error == nil)

            let listed = try systemEntries(dest)
            #expect(listed.contains { $0.hasPrefix("__MACOSX") } == false,
                    "nothing here has metadata worth storing: \(listed)")
        }

        /// A folder with one file that has a Finder comment and one that has
        /// nothing, written to a zip through the window's own path.
        private func makeCommentedArchive(in dir: URL) async throws -> (zip: URL, comment: Data) {
            let folder = dir.appendingPathComponent("Photos")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let tagged = folder.appendingPathComponent("tagged.txt")
            try "contents".write(to: tagged, atomically: true, encoding: .utf8)
            try "plain".write(to: folder.appendingPathComponent("plain.txt"), atomically: true, encoding: .utf8)
            let comment = Data("a comment".utf8)
            setExtendedAttribute("com.apple.metadata:kMDItemFinderComment", comment, at: tagged)

            let state = makeState()
            state.create()
            #expect(await state.add(url: folder).value)
            let dest = dir.appendingPathComponent("created.zip")
            await state.save(to: dest)?.value
            #expect(state.error == nil, "\(state.error ?? "")")
            return (dest, comment)
        }

        // The sidecars are not a format of our own. AppleDouble under `__MACOSX/`
        // is what Finder's "Compress" writes, so Apple's own tool has to take an
        // archive of ours the way it takes one of its own: the metadata back on
        // the file, and nothing of the sidecar tree left over. `ditto` is what
        // runs when a zip is double-clicked in Finder.
        @Test func createdArchiveGivesItsMetadataBackToApplesOwnTool() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (zip, comment) = try await makeCommentedArchive(in: dir)

            let out = dir.appendingPathComponent("out")
            try run("/usr/bin/ditto", ["-x", "-k", zip.path, out.path])

            let extracted = out.appendingPathComponent("Photos/tagged.txt")
            #expect(extendedAttribute("com.apple.metadata:kMDItemFinderComment", at: extracted) == comment,
                    "ditto did not put the comment back")
            #expect(try String(contentsOf: extracted, encoding: .utf8) == "contents")
            #expect(try String(contentsOf: out.appendingPathComponent("Photos/plain.txt"), encoding: .utf8) == "plain")
            #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("__MACOSX").path),
                    "ditto took the sidecars for ordinary files")
        }

        // A tool that does not put the metadata back still gets every file, whole.
        // What it cannot use stays out of the way: in `__MACOSX`, beside the
        // folder and not inside it, where a zip made by Finder leaves it too.
        @Test func createdArchiveExtractsWithAToolThatDoesNotKnowSidecars() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let (zip, _) = try await makeCommentedArchive(in: dir)

            let out = dir.appendingPathComponent("out")
            try run("/usr/bin/unzip", ["-q", zip.path, "-d", out.path])

            let photos = out.appendingPathComponent("Photos")
            #expect(try String(contentsOf: photos.appendingPathComponent("tagged.txt"), encoding: .utf8) == "contents")
            #expect(try String(contentsOf: photos.appendingPathComponent("plain.txt"), encoding: .utf8) == "plain")
            #expect(try FileManager.default.contentsOfDirectory(atPath: photos.path).sorted() == ["plain.txt", "tagged.txt"],
                    "a sidecar landed among the files")
            #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("__MACOSX/Photos/._tagged.txt").path),
                    "the sidecar is not where a zip from Finder has it")
        }
    }
}

// MARK: - Save As rebuilds the archive

/// What a file is by its first bytes: `zip`, `7z`, or the bytes in hex.
func archiveFormat(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let head = try handle.read(upToCount: 6) ?? Data()
    if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return "zip" }
    if head.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return "7z" }
    return head.map { String(format: "%02x", $0) }.joined(separator: " ")
}

/// Each entry's compression method as the independent `zipinfo` records it
/// (`defN`, `lzma`, `stor`, …), by entry name.
func zipMethods(_ zip: URL) throws -> [String: String] {
    var methods: [String: String] = [:]
    for line in try run("/usr/bin/zipinfo", [zip.path]).split(separator: "\n") {
        // entry lines: mode, version, host, size, flags, method, date, time, name
        let fields = line.split(separator: " ")
        guard fields.count >= 9, fields[1].contains(".") else { continue }
        methods[String(fields[fields.count - 1])] = String(fields[5])
    }
    return methods
}

/// Each entry's compression method by entry name: as `zipinfo` records it in a
/// zip (`defN`, `lzma`, …), and as 7-Zip does in a 7z (`LZMA2:12`, `PPMD:o6:mem24`, …).
func entryMethods(_ archive: URL) throws -> [String: String] {
    guard try archiveFormat(of: archive) == "7z" else { return try zipMethods(archive) }
    let reader = try SevenZipArchive(url: archive)
    return Dictionary(try reader.entries.map { ($0.path, reader.method(ofEntryAt: $0.index) ?? "") },
                      uniquingKeysWith: { first, _ in first })
}

/// Extracts everything with the given engine, answering any password prompt
/// with `password`.
func extractEverything(_ archive: URL, with reader: ZipReader, to out: URL, password: String? = nil) async throws {
    let engine = reader.engine
    let loaded = try await engine.loadArchive(url: archive, passwordResolver: { _ in password })
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    _ = try await engine.extract(
        items: Array(loaded.items.values), from: archive, to: out, passwordResolver: { _ in password })
}

func passwordFixture(_ name: String) -> URL {
    Bundle.module.url(forResource: "password", withExtension: nil, subdirectory: "TestArchives")!.appendingPathComponent(name)
}

extension AllCoreTests {
    /// Save As to another file writes the archive again from its contents, in the
    /// format and with the options it was asked for. An update copies what it
    /// keeps byte for byte — right for Save, wrong here: a zip saved as 7z came out
    /// a zip under a `.7z` name, and a Deflate zip saved with LZMA kept Deflate for
    /// everything it already held.
    @Suite(.enabled(if: testArchivesAvailable))
    struct SaveAsRebuildTests {

        /// Big and repetitive enough that every method beats storing: 7-Zip stores an
        /// entry its method would not shrink, and `zipinfo` then says `stor`.
        private static let alpha = String(repeating: "alpha alpha alpha alpha\n", count: 200)
        private static let bravo = String(repeating: "bravo bravo bravo bravo\n", count: 200)

        /// a.txt, folder/b.txt and an empty folder, in the format's default method.
        private func makeSource(_ format: CompressionOptions.Format, in dir: URL) throws -> URL {
            let source = dir.appendingPathComponent("source.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: source,
                items: [
                    .addData(archivePath: "a.txt", data: Data(Self.alpha.utf8)),
                    .addDirectory(archivePath: "folder"),
                    .addData(archivePath: "folder/b.txt", data: Data(Self.bravo.utf8)),
                    .addDirectory(archivePath: "empty"),
                ],
                options: .init(format: format)
            )
            return source
        }

        @Test(arguments: zip([CompressionOptions.Format.zip, .sevenZ],
                             [CompressionOptions.Format.sevenZ, .zip]))
        func saveAsWritesTheFormatItWasAskedFor(
            from: CompressionOptions.Format,
            to: CompressionOptions.Format
        ) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = try makeSource(from, in: dir)
            let saved = dir.appendingPathComponent("saved.\(to.rawValue)")

            try SevenZipArchive.writeArchive(
                source: source, destination: saved, items: [], options: .init(format: to))

            let format = try archiveFormat(of: saved)
            #expect(format == to.rawValue, "saved as \(to.rawValue), but the file is \(format)")

            // XAD shares no code with the writer, so its reading counts for more
            for reader in ZipReader.allCases {
                let out = dir.appendingPathComponent("out-\(reader.rawValue)")
                try await extractEverything(saved, with: reader, to: out)
                #expect(try String(contentsOf: out.appendingPathComponent("a.txt"), encoding: .utf8)
                        == Self.alpha, "a.txt through \(reader)")
                #expect(try String(contentsOf: out.appendingPathComponent("folder/b.txt"), encoding: .utf8)
                        == Self.bravo, "folder/b.txt through \(reader)")
            }
            let paths = try SevenZipArchive(url: saved).entries
                .filter(\.isDirectory)
                .map { $0.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            #expect(paths.contains("empty"), "the empty folder must survive: \(paths)")
        }

        @Test func saveAsCompressesCarriedOverEntriesWithTheNewOptions() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = try makeSource(.zip, in: dir)
            #expect(try zipMethods(source)["a.txt"] == "defN", "the source should start out Deflate")

            let saved = dir.appendingPathComponent("saved.zip")
            try SevenZipArchive.writeArchive(
                source: source, destination: saved, items: [],
                options: .init(format: .zip, level: 9, method: .lzma))

            let methods = try zipMethods(saved)
            for name in ["a.txt", "folder/b.txt"] {
                #expect(methods[name] == "lzma",
                        "\(name) came out \(methods[name] ?? "missing"): the new options never reached it")
            }
            let out = dir.appendingPathComponent("out")
            try await extractEverything(saved, with: .xad, to: out)
            #expect(try String(contentsOf: out.appendingPathComponent("folder/b.txt"), encoding: .utf8)
                    == Self.bravo)
        }

        @Test(arguments: [CompressionOptions.Format.zip, .sevenZ])
        func saveAsKeepsWhatTheEntriesCarry(into format: CompressionOptions.Format) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let fm = FileManager.default
            let files = dir.appendingPathComponent("files")
            let dated = files.appendingPathComponent("dated")
            try fm.createDirectory(at: dated, withIntermediateDirectories: true)

            let script = files.appendingPathComponent("run.sh")
            try "#!/bin/sh\necho hi\n".write(to: script, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            let target = files.appendingPathComponent("target.txt")
            try "pointed at".write(to: target, atomically: true, encoding: .utf8)
            let link = files.appendingPathComponent("link.txt")
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "target.txt")
            let tagged = files.appendingPathComponent("tagged.txt")
            try "tagged".write(to: tagged, atomically: true, encoding: .utf8)
            setExtendedAttribute("com.macpacker.test", Data("kept".utf8), at: tagged)
            // the folder's date goes on after the file inside it, which would bump it
            let old = Date(timeIntervalSince1970: 1_577_836_800)  // 2020-01-01
            let oldFile = dated.appendingPathComponent("old.txt")
            try "old".write(to: oldFile, atomically: true, encoding: .utf8)
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: oldFile.path)
            try fm.setAttributes([.modificationDate: old], ofItemAtPath: dated.path)

            let source = dir.appendingPathComponent("source.zip")
            try SevenZipArchive.writeArchive(
                destination: source,
                items: [
                    .addFile(archivePath: "run.sh", diskPath: script),
                    .addFile(archivePath: "target.txt", diskPath: target),
                    .addFile(archivePath: "link.txt", diskPath: link),
                    .addFile(archivePath: "tagged.txt", diskPath: tagged),
                    .addDirectory(archivePath: "dated", diskPath: dated),
                    .addFile(archivePath: "dated/old.txt", diskPath: oldFile),
                ],
                options: .init(format: .zip)
            )

            let saved = dir.appendingPathComponent("saved.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                source: source, destination: saved, items: [], options: .init(format: format))

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(saved, to: out)

            // Both formats keep the mode, and neither keeps it the same way: zip
            // has a POSIX-permissions field, 7z carries the mode in the high bits
            // of the attribute word. That second half is #243, where every 7z
            // extracted without execute bits or links however it was written.
            // 7zz, below, shows the archive itself was right all along.
            let mode = try fm.attributesOfItem(atPath: out.appendingPathComponent("run.sh").path)[.posixPermissions] as? Int
            #expect(mode == 0o755, "the execute bit must survive, got \(String(mode ?? 0, radix: 8))")
            #expect(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("link.txt").path)
                    == "target.txt", "link.txt must stay a link")

            if format == .sevenZ,
               let sevenZip = ["/opt/homebrew/bin/7zz", "/usr/local/bin/7zz"].first(where: fm.isExecutableFile(atPath:)) {
                let blocks = try run(sevenZip, ["l", "-slt", saved.path]).components(separatedBy: "\n\n")
                func attributes(_ path: String) -> String {
                    blocks.first { $0.contains("Path = \(path)\n") }?
                        .components(separatedBy: "\n").first { $0.hasPrefix("Attributes = ") } ?? "none"
                }
                #expect(attributes("run.sh").hasSuffix("-rwxr-xr-x"), "7zz sees \(attributes("run.sh"))")
                #expect(attributes("link.txt").contains("lrwx"), "7zz sees \(attributes("link.txt"))")
            }
            #expect(extendedAttribute("com.macpacker.test", at: out.appendingPathComponent("tagged.txt"))
                    == Data("kept".utf8), "the Mac metadata must survive")
            for path in ["dated/old.txt", "dated"] {
                let date = try out.appendingPathComponent(path)
                    .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                #expect(abs(date?.timeIntervalSince(old) ?? .infinity) <= 2,
                        "\(path) should keep its 2020 date, got \(String(describing: date))")
            }
        }

        @Test(arguments: CompressionOptions.Format.allCases)
        func saveAsAppliesPendingChanges(_ format: CompressionOptions.Format) throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let a = dir.appendingPathComponent("a.txt")
            let b = dir.appendingPathComponent("b.txt")
            try "a".write(to: a, atomically: true, encoding: .utf8)
            try "b".write(to: b, atomically: true, encoding: .utf8)
            setExtendedAttribute("com.macpacker.test", Data("b's".utf8), at: b)
            let source = dir.appendingPathComponent("source.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: source,
                items: [
                    .addFile(archivePath: "a.txt", diskPath: a),
                    .addFile(archivePath: "b.txt", diskPath: b),
                ],
                options: .init(format: format)
            )
            #expect(try systemList(source).contains("__MACOSX/._b.txt"))

            let bIndex = try #require(try SevenZipArchive(url: source).entries.first { $0.path == "b.txt" }?.index)
            let saved = dir.appendingPathComponent("saved.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                source: source, destination: saved,
                items: [
                    .remove(sourceIndex: bIndex),
                    .addData(archivePath: "c.txt", data: Data("c".utf8)),
                ],
                options: .init(format: format, method: .lzma))

            #expect(try systemEntries(saved).sorted() == ["a.txt", "c.txt"],
                    "b.txt goes, and its sidecar goes with it")
        }

        // A real file named `._x.txt` beside `x.txt` is hidden from the listing like
        // a sidecar would be, and extraction writes it out as itself — so a rebuild
        // that only follows the listing would drop it.
        @Test func saveAsKeepsAFileThatOnlyLooksLikeASidecar() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("source.zip")
            try SevenZipArchive.writeArchive(
                destination: source,
                items: [
                    .addData(archivePath: "x.txt", data: Data("real".utf8)),
                    .addData(archivePath: "._x.txt", data: Data("not AppleDouble, just a file".utf8)),
                ],
                options: .init(format: .zip)
            )

            let saved = dir.appendingPathComponent("saved.zip")
            try SevenZipArchive.writeArchive(
                source: source, destination: saved, items: [], options: .init(format: .zip, level: 9))

            let listed = try systemZipList(saved)
            #expect(listed.contains("x.txt") && listed.contains("._x.txt"), "\(listed)")
            #expect(try run("/usr/bin/unzip", ["-p", saved.path, "._x.txt"]) == "not AppleDouble, just a file")
        }

        // The disk under the rebuild is case-insensitive; the archive is not.
        @Test func saveAsKeepsNamesThatDifferOnlyInCase() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("source.zip")
            try SevenZipArchive.writeArchive(
                destination: source,
                items: [
                    .addData(archivePath: "Readme.txt", data: Data("quiet".utf8)),
                    .addData(archivePath: "README.txt", data: Data("SHOUTING".utf8)),
                ],
                options: .init(format: .zip)
            )

            let saved = dir.appendingPathComponent("saved.zip")
            try SevenZipArchive.writeArchive(
                source: source, destination: saved, items: [], options: .init(format: .zip, level: 9))

            #expect(try run("/usr/bin/unzip", ["-p", saved.path, "Readme.txt"]) == "quiet")
            #expect(try run("/usr/bin/unzip", ["-p", saved.path, "README.txt"]) == "SHOUTING")
        }

        // Save (in place) is an update on purpose: what it doesn't touch it copies as is.
        @Test(arguments: CompressionOptions.Format.allCases)
        func saveInPlaceLeavesUntouchedEntriesAsTheyWere(_ format: CompressionOptions.Format) throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = try makeSource(format, in: dir)

            try SevenZipArchive.writeArchive(
                source: source, destination: source,
                items: [.addData(archivePath: "new.txt", data: Data(Self.alpha.utf8))],
                options: .init(format: format, method: .lzma))

            // the format's own method before, the one asked for in what was added
            let (untouched, added) = format == .zip ? ("defN", "lzma") : ("LZMA2:", "LZMA:")
            let methods = try entryMethods(source)
            #expect(methods["a.txt"]?.hasPrefix(untouched) == true,
                    "an untouched entry keeps its bytes on Save, but a.txt is now \(methods["a.txt"] ?? "gone")")
            #expect(methods["new.txt"]?.hasPrefix(added) == true, "new.txt is \(methods["new.txt"] ?? "missing")")
        }

        // A removal is an update too. In a 7z without solid blocks every file is a
        // block of its own, so the ones that stay are copied like a zip's — unlike
        // those sharing a solid block with the file removed, which 7-Zip has to
        // pack again, and does with the method of the save.
        @Test func aRemovalFromA7zWithoutSolidBlocksLeavesTheRestAsItWas() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("source.7z")
            try SevenZipArchive.writeArchive(
                destination: source,
                items: [
                    .addData(archivePath: "a.txt", data: Data(Self.alpha.utf8)),
                    .addData(archivePath: "b.txt", data: Data(Self.bravo.utf8)),
                ],
                options: .init(format: .sevenZ, method: .ppmd, solidMode: false))
            let packed = try #require(try SevenZipArchive(url: source).entries.first { $0.path == "a.txt" }).packedSize

            let b = try #require(try SevenZipArchive(url: source).entries.first { $0.path == "b.txt" })
            try SevenZipArchive.writeArchive(
                source: source, destination: source,
                items: [.remove(sourceIndex: b.index)],
                options: .init(format: .sevenZ))

            let kept = try #require(try SevenZipArchive(url: source).entries.first { $0.path == "a.txt" })
            let method = try entryMethods(source)["a.txt"] ?? "nothing"
            #expect(method.hasPrefix("PPMD"), "a.txt was packed again, as \(method)")
            #expect(kept.packedSize == packed)
            #expect(try systemEntries(source) == ["a.txt"])
            try systemTest(source)
        }

        // Until the sheet can set a password, rebuilding would write an encrypted
        // archive out in plain. Keeping its format keeps it as it was.
        @Test func saveAsKeepsAnEncryptedSourceEncrypted() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("source.zip")
            try FileManager.default.copyItem(at: passwordFixture("zip_aes256.zip"), to: source)
            let before = try SevenZipArchive(url: source).entries.filter(\.isEncrypted).count
            #expect(before > 0)

            let saved = dir.appendingPathComponent("saved.zip")
            try SevenZipArchive.writeArchive(
                source: source, destination: saved, items: [], options: .init(format: .zip))

            let after = try SevenZipArchive(url: saved).entries.filter(\.isEncrypted).count
            #expect(after == before, "Save As must never turn an encrypted archive into a plain one")
            let out = dir.appendingPathComponent("out")
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            try SevenZipArchive(url: saved, password: "password").extractAll(to: out)
        }

        @Test func saveAsRefusesToConvertAnEncryptedSource() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("source.zip")
            try FileManager.default.copyItem(at: passwordFixture("zip_aes256.zip"), to: source)

            let saved = dir.appendingPathComponent("saved.7z")
            #expect(throws: SevenZipError.self) {
                try SevenZipArchive.writeArchive(
                    source: source, destination: saved, items: [], options: .init(format: .sevenZ))
            }
            #expect(!FileManager.default.fileExists(atPath: saved.path),
                    "nothing may be left behind under the new name")
        }

        // Made by `zip`, not by us: sidecars beside their files and under the
        // `__MACOSX/` mirror, one for a folder the archive only implies, a real file
        // named like a sidecar, and a sidecar with nothing to describe.
        @Test(arguments: [CompressionOptions.Format.zip, .sevenZ])
        func saveAsKeepsTheMacMetadataOfAFinderStyleArchive(
            into format: CompressionOptions.Format
        ) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = Bundle.module.url(forResource: "zip", withExtension: nil, subdirectory: "TestArchives")!
                .appendingPathComponent("appledouble.zip")
            let saved = dir.appendingPathComponent("saved.\(format.rawValue)")
            try SevenZipArchive.writeArchive(
                source: source, destination: saved, items: [], options: .init(format: format))

            let out = dir.appendingPathComponent("out")
            try await extractWithOurEngine(saved, to: out)
            let payload = out.appendingPathComponent("payload")
            for target in ["Contents/Resources/icon.png", "Contents/MacOS/helper"] {
                let file = payload.appendingPathComponent(target)
                #expect(extendedAttribute("com.apple.ResourceFork", at: file)
                        == Data("RESOURCE-FORK-PAYLOAD".utf8), "\(target) keeps its resource fork")
                #expect(extendedAttribute("com.macpacker.test", at: file)
                        == Data("appledouble-fixture".utf8), "\(target) keeps its attribute")
            }
            #expect(extendedAttribute("com.macpacker.dir", at: payload.appendingPathComponent("Contents/Resources"))
                    == Data("appledouble-fixture".utf8), "the implied Resources folder keeps its metadata")
            #expect(extendedAttribute("com.macpacker.sequestered", at: payload.appendingPathComponent("Contents/Info.plist"))
                    == Data("appledouble-fixture".utf8), "the sidecar from the __MACOSX mirror still applies")
            #expect((try? Data(contentsOf: payload.appendingPathComponent("._notadouble.txt")))
                    == Data("A real file that merely starts with dot-underscore.\n".utf8),
                    "a real file named like a sidecar survives")
            #expect(FileManager.default.fileExists(atPath: payload.appendingPathComponent("._orphan.bin").path),
                    "a sidecar with nothing to describe stays a file")
            #expect(!FileManager.default.fileExists(atPath: out.appendingPathComponent("__MACOSX").path))
        }

        @MainActor @Test func saveAsThroughTheWindowWritesTheChosenFormat() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let zip = try makeSystemZipFixture(in: dir)

            let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
            state.open(url: zip)
            try await state.openTask?.value

            let saved = dir.appendingPathComponent("copy.7z")
            await state.save(to: saved)?.value

            #expect(state.error == nil, "\(state.error ?? "")")
            let format = try archiveFormat(of: saved)
            #expect(format == "7z", "Save As .7z wrote a \(format)")
            #expect(state.url == saved)
            #expect(state.entries.values.contains { $0.virtualPath == "folder/one.txt" })
        }
    }
}

// MARK: - Every format, method and level the save panel offers

/// Deterministic text every method can shrink, big enough (320 KB) for the
/// levels to differ: level 1's LZMA dictionary (256 KB) and BZip2 block (100 KB)
/// are both smaller than it.
func sampleText(bytes: Int) -> Data {
    let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel",
                 "india", "juliet", "kilo", "lima", "mike", "november", "oscar", "papa"]
    var seed: UInt64 = 42
    var text = ""
    while text.utf8.count < bytes {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        text += words[Int(seed >> 60)] + (seed & 7 == 0 ? "\n" : " ")
    }
    return Data(text.utf8)
}

/// One combination the save panel can produce.
struct WriteCase: Sendable, CustomTestStringConvertible {
    let format: CompressionOptions.Format
    let method: CompressionOptions.Method?
    let level: UInt32

    var testDescription: String {
        "\(format.rawValue) · \(method?.rawValue ?? "automatic") · level \(level)"
    }

    var options: CompressionOptions { .init(format: format, level: level, method: method) }

    /// What 7-Zip records for this combination: the part of `kpidMethod` before
    /// its first colon.
    var recordedName: String {
        if level == 0 { return format == .zip ? "Store" : "Copy" }
        switch method {
        case nil: return format == .zip ? "Deflate" : "LZMA2"
        case .lzma2?: return "LZMA2"
        case .lzma?: return "LZMA"
        case .deflate?: return "Deflate"
        case .bzip2?: return "BZip2"
        case .ppmd?: return format == .zip ? "PPMd" : "PPMD"
        case .copy?: return format == .zip ? "Store" : "Copy"
        }
    }

    var stores: Bool { recordedName == "Store" || recordedName == "Copy" }

    /// Each format, Automatic plus each method it offers, each of 7-Zip's levels —
    /// built from the same list the panel reads, so a method added there is under
    /// test without anyone writing a case for it.
    static let all: [WriteCase] = CompressionOptions.Format.allCases.flatMap { format in
        ([nil] + CompressionOptions.methods(for: format)).flatMap { method in
            [UInt32(0), 1, 3, 5, 7, 9].map { WriteCase(format: format, method: method, level: $0) }
        }
    }
}

/// The method 7-Zip recorded for the first entry of `archive`, before its first colon.
func recordedMethod(of archive: URL) throws -> (name: String, full: String, entry: SevenZipEntry) {
    let reader = try SevenZipArchive(url: archive)
    let entry = try #require(try reader.entries.first)
    let full = reader.method(ofEntryAt: entry.index) ?? "nothing"
    return (full.split(separator: ":").first.map(String.init) ?? "", full, entry)
}

extension AllCoreTests {
    /// Every option the save panel offers has to show up in the archive, not just
    /// be accepted. A setting that silently does nothing is exactly the bug no
    /// one should have to report: it is checked here on every build.
    struct CompressionOptionsTests {

        private func writeSample(into dir: URL) throws -> (url: URL, data: Data) {
            let data = sampleText(bytes: 320_000)
            let url = dir.appendingPathComponent("input.txt")
            try data.write(to: url)
            return (url, data)
        }

        @Test(arguments: WriteCase.all)
        func everyCombinationWritesWhatItSays(_ c: WriteCase) async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let sample = try writeSample(into: dir)
            let archive = dir.appendingPathComponent("out.\(c.format.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: archive,
                items: [.addFile(archivePath: "input.txt", diskPath: sample.url)],
                options: c.options)

            #expect(try archiveFormat(of: archive) == c.format.rawValue)

            let recorded = try recordedMethod(of: archive)
            #expect(recorded.name == c.recordedName, "7-Zip recorded \(recorded.full)")
            if c.stores {
                #expect(recorded.entry.packedSize >= recorded.entry.size, "stored, not compressed")
            } else {
                #expect(recorded.entry.packedSize < recorded.entry.size / 2,
                        "compressed to \(recorded.entry.packedSize) of \(recorded.entry.size) bytes")
            }

            // a tool that shares no code with 7-Zip reads the same method
            if c.format == .zip {
                let code = try zipMethods(archive)["input.txt"] ?? "none"
                let expected = ["Store": "stor", "Deflate": "def", "BZip2": "bzp2",
                                "LZMA": "lzma", "PPMd": "ppmd"][c.recordedName] ?? "?"
                #expect(code.hasPrefix(expected), "zipinfo says \(code)")
            }

            for engine in ZipReader.allCases {
                let out = dir.appendingPathComponent("out-\(engine.rawValue)")
                try await extractEverything(archive, with: engine, to: out)
                #expect(try Data(contentsOf: out.appendingPathComponent("input.txt")) == sample.data,
                        "read back through \(engine)")
            }
        }

        // zip, and BZip2 in either format, record no level anywhere, and a higher
        // level does not always make a smaller file: PPMd came out smaller at
        // level 1 than at 9. What must hold is that the level reaches the encoder,
        // so level 1 and level 9 do not write the same bytes.
        @Test(arguments: WriteCase.all.filter { $0.level == 1 && !$0.stores })
        func theLevelReachesTheEncoder(_ c: WriteCase) throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let sample = try writeSample(into: dir)
            func packedSize(atLevel level: UInt32) throws -> UInt64 {
                let url = dir.appendingPathComponent("L\(level).\(c.format.rawValue)")
                try SevenZipArchive.writeArchive(
                    destination: url,
                    items: [.addFile(archivePath: "input.txt", diskPath: sample.url)],
                    options: .init(format: c.format, level: level, method: c.method))
                return try recordedMethod(of: url).entry.packedSize
            }
            let fastest = try packedSize(atLevel: 1)
            let ultra = try packedSize(atLevel: 9)
            #expect(fastest != ultra, "levels 1 and 9 both wrote \(fastest) bytes")
        }

        // 7z writes down the encoder settings a level picked, so there the level
        // itself is checked. LZMA's dictionary is capped at the input size, which
        // leaves level 1's 256 KB (2^18) as the one that stands out.
        @Test func sevenZipRecordsTheSettingsALevelPicks() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let sample = try writeSample(into: dir)
            func recorded(_ method: CompressionOptions.Method, _ level: UInt32) throws -> String {
                let url = dir.appendingPathComponent("\(method.rawValue)-L\(level).7z")
                try SevenZipArchive.writeArchive(
                    destination: url,
                    items: [.addFile(archivePath: "input.txt", diskPath: sample.url)],
                    options: .init(format: .sevenZ, level: level, method: method))
                return try recordedMethod(of: url).full
            }
            #expect(try recorded(.lzma2, 1) == "LZMA2:18")
            #expect(try recorded(.lzma, 1) == "LZMA:18")
            for (level, order) in [(UInt32(1), "o4"), (3, "o5"), (5, "o6"), (7, "o16"), (9, "o32")] {
                let method = try recorded(.ppmd, level)
                #expect(method.split(separator: ":").dropFirst().first.map(String.init) == order,
                        "PPMd at level \(level) recorded \(method)")
            }
        }

        // The source stores its file and is in the other format, so neither the
        // old method nor the old format could pass for the new ones.
        @Test(arguments: WriteCase.all.filter { $0.level == 9 && !$0.stores })
        func saveAsCompressesCarriedOverEntriesWithEachMethod(_ c: WriteCase) throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let sample = try writeSample(into: dir)
            let other: CompressionOptions.Format = c.format == .zip ? .sevenZ : .zip
            let source = dir.appendingPathComponent("source.\(other.rawValue)")
            try SevenZipArchive.writeArchive(
                destination: source,
                items: [.addFile(archivePath: "input.txt", diskPath: sample.url)],
                options: .init(format: other, level: 0))

            let saved = dir.appendingPathComponent("saved.\(c.format.rawValue)")
            try SevenZipArchive.writeArchive(source: source, destination: saved, items: [], options: c.options)

            #expect(try archiveFormat(of: saved) == c.format.rawValue)
            let recorded = try recordedMethod(of: saved)
            #expect(recorded.name == c.recordedName, "the carried-over entry recorded \(recorded.full)")
        }
    }
}

/// Answers the password prompt, and counts how often it was asked.
private actor Prompts {
    private(set) var count = 0

    func answer(_ password: String) -> String {
        count += 1
        return password
    }
}
