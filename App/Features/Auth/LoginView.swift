import SwiftUI

struct LoginView: View {
    let model: AppModel
    @State private var phone = ""
    @State private var code = ""
    @FocusState private var focus: LoginField?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    Text("W")
                        .font(.system(size: 29, weight: .medium, design: .rounded)).tracking(-4).padding(.trailing, 3)
                        .frame(width: 48, height: 52)
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .background(Color.primary, in: .rect(cornerRadius: 14))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("WEY").font(.headline.weight(.bold)).tracking(3)
                        Text("车联智控").font(.caption).tracking(1).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine).accessibilityLabel("WEY 车联智控")
                .padding(.top, 22)
                VStack(alignment: .leading, spacing: 8) {
                    Text("欢迎回来").font(.title.bold()).accessibilityAddTraits(.isHeader)
                    Text("使用绑定车辆的手机号登录，查看车况与停车位置。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 14) {
                        Image(systemName: "iphone").frame(width: 22).foregroundStyle(.secondary).accessibilityHidden(true)
                        TextField("11 位手机号", text: $phone)
                            .textContentType(.telephoneNumber).keyboardType(.numberPad)
                            .focused($focus, equals: .phone).privacySensitive()
                            .frame(minHeight: 44).accessibilityIdentifier("login-phone")
                    }
                    Divider()
                    let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 12))
                    layout {
                        HStack(spacing: 14) {
                            Image(systemName: "lock").frame(width: 22).foregroundStyle(.secondary).accessibilityHidden(true)
                            TextField("6 位验证码", text: $code)
                                .textContentType(.oneTimeCode).keyboardType(.numberPad)
                                .focused($focus, equals: .code).privacySensitive()
                                .frame(minHeight: 44).accessibilityIdentifier("login-code")
                        }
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
                            .buttonStyle(.bordered).disabled(!model.canRequestCode || seconds > 0)
                            .accessibilityIdentifier("login-sms").layoutPriority(1)
                        }
                    }
                }
                .padding(18).background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 22))
                .disabled(!model.available)

                if let error = model.accountError {
                    AccountErrorLabel(message: error)
                } else if let issue = model.loginIssue {
                    Label(issue, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                }
                Button {
                    focus = LoginField.invalid(phone: phone, code: code)
                    model.login(phone: phone, code: code)
                } label: {
                    Group {
                        if model.activity == .loggingIn { ProgressView("正在登录…") }
                        else { Text("登录").font(.headline) }
                    }.frame(maxWidth: .infinity, minHeight: 32)
                }
                .controlSize(.large).buttonStyle(.borderedProminent).buttonBorderShape(.roundedRectangle(radius: 15))
                .disabled(!model.canLogin || !model.available).accessibilityIdentifier("login-submit")
                if model.isStandalone {
                    Label("独立模式 · 主 App 使用本机存储。启用桌面小组件需为两端签入同一 App Group。",
                          systemImage: "iphone").font(.footnote).foregroundStyle(.secondary)
                }
            }.frame(maxWidth: 490).padding(.horizontal, 24).padding(.bottom, 30)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollDismissesKeyboard(.interactively)
        .background {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
            if !reduceTransparency {
                LinearGradient(colors: [Color.teal.opacity(0.13), .clear], startPoint: .topLeading, endPoint: .center)
                    .ignoresSafeArea()
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focus = nil }
            }
        }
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
