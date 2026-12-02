//
//  ArchiveItem.swift
//  MacPackerCore
//
//  Created by Stephan Arenswald on 06.11.25.
//

import AppKit
import Foundation
import UniformTypeIdentifiers

public enum ArchiveItemType: Comparable, Codable {
    case file
    case directory
    case root
    case archive
    case virtual
    case unknown
}

public class ArchiveItem: Identifiable, Hashable, @unchecked Sendable {
    public let id: UUID = UUID()
    
    public let index: UInt32?
    public var name: String // "file1"
    public let virtualPath: String? // "folder/file1"
    public let type: ArchiveItemType
    public var ext: String
    public var icon: NSImage?
    
    // properties
    public let compressedSize: Int
    public let uncompressedSize: Int
    public let modificationDate: Date?
    public let posixPermissions: Int?
    /// Where it is on disk, added but not saved yet: it isn't in the archive to
    /// be read from there. Nil for an entry of the archive.
    public let diskURL: URL?
    /// A link added but not saved yet: an entry of its own, whatever it points
    /// at, so nothing opens below it. Not told of an entry of the archive.
    public let isUnsavedLink: Bool
    
    // hierarchy
    public var parent: UUID?
    /// `children` is null iin case the item is a file. If the item is an archive, then
    /// it is null unless it was unfolded and added to the hierarchy already. This way
    /// we can easily distinguish if a nested archive still needs to be extracted or not.
    public private(set) var children: [UUID]? = nil
    
    /// A real directory entry, or a folder `ArchiveLoader.buildTree` had to
    /// synthesize because the archive carries no entry for it.
    public var isFolder: Bool { type == .directory || type == .virtual }

    /// Whether Finder hides it: a name that starts with a dot, like
    /// `.DS_Store`, or `Icon\r`, the invisible file that holds a folder's
    /// custom icon. The sidecars of `__MACOSX/` and `._name` never get this
    /// far: the engines fold them onto the files they describe.
    public var isHidden: Bool { name.hasPrefix(".") || name == "Icon\r" }

    // The following are only relevant if this is a nested archive
    // that can be opened
    public private(set) var url: URL? = nil
    public private(set) var archiveTypeId: String? = nil
    
    public init(
        index: UInt32? = nil,
        name: String,
        virtualPath: String? = nil,
        type: ArchiveItemType,
        parent: UUID? = nil,
        compressedSize: Int? = nil,
        uncompressedSize: Int? = nil,
        modificationDate: Date? = nil,
        posixPermissions: Int? = nil,
        diskURL: URL? = nil,
        isUnsavedLink: Bool = false
    ) {
        self.name = name
        self.type = type
        self.parent = parent
        self.virtualPath = virtualPath
        self.compressedSize = compressedSize ?? -1
        self.uncompressedSize = uncompressedSize ?? -1
        self.modificationDate = modificationDate
        self.posixPermissions = posixPermissions
        self.diskURL = diskURL
        self.isUnsavedLink = isUnsavedLink
        self.index = index
        self.ext = ""
        
        if type != .directory {
            self.ext = getExtension(name: name)
        }
        if type == .directory {
            self.children = []
        }
    }
    
    private func getExtension(name: String) -> String {
        guard let lastDotIndex = name.lastIndex(of: ".") else {
            return ""
        }
        
        if lastDotIndex == name.startIndex {
            return ""
        }
        
        let extensionStartIndex = name.index(after: lastDotIndex)
        return String(name[extensionStartIndex...])
    }
    
    func addChild(_ id: UUID) {
        if children == nil {
            children = []
        }
        children!.append(id)
    }

    func removeChild(_ id: UUID) {
        children?.removeAll { $0 == id }
    }

    /// An archive inside, back to not opened: what it holds is unknown again.
    func close() {
        children = nil
        url = nil
        archiveTypeId = nil
    }
    
    public static func == (lhs: ArchiveItem, rhs: ArchiveItem) -> Bool {
        return lhs.id == rhs.id
    }
    
    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
    
    public func set(
        url: URL,
        typeId: String
    ) {
        self.url = url
        self.archiveTypeId = typeId
    }
    
    public func set(
        name: String
    ) {
        self.name = name
    }
}
