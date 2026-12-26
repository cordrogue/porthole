import PortholeKit
import SwiftUI

/// The first screen: which computer to open, and how.
struct Computers: View {
    @Environment(Session.self) private var session
    @State private var sheet: Sheet?
    private enum Sheet: String, Identifiable { case add, settings, diagnostics, plans; var id: Self { self } }

    var body: some View {
        NavigationStack {
            Group {
                if case .connecting(let step) = session.phase {
                    VStack(spacing: 24) {
                        ProgressView().controlSize(.large)
                        Text(step)
                        Button("Cancel") { session.disconnect() }
                    }
                } else if session.computers.isEmpty {
                    ContentUnavailableView {
                        Label {
                            Text("No Computers")
                        } icon: {
                            Image("Iris")
                                .renderingMode(.original)
                                .resizable()
                                .frame(width: 76, height: 76)
                                .accessibilityHidden(true)
                        }
                    } description: {
                        Text("Add a computer running Sunshine. For separate windows, use the Teleris helper on Hyprland.")
                    } actions: {
                        Button("Add Computer") { sheet = .add }
                    }
                } else {
                    List {
                        Section {
                            ForEach(session.computers) { row($0) }
                        } footer: {
                            Text("iCloud Keychain keeps this list the same on your iPhone and Vision Pro.")
                        }
                    }
                }
            }
            .navigationTitle("Teleris")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Add Computer", systemImage: "plus") { sheet = .add }
                    Button("Settings", systemImage: "gearshape") { sheet = .settings }
                    Button("Diagnostics", systemImage: "stethoscope") { sheet = .diagnostics }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if session.phase == .idle {
                    VStack(spacing: 10) {
                        HStack {
                            Button("Sample workspace") { session.connect(Session.sample) }
                            Button("Unlimited") { sheet = .plans }
                        }
                        Text(session.access.unlimited ? "Unlimited sessions" : "Free sessions last one hour. The sample has no time limit.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.bottom)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let notice = session.notice { Text(notice).multilineTextAlignment(.center).padding() }
            }
        }
        #if os(visionOS)
        .windowShape(Shape.list, keepsProportions: false)
        #endif
        // A computer paired on another device arrives without notice.
        .task { while !Task.isCancelled { session.reload(); try? await Task.sleep(for: .seconds(5)) } }
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .add: AddComputer()
            case .settings: Settings()
            case .plans: Plans()
            case .diagnostics: Diagnostics()
            }
        }
    }

    private func row(_ computer: Computer) -> some View {
        let host = computer.host
        return Button { session.connect(computer) } label: {
            Label {
                Text(host.name)
                Text(host.helperPort == nil ? "\(host.address), without the Teleris helper" : host.address).font(.caption).foregroundStyle(.secondary)
            } icon: { Image(systemName: "display") }
        }
        .swipeActions { Button("Remove", role: .destructive) { session.remove(computer) } }
        .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { session.remove(computer) } }
    }
}

private struct AddComputer: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var pin: String?
    @State private var problem: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let pin {
                    Text("On the computer, run").foregroundStyle(.secondary)
                    Text("porthole pair \(pin)").font(.system(size: 40, weight: .semibold, design: .monospaced)).minimumScaleFactor(0.5).lineLimit(1).textSelection(.enabled)
                    Text("If it only has Sunshine, enter \(pin) on the PIN page of Sunshine's web interface.").font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    ProgressView()
                } else {
                    Text("Enter the computer's Tailscale name or its IP address.").foregroundStyle(.secondary)
                    TextField("Name or address", text: $address)
                        .textFieldStyle(.roundedBorder).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .onSubmit(pair)
                    if let problem { Text(problem).foregroundStyle(.red).multilineTextAlignment(.center) }
                    Button(work == nil ? "Pair" : "Looking", action: pair).disabled(address.isEmpty || work != nil)
                }
            }
            .padding(32)
            .navigationTitle("Add Computer")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        #if os(visionOS)
        .frame(width: 600, height: 400)
        #endif
        .onDisappear { work?.cancel() }
    }

    private func pair() {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard work == nil, !address.isEmpty else { return }
        problem = nil
        work = Task {
            do {
                try await session.pair(address: address) { pin = $0 }
                dismiss()
            } catch {
                problem = error.localizedDescription
                pin = nil
            }
            work = nil
        }
    }
}

private struct Settings: View {
    @Environment(Session.self) private var session
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var session = session
        NavigationStack {
            Form {
                Section {
                    NavigationLink("Source, licenses and privacy") { AboutPorthole() }
                }
                Section("Screen") {
                    Picker("Size", selection: $session.preferences.size) {
                        ForEach(Preferences.Size.choices) { size in Text(size.screen.map { "\(size.name), \($0.width) × \($0.height)" } ?? size.name).tag(size) }
                    }
                    Picker("Frames per second", selection: $session.preferences.fps) { ForEach([30, 60, 90, 120], id: \.self) { Text("\($0)") } }
                    Toggle("Sharp colored text", isOn: $session.preferences.sharpText)
                }
                Section {
                    Toggle("Separate windows", isOn: $session.preferences.separateWindows)
                    Toggle("Turn off the computer's own screens", isOn: $session.preferences.takeOver)
                } header: {
                    Text("With the Teleris helper")
                } footer: {
                    Text("Separate windows adds hidden space to the video. Turning off the computer's screens moves everything on them here, and it all goes back when you disconnect.")
                }
                Section("Network") {
                    Toggle("Choose the data limit automatically", isOn: Binding { session.preferences.megabits == nil } set: { session.preferences.megabits = $0 ? nil : 80 })
                    if let limit = session.preferences.megabits {
                        LabeledContent("Up to \(limit) Mbps") { Slider(value: Binding { Double(limit) } set: { session.preferences.megabits = Int($0) }, in: 10...300, step: 10).frame(maxWidth: 260) }
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        #if os(visionOS)
        .frame(width: 640, height: 620)
        #endif
    }
}
