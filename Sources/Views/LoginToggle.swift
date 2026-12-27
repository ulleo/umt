import SwiftUI

extension LoginSetting {
    var statusLabel: String {
        switch status {
        case .normal: return isOn ? "已开启" : "已关闭"
        case .notRegistered: return "登录项未注册"
        case .notLoaded: return "登录项未加载"
        case .retained: return "登录项仍保留"
        case .unconfirmed: return "登录项状态未确认"
        case .requiresApproval: return "登录项待批准"
        case .failure: return "登录项设置失败"
        }
    }

    var guidance: String? {
        switch status {
        case .normal: return nil
        case .requiresApproval: return "等待批准，请在登录项中允许后台运行。"
        case .notRegistered: return "登录项未注册，请关闭开关后重新开启。"
        case .notLoaded: return "系统未加载登录项，请检查后台运行设置，或关闭开关后重新开启。"
        case .retained: return "自动挂载已关闭，系统仍保留登录项。请在系统设置中核对。"
        case .unconfirmed: return "无法核实登录项状态，请检查系统设置中的登录项后刷新。"
        case .failure(let reason): return reason
        }
    }
}

struct LoginToggle: View {
    @EnvironmentObject private var preferences: LoginPreferences
    let showSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                Image(systemName: "power").font(.system(size: 15, weight: .medium)).frame(width: 19)
                Text("登录后自动挂载").fontWeight(.medium)
                Spacer(minLength: 0)
                Toggle("登录后自动挂载", isOn: Binding(get: { preferences.setting.isOn }, set: preferences.setEnabled))
                    .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(.blue)
                    .disabled(preferences.updating)
                    .help("从下次登录起，在后台处理已配置的外置卷。")
            }
            if let reason = preferences.setting.guidance {
                settingsHint(preferences.setting.statusLabel, icon: "exclamationmark.circle", detail: reason, color: .orange)
            }
            if preferences.explainingNotifications {
                Text("仅在自动挂载异常时发送一条汇总通知。")
                    .font(.caption).foregroundColor(.secondary)
            } else if let warning = preferences.notificationWarning {
                settingsHint("通知不可用，异常将在应用内显示", icon: "bell.slash", detail: warning, color: .secondary)
            }
        }
    }

    private func settingsHint(_ text: String, icon: String, detail: String, color: Color) -> some View {
        Button(action: showSettings) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: icon)
                Text(text).multilineTextAlignment(.leading)
            }
            .font(.system(size: 11))
            .foregroundColor(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .buttonHitArea(minHeight: 26)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -4)
        .help(detail).accessibilityLabel(detail)
    }
}
