import Foundation

/// 短剧模块的本地偏好：启用状态、默认源、成人模块确认。
/// 对齐 Android ModulePreferences：核心只负责模块装卸，不持久化 UI 层的启用开关。
final class ModulePreferences {
    static let shared = ModulePreferences()

    private let defaults: UserDefaults
    private let suite = "youqu.module.prefs"

    /// 用 App Group 之外的独立 suite，避免与其它设置混在一起；标准注册即可。
    init(defaults: UserDefaults = UserDefaults.standard) {
        self.defaults = defaults
    }

    private func key(_ name: String) -> String { "\(suite).\(name)" }

    func isEnabled(_ id: String) -> Bool {
        // 默认启用，与安卓一致
        let v = defaults.object(forKey: key("enabled:\(id)")) as? Bool
        return v ?? true
    }

    func setEnabled(_ id: String, _ enabled: Bool) {
        defaults.set(enabled, forKey: key("enabled:\(id)"))
    }

    /// nil 表示自动选择（优先红果，其次按安装顺序）
    var preferredSource: String? {
        let v = defaults.string(forKey: key("preferred_source")) ?? ""
        return v.isEmpty ? nil : v
    }

    func setPreferredSource(_ id: String?) {
        if let id, !id.isEmpty {
            defaults.set(id, forKey: key("preferred_source"))
        } else {
            defaults.removeObject(forKey: key("preferred_source"))
        }
    }

    /// 用户是否确认过「仅限成年用户安装限制级模块」
    var adultConfirmed: Bool {
        defaults.bool(forKey: key("adult_confirmed"))
    }

    func confirmAdult() {
        defaults.set(true, forKey: key("adult_confirmed"))
    }
}
