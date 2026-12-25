import SwiftUI

struct AboutPorthole: View {
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""

    var body: some View {
        List {
            Section("Porthole · Build \(build)") {
                Link("Privacy policy", destination: URL(string: "https://cordrogue.github.io/porthole/privacy.html")!)
                Link("Source for build \(build)", destination: URL(string: "https://github.com/cordrogue/porthole/tree/build-\(build)")!)
                Link("Project and support", destination: URL(string: "https://github.com/cordrogue/porthole")!)
            }
            Section {
                Text("© 2026 Porthole contributors. You may modify and redistribute this software under GPL version 3 with the App Store exception. It comes without warranty to the extent permitted by law.")
                NavigationLink("GNU GPL and App Store exception") {
                    LicenseText(file: "LICENSE").navigationTitle("License")
                }
                NavigationLink("Moonlight, ENet and nanors") {
                    LicenseText(file: "NOTICE.txt").navigationTitle("Acknowledgments")
                }
            }
        }
        .navigationTitle("About Porthole")
    }
}

private struct LicenseText: View {
    let file: String
    @State private var contents = ""

    var body: some View {
        ScrollView {
            Text(verbatim: contents).textSelection(.enabled).padding()
        }
        .task {
            if let url = Bundle.main.url(forResource: file, withExtension: nil),
               let text = try? String(contentsOf: url, encoding: .utf8) {
                contents = text
            } else {
                contents = "See https://github.com/cordrogue/porthole for the full license and notices."
            }
        }
    }
}
