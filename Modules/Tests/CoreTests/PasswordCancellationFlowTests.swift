//
//  PasswordCancellationFlowTests.swift
//  CoreTests
//

import Foundation
import Testing
import Swift7zip
@testable import Core

/// Answers a wrong first attempt and cancels the retry, matching the flow in
/// which the user sees the "incorrect password" prompt and then clicks Cancel.
private actor RetryThenCancel {
    private(set) var attempts = 0

    func answer() -> String? {
        attempts += 1
        return attempts == 1 ? "definitely-wrong" : nil
    }
}

@Suite("Password cancellation flow")
@MainActor
struct PasswordCancellationFlowTests {
    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PasswordCancellationFlow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// This exercises cancellation reporting, not a format-specific archive
    /// quirk. The production writer creates a real header-encrypted 7z in a
    /// temporary directory; no archive is added to the repository.
    private func encryptedHeaderArchive(in directory: URL) throws -> URL {
        let archive = directory.appendingPathComponent("encrypted-\(UUID().uuidString).7z")
        try SevenZipArchive.writeArchive(
            destination: archive,
            items: [.addData(archivePath: "secret.txt", data: Data("secret".utf8))],
            options: .init(format: .sevenZ, password: "password", encryptFileNames: true)
        )
        return archive
    }

    @Test func cancellingTheRetryOnOpenDoesNotShowAnOpenError() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = try encryptedHeaderArchive(in: directory)
        let answers = RetryThenCancel()

        let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
        state.passwordProvider = { _ in await answers.answer() }

        state.open(url: archive)
        try await state.openTask?.value

        #expect(state.openError == nil, "Cancel must not present \"Could not open archive\"")
        #expect(state.error == nil, "Cancel must not leave a password-cancelled error behind")
    }

    @Test func cancellingWhileOpeningAFileDoesNotShowAnError() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("encrypted-\(UUID().uuidString).zip")
        try SevenZipArchive.writeArchive(
            destination: archive,
            items: [.addData(archivePath: "secret.txt", data: Data("secret".utf8))],
            options: .init(format: .zip, password: "password")
        )
        let answers = RetryThenCancel()

        let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
        state.passwordProvider = { _ in await answers.answer() }
        state.open(url: archive)
        try await state.openTask?.value
        let file = try #require(state.childItems?.first { $0.name == "secret.txt" })

        state.open(item: file)
        for _ in 0..<200 where await answers.attempts < 2 {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(await answers.attempts == 2, "the retry prompt was not cancelled")
        for _ in 0..<200 where state.isBusy {
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(state.error == nil, "Cancel must not report an error while opening a file")
        #expect(state.openError == nil)
    }

    @Test func cancellingTheRetryInsideANestedArchiveDoesNotShowAnError() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let inner = try encryptedHeaderArchive(in: directory)
        let outer = directory.appendingPathComponent("outer-\(UUID().uuidString).zip")
        try SevenZipArchive.writeArchive(
            destination: outer,
            items: [.addFile(archivePath: inner.lastPathComponent, diskPath: inner)],
            options: .init(format: .zip)
        )
        let answers = RetryThenCancel()

        let state = ArchiveState(catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip())
        state.open(url: outer)
        try await state.openTask?.value
        let nested = try #require(state.childItems?.first { $0.name == inner.lastPathComponent })
        state.passwordProvider = { _ in await answers.answer() }

        try await state.openInPlace(item: nested)

        #expect(state.error == nil, "Cancel must not report an error for the nested open")
        #expect(state.openError == nil)
        #expect(nested.children == nil, "the cancelled nested archive should stay closed")
    }
}
