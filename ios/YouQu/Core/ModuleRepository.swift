import Foundation

/// 调用结果（对齐 Android ApiResult）
enum ModuleResult<T> {
    case ok(T)
    case err(String)

    var value: T? {
        if case .ok(let v) = self { return v }
        return nil
    }

    var message: String {
        if case .err(let m) = self { return m }
        return ""
    }
}

/// 短剧模块管理仓库：直接复用 Go 核心已有的 5 个 action，
/// modules / moduleIndex / prepareModule / installModule / uninstallModule。
final class ModuleRepository {

    static let shared = ModuleRepository()
    private init() {}

    /// 已安装模块。注意：modules() 返回的条目天然都是已安装，installed 字段为默认值 false。
    func installed() async -> ModuleResult<[SourceModule]> {
        let r = await call { ["action": "modules"] }
        switch r {
        case .ok(let data):
            let arr = data["items"] as? [Any] ?? []
            let list = arr.compactMap { item -> SourceModule? in
                guard let o = item as? [String: Any] else { return nil }
                return SourceModule.from(o).asInstalled()
            }
            return .ok(list)
        case .err(let m):
            return .err(m)
        }
    }

    /// 在线仓库 + 内置模块条目
    func store() async -> ModuleResult<ModuleStore> {
        let r = await call { ["action": "moduleIndex"] }
        switch r {
        case .ok(let data):
            var store = ModuleStore()
            let arr = data["items"] as? [Any] ?? []
            store.items = arr.compactMap { item -> IndexModule? in
                guard let o = item as? [String: Any] else { return nil }
                return IndexModule.from(o)
            }
            store.warning = data["warning"] as? String ?? ""
            return .ok(store)
        case .err(let m):
            return .err(m)
        }
    }

    /// 从在线仓库或内置条目准备安装，返回带 token 的预览
    func prepareIndexed(id: String, bundled: Bool) async -> ModuleResult<SourceModule> {
        let r = await call { [
            "action": "prepareModule",
            "source": id,
            "bundled": bundled
        ] }
        return decodePrepare(r)
    }

    /// 从 http(s) 地址准备安装
    func prepareUrl(_ url: String) async -> ModuleResult<SourceModule> {
        let r = await call { ["action": "prepareModule", "url": url] }
        return decodePrepare(r)
    }

    /// 从本地 zip 路径准备安装
    func prepareFile(_ path: String) async -> ModuleResult<SourceModule> {
        let r = await call { ["action": "prepareModule", "file": path] }
        return decodePrepare(r)
    }

    private func decodePrepare(_ r: ModuleResult<[String: Any]>) -> ModuleResult<SourceModule> {
        switch r {
        case .ok(let data):
            let m = SourceModule.from(data)
            if m.token.isEmpty {
                return .err("核心未返回安装令牌，请重试")
            }
            return .ok(m)
        case .err(let m):
            return .err(m)
        }
    }

    /// 落盘安装，token 只能使用一次
    func install(token: String) async -> ModuleResult<String> {
        let r = await call { ["action": "installModule", "token": token] }
        switch r {
        case .ok(let data):
            return .ok(data["source"] as? String ?? "")
        case .err(let m):
            return .err(m)
        }
    }

    func uninstall(id: String) async -> ModuleResult<Void> {
        let r = await call { ["action": "uninstallModule", "source": id] }
        switch r {
        case .ok:
            return .ok(())
        case .err(let m):
            return .err(m)
        }
    }

    /// 统一把同步的 NativeCore.call 切到后台线程执行，避免阻塞主线程。
    /// NativeCore 内部已有串行队列保证 goja 不被并发访问。
    private func call(_ payload: @escaping () -> [String: Any]) async -> ModuleResult<[String: Any]> {
        let p = payload()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = NativeCore.call(p)
                switch result {
                case .ok(let data):
                    continuation.resume(returning: .ok(data))
                case .err(let message):
                    continuation.resume(returning: .err(message))
                }
            }
        }
    }
}
