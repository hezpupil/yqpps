import Foundation

/// Go 短剧核心 C ABI 桥接（对齐 Android 的 NativeCore.kt）。
///
/// 底层是移植自 guoapp（GPLv3）的 Go + goja 引擎，负责执行短剧模块 JS、
/// 网络请求与媒体解析。静态库 `libYouQuDuanju.a` 由 CI 在编译 IPA 前现场编译，
/// 通过桥接头暴露的 `DuanjuRequest` / `DuanjuFree` 两个 C 函数调用。
///
/// 通信协议与 guoapp NativeRequest 一致：
///   请求 `{"action":"...", ...}`  ->  返回 `{"ok":bool,"data":...}`
enum NativeCore {

    /// 核心是否可用：静态库在编译期链接，运行时调用失败会在 call 里返回错误包。
    /// 这里始终返回 true，实际可用性由 call 结果体现。
    static var isAvailable: Bool { true }

    /// goja 运行时不是并发安全的，核心也没有全局锁。
    /// 所有入口必须串行化到同一队列，禁止并发调用底层 C 函数。
    private static let queue = DispatchQueue(label: "com.youqu.vod.duanju.core", qos: .userInitiated)

    /// 核心数据目录是否已初始化
    private static var initialized = false

    /// 调用结果：成功带 data 字典，失败带可读原因
    enum CoreResult {
        case ok([String: Any])
        case err(String)

        var isOk: Bool {
            if case .ok = self { return true }
            return false
        }

        /// 取字符串字段
        func string(_ key: String) -> String {
            guard case .ok(let data) = self else { return "" }
            return data[key] as? String ?? ""
        }

        /// 取布尔字段
        func bool(_ key: String) -> Bool {
            guard case .ok(let data) = self else { return false }
            return data[key] as? Bool ?? false
        }

        /// 取数组字段
        func array(_ key: String) -> [[String: Any]] {
            guard case .ok(let data) = self else { return [] }
            return data[key] as? [[String: Any]] ?? []
        }

        /// 取原始 data 字典
        var data: [String: Any] {
            guard case .ok(let d) = self else { return [:] }
            return d
        }
    }

    /// 初始化核心数据目录（必须在任何业务请求前调用一次）。
    /// 目录用 App 沙盒的 Application Support / Caches，模块 / 缓存 / 下载都落在这里。
    /// 用 queue.sync 保证与业务调用串行，避免初始化与请求并发。
    static func initialize() {
        queue.sync {
            guard !initialized else { return }
            let fm = FileManager.default
            let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!

            let root = appSupport.appendingPathComponent("duanju", isDirectory: true)
            let cache = caches.appendingPathComponent("duanju", isDirectory: true)
            let downloads = root.appendingPathComponent("downloads", isDirectory: true)
            for dir in [root, cache, downloads] {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            let payload: [String: Any] = [
                "action": "initialize",
                "directory": root.path,
                "cache": cache.path,
                "downloads": downloads.path
            ]
            let resp = requestUnsafe(payload)
            if resp.isOk { initialized = true }
        }
    }

    /// 确保已初始化（业务层统一入口，避免遗漏 initialize）
    private static func ensureInitialized() {
        if !initialized { initialize() }
    }

    /// 向核心发送一个 JSON 请求并解析 envelope。
    /// 所有调用串行化；核心返回的字符串由 DuanjuFree 释放，避免内存泄漏。
    static func call(_ payload: [String: Any]) -> CoreResult {
        ensureInitialized()
        return queue.sync { requestUnsafe(payload) }
    }

    /// 底层实际调用（调用方必须已持有 queue 串行锁）
    private static func requestUnsafe(_ payload: [String: Any]) -> CoreResult {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return .err("短剧核心请求序列化失败")
        }

        // C 函数签名：char* DuanjuRequest(char*) / void DuanjuFree(char*)
        // withCString 提供 UnsafePointer<CChar>（const），而 Go c-archive 生成的原型是 char*，
        // 故用 UnsafeMutablePointer(mutating:) 转换。Go 侧仅用 C.GoString 读取、不修改该内存，安全。
        let response: String = json.withCString { input in
            let mutableInput = UnsafeMutablePointer(mutating: input)
            guard let out = DuanjuRequest(mutableInput) else {
                return #"{"ok":false,"error":"短剧核心返回空"}"#
            }
            defer { DuanjuFree(out) }
            return String(cString: out)
        }

        guard let respData = response.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: respData)) as? [String: Any] else {
            return .err("短剧核心返回解析失败")
        }
        if obj["ok"] as? Bool == true {
            return .ok(obj["data"] as? [String: Any] ?? [:])
        }
        let msg = obj["error"] as? String ?? ""
        return .err(msg.isEmpty ? "短剧核心请求失败" : msg)
    }

    /// 播放会话序号：切集必须递增，核心据此取消上一次播放
    private static var sequence: Int64 = 0
    static func nextSequence() -> Int64 {
        sequence += 1
        return sequence
    }
}
