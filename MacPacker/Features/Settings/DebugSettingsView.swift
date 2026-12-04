//
//  DebugSettings.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 25.09.25.
//
// Note: This is code only meant for development. Strings in here are not supposed to be translated.
//

import AppKit
import SwiftUI
import tb

struct DebugSettingsView: View {
    @Environment(\.openSettings) private var openSettings
    @EnvironmentObject var appState: AppState
    
    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top) {
                Text(verbatim: "Windows:")
                    .frame(width: 160, alignment: .trailing)
                
                VStack(alignment: .leading) {
                    Button {
                        WelcomeWindowController(appState: appState).show()
                    } label: {
                        Text(verbatim: "Show Welcome window")
                    }
                    Button {
                        appState.selectedSettingsTab = .about
                        openSettings()
                    } label: {
                        Text(verbatim: "Show About window")
                    }
                    Button {
                        QuickLookHarnessWindowController().show()
                    } label: {
                        Text(verbatim: "Open Quick Look Harness…")
                    }
                }
                .padding(.leading, 8)
                .toggleStyle(.checkbox)
                .frame(width: 240, alignment: .leading)
            }
            
            HStack(alignment: .top) {
                Text(verbatim: "Meta:")
                    .frame(width: 160, alignment: .trailing)
                
                VStack(alignment: .leading) {
                    HStack {
                        Text(verbatim: Bundle.main.bundlePath)
                            .help(Bundle.main.bundlePath)
                        
                        Button {
                            NSWorkspace.shared.open(Bundle.main.bundleURL.deletingLastPathComponent())
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                        }
                    }
                }
                .frame(width: 240, alignment: .leading)
            }

            HStack(alignment: .top) {
                Text(verbatim: "Logs:")
                    .frame(width: 160, alignment: .trailing)

                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        exportLogs()
                    } label: {
                        Text(verbatim: "Export Logs…")
                    }
                    Text(verbatim: "Saves this session's logs (notice level and above) as NDJSON you can send for diagnosis.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(width: 240, alignment: .leading)
            }
        }
        .padding()
    }

    private func exportLogs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MacPacker-logs.ndjson"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try tb.exportRecentLogs(since: Date(timeIntervalSinceNow: -24 * 60 * 60), to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not export logs"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}
