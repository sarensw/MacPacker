//
//  FolderWatcher.swift
//  Modules
//
//  Tells when something in a folder changes on disk, through FSEvents: a
//  file written in place (VS Code) or replaced by a new one (CotEditor,
//  TextEdit) alike.
//

import CoreServices
import Foundation

/// Calls `changed` on the main actor each time something in `folder`, or
/// below it, changes. Watches until it is released.
final class FolderWatcher {
    private let stream: FSEventStreamRef

    init?(_ folder: URL, changed: @escaping @MainActor @Sendable () -> Void) {
        // the stream keeps the handler until it is released
        let handler = Unmanaged.passRetained(Handler(changed))
        var context = FSEventStreamContext(
            version: 0,
            info: handler.toOpaque(),
            retain: nil,
            release: { info in info.map { Unmanaged<Handler>.fromOpaque($0).release() } },
            copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
            // delivered on the main queue, set below
            MainActor.assumeIsolated { handler.changed() }
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [folder.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer))
        else {
            handler.release()
            return nil
        }
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
        self.stream = stream
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private final class Handler: Sendable {
        let changed: @MainActor @Sendable () -> Void
        init(_ changed: @escaping @MainActor @Sendable () -> Void) { self.changed = changed }
    }
}
