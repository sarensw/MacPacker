//
//  StringCatalogTests.swift
//  Modules
//
//  The packages have no string catalog of their own: they read the app's, the
//  one POEditor translates and the app, Finder and Quick Look all carry.
//

import Testing
import Foundation

extension AllCoreTests {

    struct StringCatalogTests {

        /// Every string the packages show is read from the app's catalog by an
        /// id it has. A catalog of their own never reached the translators, and
        /// an id the app's lacks would read English in every language.
        @Test func thePackagesReadTheAppCatalog() throws {
            let repo = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            struct Catalog: Decodable { let strings: [String: AnyDecodable] }
            struct AnyDecodable: Decodable {}
            let ids = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: repo.appending(path: "MacPacker/Localizable.xcstrings"))).strings.keys

            var read = 0
            for module in ["Core", "ArchiveUI"] {
                let files = FileManager.default.enumerator(at: repo.appending(path: "Modules/Sources/\(module)"), includingPropertiesForKeys: nil)?
                    .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
                for file in files {
                    let code = try String(contentsOf: file, encoding: .utf8)
                    let byID = code.matches(of: /String\(localized: "(\w+)", defaultValue: "/)
                    #expect(code.matches(of: /localized: "/).count == byID.count,
                            "\(file.lastPathComponent) reads a string by its text, not from the app's catalog")
                    for match in byID {
                        #expect(ids.contains(String(match.1)), "\(match.1), in \(file.lastPathComponent), is not in the app's catalog")
                    }
                    read += byID.count
                }
            }
            #expect(read > 0, "no string found to check")
        }
    }
}
