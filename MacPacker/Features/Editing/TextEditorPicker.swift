//
//  TextEditorPicker.swift
//  MacPacker
//
//  Settings › General › "Edit files with": the known editors that are
//  installed, and any other app.
//

import AppKit
import Core
import SwiftUI

struct TextEditorPicker: View {
    @AppStorage(Keys.textEditor) private var chosen: String = ""

    /// The entry that asks for an app instead of being one.
    private static let other = "other"

    var body: some View {
        let listed = TextEditors.listed(
            chosen: chosen.isEmpty ? nil : chosen,
            systemDefault: TextEditorApps.systemDefault,
            isInstalled: TextEditorApps.isInstalled)
        Picker(selection: Binding(get: { TextEditorApps.current(chosen: chosen) }, set: { pick($0) })) {
            ForEach(listed, id: \.self) { id in
                Text(verbatim: TextEditorApps.name(of: id)).tag(id)
            }
            Divider()
            Text(.settingsEditorOther).tag(Self.other)
        } label: {
            // shown by the row's own text; VoiceOver reads it from here
            Text(.settingsEditFilesWith)
        }
        .labelsHidden()
    }

    private func pick(_ id: String) {
        if id == Self.other {
            if let app = chooseApp() { chosen = app }
        } else {
            chosen = id
        }
    }

    /// Any app, picked in Applications.
    private func chooseApp() -> String? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }
}
