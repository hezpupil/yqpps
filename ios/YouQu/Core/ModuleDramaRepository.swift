import Foundation

/// 短剧模块数据层（走 Go 核心 + guoapp 模块）。
/// 与影视 VOD、旧 hezi1 DramaSeriesAPI 完全隔离：所有数据来自 NativeCore，
/// 映射到既有短剧模型，UI 层无需感知数据源切换。
final class ModuleDramaRepository {

    static let shared = ModuleDramaRepository()
    private init() {}

    /// 首页默认分类：仅红果支持；其他模块用空串走各自推荐流
    private let homeCategory = "short_play"
    private let noModuleHint = "尚未安装或启用任何短剧模块，请到短剧页右上角「模块」安装并启用"

    // MARK: - 源缓存 / 版本

    private let sourceLock = NSLock()
    private var cachedModules: [SourceModule]?
    private var cachedModulesAt = Date.distantPast
    private let modulesTTL: TimeInterval = 5

    /// 模块装卸、启用状态或默认源变化后自增；短剧页回到前台比对，变化了才重新拉数据
    private let revisionLock = NSLock()
    private var _sourceRevision: Int64 = 0
    var sourceRevision: Int64 {
        revisionLock.lock(); defer { revisionLock.unlock() }
        return _sourceRevision
    }

    /// 源变化：清缓存 + 详情缓存 + 版本号自增
    func bumpSourceRevision() {
        revisionLock.lock(); _sourceRevision += 1; revisionLock.unlock()
        invalidateSourceCache()
        clearDetailCache()
    }

    func invalidateSourceCache() {
        sourceLock.lock()
        cachedModules = nil
        cachedModulesAt = .distantPast
        sourceLock.unlock()
    }

    // MARK: - 详情缓存（详情页与播放页共用，避免进播放页重复请求）

    private let detailLock = NSLock()
    private var detailCache: [String: SeriesDetail] = [:]

    func clearDetailCache() {
        detailLock.lock(); detailCache.removeAll(); detailLock.unlock()
    }

    // MARK: - 已安装模块（短 TTL 缓存，避免每次翻页都过 JNI）

    private func modules() async -> [SourceModule] {
        sourceLock.lock()
        if let cached = cachedModules, Date().timeIntervalSince(cachedModulesAt) < modulesTTL {
            sourceLock.unlock()
            return cached
        }
        sourceLock.unlock()

        let list = (await ModuleRepository.shared.installed()).value ?? []

        sourceLock.lock()
        cachedModules = list
        cachedModulesAt = Date()
        sourceLock.unlock()
        return list
    }

    /// 当前生效源 id；无可用模块时返回 nil
    func currentSourceId() async -> String? { await activeSource() }

    /// 当前生效源的显示名，用于顶栏标识
    func currentSourceName() async -> String? {
        guard let id = await activeSource() else { return nil }
        return (await modules()).first { $0.id == id }?.displayName
    }

    /// 可切换数据源（已启用、加载无错误，成人模块需用户已确认年龄）
    func sourceOptions() async -> ModuleResult<[DramaSourceOption]> {
        let all = await modules()
        if all.isEmpty { return .err(noModuleHint) }
        let prefs = ModulePreferences.shared
        let usable = all.filter { m in
            !m.id.isEmpty && !m.isBroken && prefs.isEnabled(m.id) &&
                (!m.adult || prefs.adultConfirmed)
        }.map { DramaSourceOption(id: $0.id, name: $0.displayName, adult: $0.adult) }
        return usable.isEmpty ? .err(noModuleHint) : .ok(usable)
    }

    /// 切换源：写默认源 + 失效缓存。下次启动仍是用户选中的这个源。
    func switchSource(_ id: String) {
        ModulePreferences.shared.setPreferredSource(id)
        bumpSourceRevision()
    }

    /// 当前生效源：用户指定默认源 > 红果 > 其他已启用模块。
    /// 成人模块只有用户确认过年龄限制后才会被自动选中。
    private func activeSource() async -> String? {
        let candidates = (await modules()).filter { !$0.id.isEmpty && !$0.isBroken }
        let prefs = ModulePreferences.shared

        if let preferred = prefs.preferredSource,
           let match = candidates.first(where: { $0.id == preferred }),
           prefs.isEnabled(preferred),
           (!match.adult || prefs.adultConfirmed) {
            return preferred
        }
        if let hg = candidates.first(where: { $0.id == "hongguo" && prefs.isEnabled($0.id) }) {
            return hg.id
        }
        return candidates.first {
            prefs.isEnabled($0.id) && (!$0.adult || prefs.adultConfirmed)
        }?.id
    }

    // MARK: - 列表 / 搜索 / 详情 / 解析

    /// 首页列表
    func lists(page: Int, category: String? = nil) async -> ModuleResult<SeriesPage> {
        guard let src = await activeSource() else { return .err(noModuleHint) }
        let cat = category ?? (src == "hongguo" ? homeCategory : "")
        let r = await call { [
            "action": "catalog",
            "source": src,
            "category": cat,
            "page": page
        ] }
        return mapPage(r, fallback: page)
    }

