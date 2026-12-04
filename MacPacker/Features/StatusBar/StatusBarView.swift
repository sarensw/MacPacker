//
//  StatusBarView.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 06.02.26.
//

import Core
#if STORE
import StoreKit
#endif
import SwiftUI

struct StatusBarView: View {
    @Environment(\.openURL) var openURL
    @EnvironmentObject var archiveState: ArchiveState
    #if STORE
    @AppStorage(Donation.badgeKey) private var showsSupportBadge = true
    @State private var isSupporting = false
    #endif
    
    var typeName: String? {
        if let comp = archiveState.compositionType {
            return comp.name
        }
        if let type = archiveState.type {
            return type.name
        }
        return nil
    }
    
    var body: some View {
        HStack(alignment: .center) {
            if archiveState.hasArchive == false {
                HStack(spacing: 4) {
                    Button {
                        guard let gitHubURL = URL(string: Constants.gitHubLink) else {
                            fatalError("Expected a valid URL")
                        }
                        
                        openURL(gitHubURL)
                    } label: {
                        Image("github.fill")
                        Text(.feedbackStar)
                    }
                    .controlSize(.small)
                    
                    #if STORE
                    Button {
                        guard let writeReviewURL = URL(string: Constants.appStoreReviewLink) else {
                            fatalError("Expected a valid URL")
                        }

                        openURL(writeReviewURL)
                    } label: {
                        Image(systemName: "star")
                        Text(.feedbackReview)
                    }
                    .controlSize(.small)
                    #endif
                    
                    Button {
                        guard let twitterURL = URL(string: Constants.twitterLink) else {
                            fatalError("Expected a valid URL")
                        }
                        
                        openURL(twitterURL)
                    } label: {
                        Image("x-twitter")
                        Text(.feedbackFollow)
                    }
                    .controlSize(.small)
                    
                    Button {
                        openURL(Constants.discordURL)
                    } label: {
                        Image("discord")
                        Text(.feedbackJoin)
                    }
                    .controlSize(.small)
                    
                    Button {
                        guard let translateURL = URL(string: Constants.translateLink) else {
                            fatalError("Expected a valid URL")
                        }
                        
                        openURL(translateURL)
                    } label: {
                        Image(systemName: "flag")
                        Text(.feedbackTranslate)
                    }
                    .controlSize(.small)
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if let dropHint = archiveState.dropHint {
                        Text(verbatim: text(for: dropHint))
                        Spacer()
                    } else if archiveState.isBusy {
                        // a save can't be stopped halfway (#251 G6)
                        if !archiveState.isSaving {
                            CancelEngineActionButtonView() {
                                archiveState.cancelCurrentOperation()
                            }
                        }
                        
                        ProgressView()
                            .scaleEffect(0.4)
                            .frame(height: 14)
                            .progressViewStyle(.circular)
                        
                        Text(verbatim: "\(archiveState.statusText ?? "")")
                        
                        if let progress = archiveState.progress {
                            Text(verbatim: "\(progress)%")
                                .padding(.leading, 4)
                        }
                        
                        Spacer()
                    } else {
                        Text(.commonItemCount(archiveState.itemCount))
                        if let uncompressedSize = archiveState.uncompressedSize {
                            Text(verbatim: " • \(EntryText.size(uncompressedSize))")
                        }

                        Spacer()
                        
                        if archiveState.selectedItems.count == 0 {
                            Text(verbatim: "\(typeName ?? "")")
                            if let isEncrypted = archiveState.isEncrypted, isEncrypted {
                                Text(verbatim: " • ")
                                Image(systemName: "lock.fill")
                            }
                        } else {
                            Text(.commonSelectedCount(archiveState.selectedItems.count))
                            Text(verbatim: " • ")
                            Text(verbatim: "\(EntryText.size(archiveState.selectedItems.reduce(into: 0) { $0 += $1.uncompressedSize }))")
                        }
                    }
                }
                .fontWeight(.light)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }

            #if STORE
            // the yearly support's thank-you, see Settings › Support
            if isSupporting && showsSupportBadge {
                Image(systemName: "mug.fill")
                    .foregroundStyle(.secondary)
                    .help(Text(.supportThanks))
                    .accessibilityLabel(Text(.supportThanks))
            }
            #endif
        }
        .padding(.windowSafeHorizontal)
        .frame(height: 27)
        #if STORE
        .currentEntitlementTask(for: Donation.yearly) { isSupporting = Donation.isSupporting($0) }
        #endif
    }

    /// Where a file dragged over the window goes, or why it can't (#251 G2).
    private func text(for hint: ArchiveDropHint) -> String {
        switch hint {
        case .addInto(let names):
            String(localized: .commonAddToNamed(names.isEmpty ? archiveState.name ?? "" : names.joined(separator: " › ")))
        case .cantChange(let name):
            String(localized: .archiveDropCantChange(name))
        case .needsPassword(let name):
            String(localized: .archiveDropNeedsPassword(name))
        case .opening(let name):
            String(localized: .archiveDropOpening(name))
        }
    }
}
