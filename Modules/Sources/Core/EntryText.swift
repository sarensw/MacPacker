//
//  EntryText.swift
//  Modules
//
//  The text in an entry's cells, the same in the archive window and in Quick
//  Look.
//

import Foundation

/// How the archive window and the Quick Look preview write an entry's size,
/// date and permissions. One formatter for both, so an entry reads the same in
/// each: before, the preview left a file of zero bytes empty where the window
/// said "0 bytes" (#251 B11).
public enum EntryText {
    /// The size of a file, or of an archive inside the archive. A folder has
    /// none of its own to show, and neither has the `..` row.
    public static func size(of item: ArchiveItem, packed: Bool) -> String {
        guard item.type == .file || item.type == .archive else { return "" }
        return size(packed ? item.compressedSize : item.uncompressedSize)
    }

    /// `512000` reads "512 KB": steps of 1000, as Finder counts, without
    /// decimals below a gigabyte. Zero reads "0 bytes"; less than zero, nothing.
    public static func size(_ bytes: Int) -> String {
        size(Int64(bytes))
    }

    public static func size(_ bytes: Int64) -> String {
        guard bytes >= 0 else { return "" }

        let suffixes = ["bytes", "KB", "MB", "GB", "TB", "PB", "EB", "ZB", "YB"]
        let k: Double = 1000
        let value = Double(bytes)
        let exponent = value == 0 ? 0 : floor(log(value) / log(k))

        let formatter = NumberFormatter()
        formatter.maximumFractionDigits = exponent < 3 ? 0 : 1
        formatter.numberStyle = .decimal
        let number = formatter.string(from: NSNumber(value: value / pow(k, exponent))) ?? "Unknown"
        return "\(number) \(suffixes[Int(exponent)])"
    }

    /// Today and yesterday by name with the time, as Finder writes them; any
    /// other day as a medium date with a short time. By the calendar day: an
    /// entry from shortly before midnight is yesterday's, not "10 minutes ago".
    public static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }

    /// As `ls -l` writes them, `-rw-r--r--`, setuid, setgid and sticky bits
    /// included: libc's `strmode`, which `ls` uses. The engines mostly hand
    /// the permission bits alone; without a type, they read as a file's.
    public static func permissions(_ mode: Int) -> String {
        let typed = mode & Int(S_IFMT) == 0 ? mode | Int(S_IFREG) : mode
        var text = [CChar](repeating: 0, count: 12)
        strmode(Int32(truncatingIfNeeded: typed), &text)
        // the eleventh character is the one `ls` puts its `@` or `+` in
        return String(decoding: text.prefix(10).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
