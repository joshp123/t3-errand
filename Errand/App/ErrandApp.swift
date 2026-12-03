import SwiftUI

@main
struct ErrandApp: App {
    @State private var store = TodoStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            TodoListView(store: store)
                .task {
                    await store.bootstrap()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    if newPhase == .active {
                        Task { await store.handleSceneBecameActive() }
                    }
                }
        }
    }
}
