//
//  ContentView.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 01.08.23.
//

import AppKit
import ArchiveUI
import Core
import SwiftUI

struct ContentView: View {
    // settings
    @AppStorage(Keys.settingBreadcrumbPosition) var breadcrumbPosition: BreadcrumbPosition = .bottom
    
    // environment
    @Environment(\.openWindow) var openWindow
    @Environment(\.fileDragOverWindow) private var fileDragOverWindow
    @EnvironmentObject var archiveState: ArchiveState
    
    @State private var showPasswordSheet: Bool = false
    @State private var passwordContinuation: CheckedContinuation<String?, Never>?
    /// The request the sheet is currently answering, so it can name the archive
    /// and say that the previous attempt was rejected.
    @State private var passwordRequest: ArchivePasswordRequest?

    var body: some View {
        VStack(spacing: 0) {
            if !archiveState.changedInEditor.isEmpty {
                EditedElsewhereBar(state: archiveState)

                Divider()
                    .frame(height: 1)
                    .background(.quinary)
            }

            if breadcrumbPosition == .top {
                if let selectedItem = archiveState.selectedItem {
                    BreadcrumbView(for: selectedItem)
                }
                
                Divider()
                    .frame(height: 1)
                    .background(.quinary)
            }
            
            ArchiveView()
            
            if breadcrumbPosition == .bottom {
                if let selectedItem = archiveState.selectedItem {
                    Divider()
                        .frame(height: 1)
                        .background(.quinary)
                    
                    BreadcrumbView(for: selectedItem)
                }
            }
            
            Divider()
                .frame(height: 1)
                .background(.quinary)
            
            StatusBarView()
        }
        // The breadcrumb and the status bar take no file, but a drag over them
        // is still over the window: told when it leaves, the window takes its
        // card over the toolbar down (#251 G2).
        .onDrop(of: [.fileURL], delegate: WindowDragTracker(fileDrag: fileDragOverWindow))
        .toolbar {
            ArchiveContentToolbarView(
                archiveState: archiveState
            )
        }
        .searchable(text: Binding(
            get: { archiveState.searchText },
            set: { archiveState.search($0) }
        ))
        .onAppear {
            if self.archiveState.passwordProvider == nil {
                let passwordProvider: ArchivePasswordUserProvider = { request in

                    await withCheckedContinuation { continuation in
                        Task { @MainActor in
                            self.passwordContinuation = continuation
                            self.passwordRequest = request
                            self.showPasswordSheet = true
                        }
                    }
                }
                
                self.archiveState.passwordProvider = passwordProvider
            }
        }
        // A failed open ends in reset(), so the window falls back to its empty
        // state: without this the user's drag or double-click just appears to do
        // nothing. Extraction failures are deliberately not shown here — the
        // progress window already reports those.
        .alert(
            .errorOpenArchive,
            isPresented: Binding(
                get: { archiveState.openError != nil },
                set: { presented in
                    if !presented { archiveState.clearOpenError() }
                }
            ),
            presenting: archiveState.openError
        ) { _ in
            Button(.commonOk, role: .cancel) { }
        } message: { reason in
            Text(verbatim: reason)
        }
        // A failed or refused save has no other surface either: the status bar
        // just stops, and the window looks saved.
        .alert(
            Text(.errorSaveFailed),
            isPresented: Binding(
                get: { archiveState.saveError != nil },
                set: { presented in
                    if !presented { archiveState.clearSaveError() }
                }
            ),
            presenting: archiveState.saveError
        ) { _ in
            Button(.commonOk, role: .cancel) { }
        } message: { reason in
            Text(verbatim: reason)
        }
        .sheet(isPresented: $showPasswordSheet) {
            PasswordView(
                request: passwordRequest,
                onSubmit: { password in
                    passwordContinuation?.resume(returning: password)
                    passwordContinuation = nil
                    showPasswordSheet = false
                },
                onCancel: {
                    passwordContinuation?.resume(returning: nil)
                    passwordContinuation = nil
                    showPasswordSheet = false
                }
            )
            .frame(width: 366)
        }
        .navigationTitle(archiveState.hasArchive == false ? Constants.appName : archiveState.name!)
        .navigationSubtitle(Text(verbatim: "\(archiveState.hasPendingChanges ? String(localized: .archiveBrowseEdited) + " • " : "")\(archiveState.url == nil ? "" : archiveState.url!.deletingLastPathComponent().path + "/")"))
        .environmentObject(archiveState)
    }
}

/// Follows a file dragged over the parts of the window that take none.
private struct WindowDragTracker: DropDelegate {
    let fileDrag: @MainActor (ArchiveFileDrag) -> Void

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) }
    func dropEntered(info: DropInfo) { fileDrag(.entered) }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .forbidden) }
    func dropExited(info: DropInfo) { fileDrag(.exited) }
    func performDrop(info: DropInfo) -> Bool { false }
}
