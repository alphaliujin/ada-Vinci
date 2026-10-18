import SwiftUI
import AdaLocalUI

struct AdaLocalApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = LocalAppModel()

    var body: some Scene {
        MenuBarExtra {
            StatusPanelView(model: model)
        } label: {
            Image(systemName: "arrow.left.arrow.right")
        }
        .menuBarExtraStyle(.window)
    }
}
