import SwiftUI
import AdaAgentUI

@main
struct AdaAgentApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AgentViewModel()

    var body: some Scene {
        MenuBarExtra {
            StatusPanelView(model: model)
        } label: {
            Image(systemName: "antenna.radiowaves.left.and.right")
        }
        .menuBarExtraStyle(.window)
    }
}
