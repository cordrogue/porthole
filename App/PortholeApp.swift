import PortholeKit
import SwiftUI

@main
struct PortholeApp: App {
    @State private var session = Session()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                #if os(visionOS)
                if session.showsDesktop { Desktop() } else { Computers().glassBackgroundEffect() }
                #else
                if session.showsDesktop { Desktop() } else { Computers() }
                #endif
            }
            .environment(session)
            .task { await session.access.observe() }
            .task(id: scenePhase) {
                if scenePhase == .active { await session.access.refresh() }
            }
        }
        #if os(visionOS)
        // Plain, because the standard glass rounds off the corners of the desktop.
        .windowStyle(.plain)
        .defaultSize(Shape.list)
        #endif
        .onChange(of: scenePhase) { _, new in
            session.journal.note("app \(new)")
            switch new {
            case .background: session.sleep()
            case .active: session.wake()
            default: break
            }
        }

        #if os(visionOS)
        // One of these for each Linux window that has been popped out.
        WindowGroup(id: "window", for: String.self) { $id in
            if let id { Popout(id: id).environment(session) }
        }
        .windowStyle(.plain)
        .defaultSize(width: 1000, height: 700)
        // Beside the desktop, right and left in turn. In front, they would hide it.
        .defaultWindowPlacement { _, context in
            guard let desktop = context.windows.first else { return WindowPlacement() }
            return WindowPlacement(context.windows.count % 2 == 1 ? .trailing(desktop) : .leading(desktop))
        }
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)
        #endif
    }
}
