import SwiftUI
import TipKit

@main
struct AlpineVMApp: App {
    @StateObject private var vm = VMController.shared

    init() {
        try? Tips.configure()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(vm)
        }
    }
}
