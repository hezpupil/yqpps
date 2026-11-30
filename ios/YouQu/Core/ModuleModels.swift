import Foundation

// MARK: - 短剧模块数据模型（对齐 Android duanju/ModuleModels.kt）
//
// 这些结构只描述「模块」这一层（装卸 / 启用 / 生效源），
// 与影视 VOD、旧 hezi1 短剧接口完全隔离。

/// Go 核心返回的已安装模块 / 安装预览（nativeModuleInfo）
struct SourceModule: Identifiable, Hashable {
    let id: String
    let name: String
    let version: String
    let description: String
    let hosts: [String]
    let capabilities: [String]
    let adult: Bool
    let installed: Bool
    let previous: String
    let token: String
    let error: String

    var displayName: String { name.isEmpty ? id : name }
    var isBroken: Bool { !error.isEmpty }

    static func from(_ o: [String: Any]) -> SourceModule {
        SourceModule(
            id: str(o["id"]),
            name: str(o["name"]),
            version: str(o["version"]),
            description: str(o["description"]),
            hosts: strings(o["hosts"]),
            capabilities: strings(o["capabilities"]),
            adult: o["adult"] as? Bool ?? false,
            installed: o["installed"] as? Bool ?? false,
            previous: str(o["previous"]),
            token: str(o["token"]),
            error: str(o["error"])
        )
    }

    /// 安装预览里的 installed 字段默认 false；modules() 返回的条目一律视为已安装
    func asInstalled() -> SourceModule {
        SourceModule(
            id: id, name: name, version: version,
            description: description, hosts: hosts, capabilities: capabilities,
            adult: adult, installed: true, previous: previous,
            token: token, error: error
        )
    }

    private static func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private static func strings(_ v: Any?) -> [String] {
        guard let arr = v as? [Any] else { return [] }
        return arr.compactMap {
            let s = str($0)
            return s.isEmpty || s == "null" ? nil : s
        }
    }
}

/// 在线仓库 / 内置条目（moduleIndexEntry）
struct IndexModule: Identifiable, Hashable {
    let id: String
    let name: String
    let version: String
    let description: String
    let adult: Bool
    let bundled: Bool
    let repo: String
    let tag: String

    var displayName: String { name.isEmpty ? id : name }

    static func from(_ o: [String: Any]) -> IndexModule {
        IndexModule(
            id: s(o["id"]), name: s(o["name"]), version: s(o["version"]),
            description: s(o["description"]),
            adult: o["adult"] as? Bool ?? false,
            bundled: o["bundled"] as? Bool ?? false,
            repo: s(o["repo"]), tag: s(o["tag"])
        )
    }

    private static func s(_ v: Any?) -> String { v as? String ?? "" }
}

/// 在线仓库 + 内置模块条目
struct ModuleStore {
    var items: [IndexModule] = []
    var warning: String = ""
}

/// 短剧页可切换的数据源（已启用且可用的模块）。
/// 多个模块同时启用时，列表只展示当前选中这一个源的内容。
struct DramaSourceOption: Identifiable, Hashable {
    let id: String
    let name: String
    let adult: Bool
    var displayName: String { name.isEmpty ? id : name }
}

/// a.b.c 版本比较，不合法时返回 false
func isNewerVersion(_ candidate: String, _ current: String) -> Bool {
    func parse(_ v: String) -> [Int] {
        v.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".").map { Int($0) ?? 0 }
    }
    let a = parse(candidate)
    let b = parse(current)
    for i in 0..<max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x > y { return true }
        if x < y { return false }
    }
    return false
}
