import Foundation
import GWMKit

enum AccountActivity {
    case restoring, requestingCode, loggingIn, loadingVehicles, selecting, signingOut
}

enum LoginField: Hashable {
    case phone, code

    static func invalid(phone: String, code: String? = nil) -> Self? {
        guard phone.utf8.count == 11, phone.first == "1", digits(phone) else { return .phone }
        if let code, code.utf8.count != 6 || !digits(code) { return .code }
        return nil
    }

    private static func digits(_ text: String) -> Bool {
        text.utf8.allSatisfy { (48...57).contains($0) }
    }

    var message: String {
        switch self {
        case .phone: "请输入以 1 开头的 11 位手机号。"
        case .code: "请输入短信中的 6 位数字验证码。"
        }
    }
}

struct CodeCooldown {
    private var until: Date?

    mutating func start(at now: Date) {
        until = now.addingTimeInterval(60)
    }

    func secondsLeft(at now: Date) -> Int {
        guard let until else { return 0 }
        return Int(min(60, max(0, until.timeIntervalSince(now).rounded(.up))))
    }
}

enum AccountMessage {
    static func failure(_ error: any Error, during activity: AccountActivity) -> String {
        switch error {
        case let failure as BootstrapFailure:
            return failure.localizedDescription
        case VehicleServiceFailure.missingConfiguration:
            return "当前安装包未配置对应的账号或车辆服务。"
        case VehicleListFailure.invalidResponse:
            return "车辆列表格式异常，请重新查询。"
        case VehicleListFailure.account(.transport):
            return "网络连接失败，请检查网络后重试。"
        case is VehicleListFailure:
            return "暂时无法获取车辆列表，请重新查询。"
        case LoginFailure.account(.transport), GatewayFailure.transport, is URLError:
            return activity == .loggingIn ? "无法连接登录服务，请检查网络后重试。（L-NET）" : "网络连接失败，请检查网络后重试。"
        case LoginFailure.rejected where activity == .requestingCode:
            return "短信请求被拒绝，请稍后再试。"
        case LoginFailure.signRetriesExhausted where activity == .requestingCode:
            return "短信请求未通过服务校验，请稍后再试。"
        case SessionIdentityFailure.stale, VehicleServiceFailure.vehicleUnavailable:
            return "账号或车辆已变化，请重新查询。"
        case VehicleServiceFailure.credentialUnavailable:
            return "登录凭证不可用，请退出后重新登录。"
        default:
            switch activity {
            case .restoring: return "无法读取共享数据，请解锁设备后重试。"
            case .requestingCode: return "未能获取验证码，请稍后重试。"
            case .loggingIn: return loginFailure(error)
            case .loadingVehicles: return "车辆查询失败，请检查网络后重新查询。"
            case .selecting: return "选车失败，请重新查询车辆。"
            case .signingOut: return "退出未能保存，请解锁设备后重试。"
            }
        }
    }

    private static func loginFailure(_ error: any Error) -> String {
        switch error {
        case let LoginFailure.rejected(code, message):
            // Only fixed local messages may reach the UI. A server field can contain personal data.
            if code == "4001" || message?.contains("serverSign") == true {
                return "登录请求未通过服务校验，请稍后再试。（L-SIGN）"
            }
            let text = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            let reason = text.hasPrefix("短信") ? String(text.dropFirst(2)) : text
            switch reason {
            case "验证码错误", "验证码不正确", "验证码输入错误", "验证码有误", "验证码错误，请重新输入":
                return "验证码不正确，请核对最新短信中的 6 位数字。（L-CODE）"
            case "验证码过期", "验证码已过期", "验证码已失效", "验证码已过期，请重新获取", "验证码已失效，请重新获取":
                return "验证码已失效，请在倒计时结束后重新获取。（L-EXPIRED）"
            default:
                return "登录服务拒绝了本次请求，请稍后再试。（L-REJECT）"
            }
        case LoginFailure.signRetriesExhausted:
            return "登录请求未通过服务校验，请稍后再试。（L-SIGN）"
        case LoginFailure.invalidResponse, LoginFailure.invalidCredential,
             LoginFailure.account(.invalidEnvelope), LoginFailure.account(.crypto):
            return "登录服务返回的数据异常，请稍后重试。（L-FORMAT）"
        case LoginFailure.account(.httpStatus):
            return "登录服务暂时不可用，请稍后重试。（L-HTTP）"
        case is GatewayFailure:
            return "登录授权未完成，请稍后重试。（L-GRANT）"
        default:
            return "暂时无法完成登录，请稍后重试。（L-OTHER）"
        }
    }
}
