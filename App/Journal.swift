import Observation
import SwiftUI

/// A small log of what the app did, for finding out why something went wrong.
/// It never records typed text, dictated words, keys or window titles.
@MainActor @Observable
final class Journal {
    #if os(visionOS)
    private static let device = "vision"
    #else
    private static let device = "phone"
    #endif
    private(set) var lines: [String] = []
    @ObservationIgnored var onLine: ((String) -> Void)?
    @ObservationIgnored private let file = URL.cachesDirectory.appending(path: "porthole.log")

    init() {
        lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").suffix(400).map(String.init)
    }

    func note(_ text: String) {
        let line = "\(Date().ISO8601Format(.init(includingFractionalSeconds: true))) [\(Self.device)] \(text.prefix(500))"
        lines.append(line)
        if lines.count > 800 { lines.removeFirst(400) }
        try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        onLine?(line)
    }
}

struct Diagnostics: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let text = session.journal.lines.suffix(300).joined(separator: "\n")
        NavigationStack {
            ScrollView {
                Text(text.isEmpty ? "Nothing recorded yet." : text)
                    .font(.caption.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding()
            }
            .defaultScrollAnchor(.bottom)
            .navigationTitle("Diagnostics")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { ShareLink(item: text) }
            }
        }
        #if os(visionOS)
        .frame(minWidth: 700, minHeight: 480)
        #endif
    }
}
