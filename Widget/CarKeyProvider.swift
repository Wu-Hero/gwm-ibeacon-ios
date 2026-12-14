import Foundation
import GWMCore
import GWMKit
import WidgetKit

struct CarKeyProvider: TimelineProvider, Sendable {
    var read: @Sendable (Bool) async throws -> WidgetSnapshot = { allowDueReadback in
        let runtime = try await AppBootstrap.live(.widget)
        return try await runtime.readForWidgetProvider(allowDueReadback: allowDueReadback)
    }

    func placeholder(in context: Context) -> CarKeyEntry { .preview(at: .now) }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (CarKeyEntry) -> Void) {
        let preview = context.isPreview
        Task {
            let plan = await load(preview: preview, timeline: false)
            completion(plan.current)
        }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<CarKeyEntry>) -> Void) {
        let preview = context.isPreview
        Task {
            let plan = await load(preview: preview, timeline: true)
            completion(Timeline(entries: [plan.current] + plan.future, policy: .after(plan.reloadAfter)))
        }
    }

    func load(preview: Bool, timeline: Bool) async -> CarKeyTimeline {
        if preview { return CarKeyTimeline(current: .preview(at: .now)) }
        do {
            let snapshot = try await read(timeline)
            return CarKeyTimeline(snapshot: snapshot, at: .now)
        } catch {
            return CarKeyTimeline(current: .unavailable(error, at: .now))
        }
    }
}

struct CarKeyTimeline: Sendable {
    let current: CarKeyEntry
    let future: [CarKeyEntry]
    let reloadAfter: Date

    init(current: CarKeyEntry, future: [CarKeyEntry] = [], confirmation: Date? = nil) {
        self.current = current
        self.future = future
        let routine = current.date.addingTimeInterval(15 * 60)
        if let confirmation, confirmation > current.date {
            reloadAfter = min(confirmation, routine)
        } else {
            reloadAfter = routine
        }
    }

    init(snapshot: WidgetSnapshot, at now: Date) {
        // Future entries are pure projections of the same read. WidgetKit can wake after any node.
        let dates = Set(snapshot.transitionDates(after: now).filter { $0 > now }).sorted()
        self.init(
            current: CarKeyEntry(snapshot: snapshot, at: now),
            future: dates.map { CarKeyEntry(snapshot: snapshot, at: $0) },
            confirmation: snapshot.projection?.nextConfirmationAtMs.map(vehicleDate)
        )
    }
}

private func vehicleDate(_ milliseconds: Int64) -> Date {
    Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
}

struct CarKeyEntry: TimelineEntry, Sendable, Equatable {
    enum Content: Sendable, Equatable {
        case vehicle(CarKeyVehicle)
        case notice(String, String)
    }

    let date: Date
    let content: Content

    private init(date: Date, content: Content) {
        self.date = date
        self.content = content
    }

    init(snapshot: WidgetSnapshot, at date: Date) {
        self.date = date
        let display = snapshot.forDisplay(at: date)
        let noData = Content.notice("暂无车况", "打开 App 刷新车辆数据")
        switch display.state {
        case .signedOut:
            content = .notice("尚未登录", "打开 App 登录后查看车况")
        case .needsVehicle:
            content = .notice("待选择车辆", "打开 App 选择要显示的车辆")
        case .noData:
            content = noData
        case .ready, .controlUnavailable, .stale:
            guard let projection = display.projection else {
                content = noData
                return
            }
            let status: String?
            let needsRefresh = display.state == .stale || projection.stale
            if display.state == .controlUnavailable {
                status = needsRefresh ? "待刷新 · 车控未配置" : "车控未配置 · 打开 App"
            } else {
                status = needsRefresh ? "待刷新 · 打开 App" : nil
            }
            content = .vehicle(CarKeyVehicle(
                modelName: display.modelName, status: status, projection: projection,
                controls: display.controls, artwork: display.artwork
            ))
        }
    }

    static func unavailable(_ error: any Error, at date: Date) -> Self {
        let notice: Content = switch error as? BootstrapFailure {
        case .configuration: .notice("缺少配置", "打开 App 检查车辆服务配置")
        case .protectedData: .notice("设备保护中", "请解锁设备后查看车况")
        case .migrationRequired: .notice("车辆数据待迁移", "打开 App 完成数据迁移")
        case .container: .notice("共享空间不可用", "请用同一证书重签主 App 与小组件（授权组不可用）")
        case .noCommonGroup: .notice("无法确认共同授权", "请为 App 和小组件配置同一 App Group 后重新签名")
        case .corrupt: .notice("车辆数据损坏", "打开 App 恢复车辆数据")
        case .unavailable, nil: .notice("车况暂不可用", "打开 App 检查并刷新车况")
        }
        return Self(date: date, content: notice)
    }

    static func preview(at date: Date) -> Self {
        let time = Int64(date.timeIntervalSince1970 * 1_000)
        let sample = WidgetProjection(
            version: 0, sampleAtMs: time, generatedAtMs: time, identity: .init(vin: nil, ssoId: nil),
            rangeKm: 262, evRangeKm: 126, fuelLiters: 11, batteryPercent: 70, tireNormal: true,
            windowsClosed: true, address: "示例公园停车场", locked: true, trunkOpen: false, sentinelOn: true,
            fuelRangeKm: 136
        )
        return Self(date: date, content: .vehicle(CarKeyVehicle(
            modelName: "WEY 蓝山", status: "预览", projection: sample,
            controls: WidgetSnapshot(state: .ready, projection: sample).controls
        )))
    }
}

/// Keep the projection's identity, owner and ledger metadata out of WidgetKit entries.
struct CarKeyVehicle: Sendable, Equatable {
    typealias Control = WidgetSnapshot.Control

    let modelName: String?
    let status: String?
    let artwork: Data?
    let rangeKm: Int?
    let evRangeKm: Int?
    let fuelRangeKm: Int?
    let batteryPercent: Int?
    let fuelLiters: Double?
    let tireNormal: Bool?
    let windowsClosed: Bool?
    let address: String?
    let sampledAt: Date?
    let controls: [Control]

    init(modelName: String?, status: String?, projection: WidgetProjection, controls: [Control],
         artwork: Data? = nil) {
        func nonblank(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        self.modelName = nonblank(modelName)
        self.artwork = artwork
        rangeKm = projection.rangeKm
        evRangeKm = projection.evRangeKm
        fuelRangeKm = projection.fuelRangeKm
        batteryPercent = projection.batteryPercent
        fuelLiters = projection.fuelLiters
        tireNormal = projection.tireNormal
        windowsClosed = projection.windowsClosed
        address = nonblank(projection.address)
        sampledAt = projection.sampleAtMs.map(vehicleDate)
        self.controls = controls
        self.status = status ?? (controls.contains { $0.action == nil } ? "打开 App 刷新" : nil)
    }
}
