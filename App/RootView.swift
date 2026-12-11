import GWMCore
import SwiftUI

struct RootView: View {
    var body: some View {
        TabView {
            PlaceholderPage(title: "车辆", symbol: "car.fill")
                .tabItem { Label("车辆", systemImage: "car.fill") }

            PlaceholderPage(title: "车控", symbol: "slider.horizontal.3")
                .tabItem { Label("车控", systemImage: "slider.horizontal.3") }

            PlaceholderPage(title: "设置", symbol: "gearshape.fill")
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
        }
    }
}

private struct PlaceholderPage: View {
    let title: String
    let symbol: String

    var body: some View {
        NavigationStack {
            ContentUnavailableView(
                title,
                systemImage: symbol,
                description: Text("P0 工程骨架 · GWMShared schema v\(GWMCoreInfo.schemaVersion)")
            )
            .navigationTitle(title)
        }
    }
}

#Preview {
    RootView()
}
