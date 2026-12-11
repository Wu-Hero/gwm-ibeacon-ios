import AppIntents
import SwiftUI
import WidgetKit

struct CarKeyEntry: TimelineEntry {
    let date: Date
}

struct CarKeyProvider: TimelineProvider {
    func placeholder(in context: Context) -> CarKeyEntry {
        CarKeyEntry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (CarKeyEntry) -> Void) {
        completion(CarKeyEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<CarKeyEntry>) -> Void) {
        completion(Timeline(entries: [CarKeyEntry(date: .now)], policy: .after(.now.addingTimeInterval(900))))
    }
}

struct NoopControlIntent: AppIntent {
    static var title: LocalizedStringResource = "车辆控制"
    static var openAppWhenRun: Bool { false }

    func perform() async throws -> some IntentResult {
        .result()
    }
}

struct CarKeyWidgetView: View {
    let entry: CarKeyEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("WEY C01")
                    .font(.headline)
                Text("P0 工程骨架 · 数据待接入")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack(spacing: 8) {
                Button(intent: NoopControlIntent()) {
                    Label("解锁", systemImage: "lock.open.fill")
                }
                Button(intent: NoopControlIntent()) {
                    Label("闭锁", systemImage: "lock.fill")
                }
                Button(intent: NoopControlIntent()) {
                    Label("后备箱", systemImage: "car.side.rear.open.fill")
                }
            }
            .buttonStyle(.bordered)
            .font(.caption)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(for: .widget) {
            Color(.systemBackground)
        }
    }
}

struct CarKeyWidget: Widget {
    let kind = "CarKeyWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: CarKeyProvider()) { entry in
            CarKeyWidgetView(entry: entry)
        }
        .configurationDisplayName("WEY 车况")
        .description("P0 工程骨架，验证 Widget 扩展与原地按钮可编译。")
        .supportedFamilies([.systemMedium])
    }
}

@main
struct CarKeyWidgetBundle: WidgetBundle {
    var body: some Widget {
        CarKeyWidget()
    }
}
