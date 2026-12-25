import StoreKit
import SwiftUI

@MainActor @Observable
final class Access {
    static let annual = "com.cordrogue.porthole.annual"
    static let lifetime = "com.cordrogue.porthole.lifetime"
    static let identifiers = [annual, lifetime]
    private(set) var active: Set<String> = []
    var unlimited: Bool { !active.isEmpty }

    func refresh() async {
        var purchases = Set<String>()
        for await result in Transaction.currentEntitlements {
            guard case .verified(let item) = result, Self.identifiers.contains(item.productID),
                  item.revocationDate == nil, !item.isUpgraded else { continue }
            purchases.insert(item.productID)
        }
        active = purchases
    }

    func observe() async {
        for await result in Transaction.updates {
            guard case .verified(let item) = result, Self.identifiers.contains(item.productID) else { continue }
            await refresh()
            await item.finish()
        }
    }
}

struct Plans: View {
    @Environment(Session.self) private var session
    @Environment(\.purchase) private var purchase
    @Environment(\.dismiss) private var dismiss
    @State private var products: [Product] = []
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("The sample workspace is free. Each free connection to your computer lasts one hour. Upgrade to keep working without a session limit.")
                }
                if session.access.unlimited {
                    Section("Your access") {
                        Text(session.access.active.contains(Access.lifetime) ? "Lifetime access" : "Annual subscription active")
                    }
                } else {
                    Section {
                        ForEach(products) { product in
                            Button {
                                Task { await buy(product) }
                            } label: {
                                LabeledContent(product.id == Access.annual ? "Annual" : "Lifetime",
                                               value: product.id == Access.annual ? "\(product.displayPrice) / year" : "\(product.displayPrice) once")
                            }
                        }
                        if products.isEmpty && message == nil { ProgressView("Checking the App Store") }
                        if products.count < 2 && message != nil {
                            Button("Reload plans") { Task { await load() } }
                        }
                    } header: { Text("Unlimited sessions") } footer: {
                        Text("Annual access renews automatically each year unless canceled at least 24 hours before renewal. Lifetime access is a one-time purchase.")
                    }
                }
                if let message { Text(message).foregroundStyle(.secondary) }
                Section {
                    Button("Restore purchases") {
                        Task {
                            busy = true
                            defer { busy = false }
                            do {
                                try await AppStore.sync()
                                await session.access.refresh()
                                message = session.access.unlimited ? "Purchases restored." : "No current purchases found."
                            } catch { message = error.localizedDescription }
                        }
                    }
                    Link("Manage subscription", destination: URL(string: "https://apps.apple.com/account/subscriptions")!)
                    Link("Privacy policy", destination: URL(string: "https://cordrogue.github.io/porthole/privacy.html")!)
                    Link("Terms of use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                }
            }
            .disabled(busy)
            .navigationTitle("Porthole Unlimited")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await load() }
        }
        #if os(visionOS)
        .frame(width: 640, height: 650)
        #endif
    }

    private func load() async {
        message = nil
        await session.access.refresh()
        do {
            products = try await Product.products(for: Access.identifiers).sorted { $0.id < $1.id }
            if products.count < 2 { message = "Some plans are unavailable. You can still use free sessions." }
        } catch { message = error.localizedDescription }
    }

    private func buy(_ product: Product) async {
        busy = true
        defer { busy = false }
        do {
            switch try await purchase(product) {
            case .success(.verified(let item)):
                await session.access.refresh()
                await item.finish()
                message = nil
            case .success(.unverified): message = "The App Store could not verify this purchase."
            case .pending: message = "Waiting for purchase approval."
            case .userCancelled: break
            @unknown default: message = "Try restoring your purchases."
            }
        } catch { message = error.localizedDescription }
    }
}
