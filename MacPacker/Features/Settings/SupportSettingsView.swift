//
//  SupportSettingsView.swift
//  MacPacker
//
//  Created by Stephan Arenswald on 04.12.26.
//

import SwiftUI
#if STORE
import StoreKit
import tb

private let log = tb.Logger(subsystem: "app.MacPacker", category: "donation")
#endif

/// Where users donate. The App Store build takes donations only as in-app
/// purchases, as App Review asks; the other build links to the donation sites.
struct SupportSettingsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Text(.supportIntro(Constants.appName))
                .fixedSize(horizontal: false, vertical: true)

            #if STORE
            InAppSupportView()
            #else
            HStack(spacing: 8) {
                donationLink("BuyMeCoffee", name: "Buy Me a Coffee", url: "https://www.buymeacoffee.com/sarensw")
                donationLink("Paypal", name: "PayPal", url: "https://www.paypal.com/donate/?hosted_button_id=KM8GA7MJMYNQN")
                donationLink("KoFi", name: "Ko-fi", url: "https://ko-fi.com/sarensw")
                Link(destination: URL(string: "https://github.com/sponsors/sarensw")!) {
                    // GitHub has no button image: its mark on GitHub's dark, #24292F
                    Label { Text(verbatim: "GitHub Sponsors") } icon: { Image("github.fill") }
                        .font(.system(size: 12, weight: .semibold))
                        .fixedSize()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(height: 32)
                        .background(Color(red: 36 / 255, green: 41 / 255, blue: 47 / 255), in: .rect(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
            #endif
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    #if !STORE
    private func donationLink(_ image: String, name: String, url: String) -> some View {
        Link(destination: URL(string: url)!) {
            Image(image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: 32)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(verbatim: name))
    }
    #endif
}

#if STORE
/// The App Store build's donations: in-app purchases whose names, descriptions
/// and prices come from App Store Connect. Neither unlocks anything.
enum Donation {
    /// An auto-renewable subscription, renewed every year.
    static let yearly = "com.sarensx.MacPacker.donation.yearly"
    /// A consumable, bought as many times at once as the stepper says.
    static let coffee = "com.sarensx.MacPacker.donation.coffee"
    /// Whether the status bar shows the coffee mug while the yearly support runs.
    static let badgeKey = "showsSupportBadge"

    static let manageSubscriptionsURL = URL(string: "itms-apps://apps.apple.com/account/subscriptions")!

    /// Whether the yearly support runs, from `currentEntitlementTask(for: yearly)`.
    static func isSupporting(_ state: EntitlementTaskState<VerificationResult<StoreKit.Transaction>?>) -> Bool {
        if case .verified? = state.value ?? nil { return true }
        return false
    }

    /// Finishes the donations that complete outside the Support tab: renewals,
    /// purchases approved later (Ask to Buy) or cut off by a quit. StoreKit
    /// wants this listener from launch on.
    static func finishTransactions() {
        Task.detached {
            for await update in StoreKit.Transaction.updates {
                let transaction = update.unsafePayloadValue
                await transaction.finish()
                log.info("Donation finished later", context: ["product": transaction.productID])
            }
        }
    }
}

private struct InAppSupportView: View {
    @Environment(\.purchase) private var purchase
    @AppStorage(Donation.badgeKey) private var showsBadge = true

    @State private var products: [String: Product] = [:]
    @State private var isUnavailable = false
    @State private var isSupporting = false
    @State private var coffees = 1
    @State private var isPurchasing = false
    @State private var isThanked = false

    var body: some View {
        VStack(alignment: .leading) {
            if isUnavailable {
                Text(.supportStoreUnavailable)
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .top, spacing: 24) {
                    yearlyColumn
                    Divider()
                    oneTimeColumn
                }
                .fixedSize(horizontal: false, vertical: true)
                .disabled(isPurchasing)
            }
        }
        .task { await load() }
        .currentEntitlementTask(for: Donation.yearly) { isSupporting = Donation.isSupporting($0) }
    }

    private var yearlyColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(.supportYearlyTitle)
                .font(.title3)
                .foregroundStyle(.secondary)

            if let product = products[Donation.yearly] {
                productRow(product, symbol: "mug.fill") {
                    if isSupporting {
                        thanks
                    } else {
                        Button {
                            buy(product)
                        } label: {
                            Text(.supportPerYear(product.displayPrice))
                        }
                    }
                }
            }

            if isSupporting {
                Link(.supportManageSubscription, destination: Donation.manageSubscriptionsURL)
            } else {
                Button(.supportRestorePurchases) { restore() }
                    .buttonStyle(.link)
            }

            HStack {
                // App Review wants a terms link next to a subscription
                Link(.commonTerms, destination: Constants.termsURL)
                Link(.commonPrivacy, destination: Constants.privacyURL)
            }
            .font(.footnote)

            Toggle(.supportBadgeToggle, isOn: isSupporting ? $showsBadge : .constant(false))
                .toggleStyle(.checkbox)
                .disabled(!isSupporting)
                .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var oneTimeColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(.supportOneTimeTitle)
                .font(.title3)
                .foregroundStyle(.secondary)

            if let product = products[Donation.coffee] {
                productRow(product, symbol: "cup.and.saucer.fill") {
                    HStack {
                        // StoreKit sells at most 10 at once: for 11 it shows no payment sheet and never answers
                        Stepper(value: $coffees, in: 1...10) {
                            Text(verbatim: "× \(coffees.formatted())")
                                .monospacedDigit()
                        }
                        .accessibilityLabel(Text(.supportCoffeeCount))
                        Button {
                            buy(product, options: [.quantity(coffees)])
                        } label: {
                            // the App Store's own format, as on the yearly button: Text(_:format:) would use the Mac's region
                            Text(verbatim: (product.price * Decimal(coffees)).formatted(product.priceFormatStyle))
                                .monospacedDigit()
                        }
                    }
                }
            }

            if isThanked {
                thanks
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var thanks: some View {
        Label {
            Text(.supportThanks)
        } icon: {
            Image(systemName: "heart.fill")
                .foregroundStyle(.red)
        }
    }

    private func productRow<Action: View>(_ product: Product, symbol: String, @ViewBuilder action: () -> Action) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
                .frame(width: 56, height: 56)
                .background(.fill.tertiary, in: .rect(cornerRadius: 12))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: product.displayName)
                    .font(.headline)
                Text(verbatim: product.description)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                action()
                    .padding(.top, 6)
            }
        }
    }

    private func load() async {
        do {
            let loaded = try await Product.products(for: [Donation.yearly, Donation.coffee])
            products = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
            isUnavailable = loaded.isEmpty
            log.info("Donations loaded", context: ["count": "\(loaded.count)"])
        } catch {
            isUnavailable = true
            log.error("Donations not loaded", context: ["error": "\(error)"])
        }
    }

    private func buy(_ product: Product, options: Set<Product.PurchaseOption> = []) {
        isPurchasing = true
        Task {
            defer { isPurchasing = false }
            do {
                if case .success(let verification) = try await purchase(product, options: options) {
                    // ponytail: a donation unlocks nothing, so an unverified one is finished as well
                    await verification.unsafePayloadValue.finish()
                    if product.type == .consumable { isThanked = true }
                    log.info("Donation finished", context: ["product": product.id])
                }
            } catch {
                log.error("Donation failed", context: ["product": product.id, "error": "\(error)"])
            }
        }
    }

    private func restore() {
        Task {
            do {
                try await AppStore.sync()
            } catch {
                log.error("Restore failed", context: ["error": "\(error)"])
            }
        }
    }
}
#endif
