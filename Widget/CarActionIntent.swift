import AppIntents
import Foundation
import GWMKit

struct CarActionIntent: AppIntent {
    static let title: LocalizedStringResource = "车辆快捷操作"
    static var isDiscoverable: Bool { false }
    static var supportedModes: IntentModes { .background }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @Parameter(title: "操作") var command: String
    @Parameter(title: "车辆绑定") var binding: String
    @Parameter(title: "操作标识") var operationID: String

    init() {}

    init(_ action: WidgetAction) {
        command = action.command.rawValue
        binding = action.binding
        operationID = action.id.uuidString
    }

    var action: WidgetAction? {
        guard let command = VehicleCommand(rawValue: command),
              !binding.isEmpty, let id = UUID(uuidString: operationID) else { return nil }
        switch command {
        case .unlock, .lock, .find, .openTrunk, .closeTrunk, .enableSentinel, .disableSentinel:
            return WidgetAction(command: command, binding: binding, id: id)
        default:
            return nil
        }
    }

    func perform() async throws -> some IntentResult {
        let started = Date()
        guard let info = Bundle.main.object(forInfoDictionaryKey: "NSExtension") as? [String: Any],
              info["NSExtensionPointIdentifier"] as? String == "com.apple.widgetkit-extension" else {
            throw Failure.wrongContext
        }
        let failure = await submit { action in
            // The runtime validates this card's binding and starts the budget on invocation.
            let runtime = try await AppBootstrap.live(.widget)
            return try await runtime.performWidget(action, authenticated: true, started: started)
        }
        if let failure { throw failure }
        return .result()
    }

    enum Failure: String, Error, CustomLocalizedStringResourceConvertible {
        case wrongContext = "请从车况小组件操作"
        case refresh = "车辆或车况已变化，请打开 App 刷新"
        case busy = "暂时无法操作，请稍后刷新车况"
        case unknown = "结果尚未确认，请打开 App 核对车况"
        case rejected = "操作未获受理，请打开 App 刷新车况"
        case unavailable = "无法核对车辆，请打开 App 刷新"

        var localizedStringResource: LocalizedStringResource { LocalizedStringResource(stringLiteral: "\(rawValue)") }
    }

    func submit(using execute: (WidgetAction) async throws -> CommandOutcome) async -> Failure? {
        guard let action else { return .refresh }
        do {
            let outcome = try await execute(action)
            switch outcome.status {
            case .accepted: return nil
            case .busy: return .busy
            case .unknown: return .unknown
            case .rejected: return .rejected
            case .cancelled: return .refresh
            }
        } catch VehicleServiceFailure.vehicleRequired {
            return .refresh
        } catch VehicleServiceFailure.vehicleUnavailable {
            return .refresh
        } catch SessionIdentityFailure.stale {
            return .refresh
        } catch {
            return .unavailable
        }
    }
}
