import PortholeKit
import SwiftUI

/// The first screen: which computer to open, and how.
struct Computers: View {
    @Environment(Session.self) private var session
    @State private var sheet: Sheet?
    private enum Sheet: String, Identifiable { case add, settings, diagnostics; var id: Self { self } }

    var body: some View {
        NavigationStack {
            Group {
                if case .connecting(let step) = session.phase {
                    VStack(spacing: 24) {
                        ProgressView().controlSize(.large)
                        Text(step)
                        Button("Cancel") { session.disconnect() }
                    }
                } else if session.hosts.isEmpty {
                    ContentUnavailableView {
                        Label("No Computers", systemImage: "display")
                    } description: {
                        Text("Add a Linux computer that's running Porthole or Sunshine.")
                    } actions: {
                        Button("Add Computer") { sheet = .add }
                    }
                } else {
                    List(session.hosts) { host in
                        Button { session.connect(host) } label: {
                            Label {
                                Text(host.name)
                                Text(host.helperPort == nil ? "\(host.address), without the Porthole helper" : host.address).font(.caption).foregroundStyle(.secondary)
                            } icon: { Image(systemName: "display") }
                        }
                        .swipeActions { Button("Remove", role: .destructive) { session.hosts.removeAll { $0.id == host.id } } }
                        .contextMenu { Button("Remove", systemImage: "trash", role: .destructive) { session.hosts.removeAll { $0.id == host.id } } }
                    }
                }
            }
            .navigationTitle("Porthole")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button("Add Computer", systemImage: "plus") { sheet = .add }
                    Button("Settings", systemImage: "gearshape") { sheet = .settings }
                    Button("Diagnostics", systemImage: "stethoscope") { sheet = .diagnostics }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let notice = session.notice { Text(notice).multilineTextAlignment(.center).padding() }
            }
        }
        .windowShape(Shape.list, keepsProportions: false)
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .add: AddComputer()
            case .settings: Settings()
            case .diagnostics: Diagnostics()
            }
        }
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
                    Text("porthole pair \(pin)").font(.system(size: 40, weight: .semibold, design: .monospaced)).textSelection(.enabled)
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
        .frame(width: 600, height: 400)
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
                Section("Screen") {
                    Picker("Size", selection: $session.preferences.size) {
                        ForEach(Preferences.Size.allCases) { Text("\($0.name), \($0.screen.width) × \($0.screen.height)").tag($0) }
                    }
                    Picker("Frames per second", selection: $session.preferences.fps) { ForEach([30, 60, 90, 120], id: \.self) { Text("\($0)") } }
                    Toggle("Sharp colored text", isOn: $session.preferences.sharpText)
                }
                Section {
                    Toggle("Separate windows", isOn: $session.preferences.separateWindows)
                    Toggle("Turn off the computer's own screens", isOn: $session.preferences.takeOver)
                } header: {
                    Text("With the Porthole helper")
                } footer: {
                    Text("Separate windows adds hidden space to the video. Turning off the computer's screens moves everything on them here, and it all goes back when you disconnect.")
                }
                Section("Network") {
                    Toggle("Choose the data limit automatically", isOn: Binding { session.preferences.megabits == nil } set: { session.preferences.megabits = $0 ? nil : 80 })
                    if let limit = session.preferences.megabits {
                        LabeledContent("Up to \(limit) Mbps") { Slider(value: Binding { Double(limit) } set: { session.preferences.megabits = Int($0) }, in: 10...300, step: 10).frame(width: 260) }
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .frame(width: 640, height: 620)
    }
}
