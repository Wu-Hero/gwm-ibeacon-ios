import Foundation
import GWMCore
import GWMKit
import WidgetKit

struct CarKeyProvider: TimelineProvider, Sendable {
    var read: @Sendable (Bool) async throws -> WidgetSnapshot = { timeline in
        let started = Date()
        let runtime = try await AppBootstrap.live(.widget)
        return try await runtime.readForWidgetProvider(timeline: timeline, started: started)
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
        let routine = current.date.addingTimeInterval(WidgetSnapshot.routineReloadInterval)
        if let confirmation, confirmation > current.date {
            reloadAfter = min(confirmation, routine)
        } else {
            reloadAfter = routine
        }
    }

    init(snapshot: WidgetSnapshot, at now: Date) {
        // Future entries are pure projections of the same read. WidgetKit can wake after any node.
        let dates = Set(snapshot.transitionDates(after: now).filter { $0 > now }).sorted()
        var future = dates.map { CarKeyEntry(snapshot: snapshot, at: $0) }
        // Home-screen widgets render static snapshots, so a long address scrolls in
        // timeline steps: 0.5 second frames over one 10 second pass, bounded to a minute.
        if let address = snapshot.projection?.address, address.count > 10 {
            let routine = now.addingTimeInterval(WidgetSnapshot.routineReloadInterval)
            let confirmation = snapshot.projection?.nextConfirmationAtMs.map(vehicleDate)
            let reloadAfter = confirmation.map { $0 > now ? min($0, routine) : routine } ?? routine
            let end = min(reloadAfter, now.addingTimeInterval(60))
            var time = 0.5
            while now.addingTimeInterval(time) < end {
                let phase = (time.truncatingRemainder(dividingBy: 10)) / 10
                let progress = phase <= 0.5 ? phase * 2 : (1 - phase) * 2
                if progress > 0.001 {
                    future.append(CarKeyEntry(snapshot: snapshot, at: now.addingTimeInterval(time),
                                              addressProgress: progress))
                }
                time += 0.5
            }
            future.sort { $0.date < $1.date }
        }
        self.init(
            current: CarKeyEntry(snapshot: snapshot, at: now),
            future: future,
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
    /// Horizontal progress for a long address inside the widget snapshot (0 start, 1 end).
    let addressProgress: Double

    private init(date: Date, content: Content, addressProgress: Double = 0) {
        self.date = date
        self.content = content
        self.addressProgress = addressProgress
    }

    init(snapshot: WidgetSnapshot, at date: Date, addressProgress: Double = 0) {
        self.date = date
        self.addressProgress = addressProgress
        let display = snapshot.forDisplay(at: date)
        let noData = Content.notice("暂无车况", "打开 App 刷新车辆数据")
        switch display.state {
        case .signedOut:
            content = .notice("尚未登录", "打开 App 登录后查看车况")
        case .needsVehicle:
            content = .notice("待选择车辆", "打开 App 选择要显示的车辆")
        case .noData, .ready, .controlUnavailable, .stale:
            guard let projection = display.projection else {
                content = noData
                return
            }
            let status = display.statusText
            content = .vehicle(CarKeyVehicle(
                status: status, projection: projection,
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
            version: 0, sampleAtMs: time, generatedAtMs: time, lastFetchAtMs: time, identity: .init(vin: nil, ssoId: nil),
            rangeKm: 262, evRangeKm: 126, fuelLiters: 11, batteryPercent: 70, tireNormal: true,
            windowsClosed: true, address: "示例公园停车场", locked: true, trunkOpen: false, sentinelOn: true,
            fuelRangeKm: 136
        )
        var preview = sample
        preview.trunkSampleAtMs = time
        preview.sentinelSampleAtMs = time
        return Self(date: date, content: .vehicle(CarKeyVehicle(
            status: "预览", projection: preview,
            controls: WidgetSnapshot(state: .ready, projection: preview).controls
        )))
    }
}

/// Keep the projection's identity, owner and ledger metadata out of WidgetKit entries.
struct CarKeyVehicle: Sendable, Equatable {
    typealias Control = WidgetSnapshot.Control

    let status: String?
    let artwork: Data?
    let rangeKm: Int?
    let evRangeKm: Int?
    let fuelRangeKm: Int?
    let tireNormal: Bool?
    let windowsClosed: Bool?
    let address: String?
    let fetchLabel: String
    let controls: [Control]

    init(status: String?, projection: WidgetProjection, controls: [Control],
         artwork: Data? = nil) {
        func nonblank(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        self.artwork = artwork
        rangeKm = projection.rangeKm
        evRangeKm = projection.evRangeKm
        fuelRangeKm = projection.fuelRangeKm
        tireNormal = projection.tireNormal
        windowsClosed = projection.windowsClosed
        address = nonblank(projection.address)
        fetchLabel = projection.fetchLabel
        self.controls = controls
        self.status = status
    }
}
