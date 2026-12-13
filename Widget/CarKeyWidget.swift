import SwiftUI
import WidgetKit

struct CarKeyWidget: Widget {
    let kind = "CarKeyWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CarKeyProvider()) { entry in
            CarKeyWidgetView(entry: entry)
        }
        .configurationDisplayName("WEY 车况")
        .description("查看车辆续航、位置和采集时间，在桌面操作门锁、寻车、后备箱和哨兵。")
        .supportedFamilies([.systemMedium])
        .contentMarginsDisabled()
    }
}

@main
struct CarKeyWidgetBundle: WidgetBundle {
    var body: some Widget {
        CarKeyWidget()
    }
}

#Preview(as: .systemMedium) {
    CarKeyWidget()
} timeline: {
    CarKeyEntry.preview(at: .now)
}
