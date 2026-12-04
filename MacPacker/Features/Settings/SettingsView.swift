//
//  PreferencesView.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 02.12.23.
//

import Foundation
import SwiftUI

enum SettingsViewTab: Int, CaseIterable, Identifiable {
    case general
    case formats
    case advanced
    case permissions
    case integration
    case support
    case about
    case debug
    
    var id: Int { self.rawValue }
}

struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    
    var body: some View {
        VStack {
            TabView(selection: $state.selectedSettingsTab) {
                GeneralSettingsView()
                    .tabItem {
                        Image(systemName: "gear")
                        Text(.settingsGeneral)
                    }
                    .tag(SettingsViewTab.general)
                
                FormatSettingsView()
                    .tabItem {
                        Image(systemName: "doc.badge.gearshape")
                        Text(.settingsArchiveFormats)
                    }
                    .tag(SettingsViewTab.formats)
                
                AdvancedSettingsView()
                    .tabItem {
                        Image(systemName: "exclamationmark.octagon")
                        Text(.settingsAdvanced)
                    }
                    .tag(SettingsViewTab.advanced)
                
                PermissionsSettingsView()
                    .tabItem {
                        Image(systemName: "lock.shield")
                        Text(.columnPermissions)
                    }
                    .tag(SettingsViewTab.permissions)
                
                IntegrationSettingsView()
                    .tabItem {
                        Image(systemName: "puzzlepiece.extension")
                        Text(.settingsExtensions)
                    }
                    .tag(SettingsViewTab.integration)
                
                SupportSettingsView()
                    .tabItem {
                        Image(systemName: "heart")
                        Text(.settingsSupport)
                    }
                    .tag(SettingsViewTab.support)
                
                AboutSettingsView()
                    .tabItem {
                        Image(systemName: "info.circle")
                        Text(.settingsAbout)
                    }
                    .tag(SettingsViewTab.about)
                
                #if DEBUG
                DebugSettingsView()
                    .tabItem {
                        Image(systemName: "ant")
                        Text(verbatim: "Debug")
                    }
                    .tag(SettingsViewTab.debug)
                #endif
            }
        }
        .frame(width: 640)
        .onAppear {
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }
}

#Preview {
    SettingsView()
}