    /// 搜索
    func search(keyword: String, page: Int) async -> ModuleResult<SeriesPage> {
        guard let src = await activeSource() else { return .err(noModuleHint) }
        let r = await call { [
            "action": "search",
            "source": src,
            "query": keyword,
            "page": page
        ] }
        return mapPage(r, fallback: page)
    }

    /// 详情（带缓存）
    func detail(id: String) async -> ModuleResult<SeriesDetail> {
        detailLock.lock()
        let cached = detailCache[id]
        detailLock.unlock()
        if let cached { return .ok(cached) }

        let r = await call { ["action": "detail", "drama": ["id": id]] }
        switch r {
        case .ok(let data):
            let parsed = mapDetail(data, fallbackId: id)
            if !parsed.eps.isEmpty {
                detailLock.lock()
                if detailCache.count >= 20 { detailCache.removeAll() }
                detailCache[id] = parsed
                detailLock.unlock()
            }
            return .ok(parsed)
        case .err(let m):
            return .err(m)
        }
    }

    /// 解析真实播放 URL。核心返回本机代理地址（127.0.0.1:port/xxx），
    /// 签名/解密由核心内部完成，App 只需把这个 URL 交给 AVPlayer。
    func resolve(dramaId: String, chapterJSON: String, index: Int) async -> ModuleResult<String> {
        var chapter: [String: Any] = [:]
        if let data = chapterJSON.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            chapter = obj
        }
        let r = await call { [
            "action": "resolve",
            "sequence": NativeCore.nextSequence(),
            "drama": ["id": dramaId],
            "chapter": chapter,
            "index": index
        ] }
        switch r {
        case .ok(let data):
            let url = data["url"] as? String ?? ""
            return url.isEmpty ? .err("未返回播放地址") : .ok(url)
        case .err(let m):
            return .err(friendlyResolveError(m))
        }
    }

    /// 红果私有取流接口近期频繁被封，把冗长技术错误收敛成可行动提示
    private func friendlyResolveError(_ raw: String) -> String {
        if raw.contains("接口未返回有效数据") || raw.contains("未提供公开播放地址") {
            return "红果上游取流接口暂时不可用（官方近期频繁封禁），当前仅前几集试看可播，请稍后重试或切换其他短剧源"
        }
        if raw.contains("HTTP 404") {
            return "红果上游播放地址已失效，请稍后重试或切换其他短剧源"
        }
        return raw
    }

    // MARK: - 映射

    private func mapPage(_ r: ModuleResult<[String: Any]>, fallback: Int) -> ModuleResult<SeriesPage> {
        switch r {
        case .ok(let data):
            let arr = data["items"] as? [Any] ?? []
            let list: [SeriesItem] = arr.compactMap { raw in
                guard let o = raw as? [String: Any] else { return nil }
                let episodes = intValue(o["episodes"])
                let epText = episodes > 0
                    ? "\(episodes)集"
                    : (o["category"] as? String ?? "")
                return SeriesItem(
                    id: str(o["id"]),
                    title: {
                        let t = str(o["title"]); return t.isEmpty ? (str(o["name"]) ) : t
                    }(),
                    cover: str(o["cover"]),
                    epText: epText,
                    intro: str(o["description"])
                )
            }
            let p = intValue(data["page"])
            return .ok(SeriesPage(
                list: list,
                page: p > 0 ? p : fallback,
                more: data["hasMore"] as? Bool ?? false
            ))
        case .err(let m):
            return .err(m)
        }
    }

    private func mapDetail(_ data: [String: Any], fallbackId: String) -> SeriesDetail {
        let drama = data["drama"] as? [String: Any] ?? [:]
        let did = str(drama["id"])
        let info = SeriesInfo(
            id: did.isEmpty ? fallbackId : did,
            title: {
                let t = str(drama["title"]); return t.isEmpty ? str(drama["name"]) : t
            }(),
            cover: str(drama["cover"]),
            intro: str(drama["description"]),
            epText: {
                let e = intValue(drama["episodes"])
                return e > 0 ? "全\(e)集" : ""
            }()
        )
        let chapters = data["chapters"] as? [Any] ?? []
        let eps: [SeriesEpisode] = chapters.enumerated().compactMap { offset, raw in
            guard let c = raw as? [String: Any] else { return nil }
            // id 用章节原始 JSON，resolve 时直接回传给核心
            let chapterJSON = jsonString(c) ?? "{}"
            let no = intValue(c["currentEpisode"])
            let epNo = no > 0 ? "\(no)" : "\(offset + 1)"
            return SeriesEpisode(
                id: chapterJSON,
                epNo: epNo,
                title: str(c["title"]),
                src: str(c["videoUrl"])
            )
        }
        return SeriesDetail(drama: info, eps: eps)
    }

    // MARK: - 内部工具

    /// JNI / C 调用是同步阻塞的（网络请求在 Go 侧完成），必须切到后台线程。
    private func call(_ payload: @escaping () -> [String: Any]) async -> ModuleResult<[String: Any]> {
        let p = payload()
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                switch NativeCore.call(p) {
                case .ok(let data):
                    continuation.resume(returning: .ok(data))
                case .err(let message):
                    continuation.resume(returning: .err(message))
                }
            }
        }
    }

    private func str(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private func intValue(_ v: Any?) -> Int {
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String, let i = Int(s) { return i }
        return 0
    }

    private func jsonString(_ obj: [String: Any]) -> String? {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
