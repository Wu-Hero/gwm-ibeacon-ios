import SwiftUI

struct LoginView: View {
    let model: AppModel
    @State private var phone = ""
    @State private var code = ""
    @FocusState private var focus: LoginField?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("WEY")
                        .font(.largeTitle.weight(.black)).tracking(6)
                        .accessibilityLabel("魏牌")
                    Text("短信登录").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Text("使用绑定车辆的手机号登录。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.top, 42)

                VStack(alignment: .leading, spacing: 16) {
                    TextField("手机号", text: $phone)
                        .textContentType(.telephoneNumber).keyboardType(.numberPad)
                        .focused($focus, equals: .phone).privacySensitive()
                        .frame(minHeight: 44)
                    Divider()
                    let layout = typeSize >= .xxLarge
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                        : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        TextField("6 位验证码", text: $code)
                            .textContentType(.oneTimeCode).keyboardType(.numberPad)
                            .focused($focus, equals: .code).privacySensitive()
                            .frame(minHeight: 44)
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            let seconds = model.cooldown.secondsLeft(at: context.date)
                            Button {
                                focus = LoginField.invalid(phone: phone) ?? .code
                                model.requestCode(phone: phone)
                            } label: {
                                if model.activity == .requestingCode {
                                    ProgressView("正在获取")
                                } else {
                                    Text(seconds > 0 ? "\(seconds) 秒后重发" : "获取验证码")
                                        .monospacedDigit().font(.subheadline.weight(.semibold))
                                }
                            }
                            .buttonStyle(.bordered).disabled(seconds > 0)
                            .layoutPriority(1)
                        }
                    }
                }
                .padding().background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
                .disabled(!model.canLogin || !model.available)

                if !model.canLogin {
                    Label("当前版本缺少登录配置，请使用配置完整的版本。", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let error = model.accountError {
                    AccountErrorLabel(message: error)
                }
                Button {
                    focus = LoginField.invalid(phone: phone, code: code)
                    model.login(phone: phone, code: code)
                } label: {
                    Group {
                        if model.activity == .loggingIn {
                            ProgressView("正在登录…")
                        } else {
                            Text("登录").font(.headline)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .controlSize(.large).buttonStyle(.borderedProminent)
                .disabled(!model.canLogin || !model.available)
            }
            .frame(maxWidth: 500).padding(24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor: .systemGroupedBackground))
    }
}

struct AccountErrorLabel: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle.fill")
            .font(.callout).foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
    }
}
