import SwiftUI
import AVFoundation
import UIKit
import Combine

// MARK: - 短剧首页（Tab 内容：搜索 + 3 列竖屏网格 + 无限加载 + 顶栏切源）
//
// 数据全部来自 Go 核心（模块），与影视 VOD、旧 hezi1 接口完全隔离。
// 对齐 Android DramaScreen + DramaViewModel：顶栏显示当前模块并可切换、
// 可进模块管理页、可手动刷新；多模块同时启用时只展示当前选中的那一个源。

final class DramaListViewModel: ObservableObject {
    @Published var items: [SeriesItem] = []
    @Published var page = 1
    @Published var more = true
    @Published var isLoading = false
    @Published var error: String?
    @Published var sources: [DramaSourceOption] = []
    @Published var currentSourceName: String?
    @Published var currentSourceId: String?
    @Published var showSourcePicker = false

    private let repo = ModuleDramaRepository.shared
    private var keyword = ""
    private var loadingMore = false
    private var seenRevision: Int64 = .min
    private let maxItems = 300

    init() { load() }

    /// 首次进入 / 搜索：先解析源再拉第一页
    func load() {
        page = 1
        more = true
        seenRevision = repo.sourceRevision
        Task { @MainActor in
            await loadSources()
            await loadPage(1, reset: true)
        }
    }

    /// 回到前台：仅当模块装卸/启用/切源导致版本变化时才重载，否则保持现状（切页零等待）
    func syncIfSourceChanged() {
        if repo.sourceRevision != seenRevision { refresh() }
    }

    /// 手动刷新：回到默认列表，强制重新拉取
    func refresh() {
        keyword = ""
        repo.invalidateSourceCache()
        repo.clearDetailCache()
        load()
    }

    func search(_ kw: String) {
        keyword = kw.trimmingCharacters(in: .whitespacesAndNewlines)
        load()
    }

    /// 切换数据源：写默认源 + 立即重拉，先清空旧列表避免串台
    func switchSource(_ id: String) {
        guard !id.isEmpty else { return }
        keyword = ""
        repo.switchSource(id)
        page = 1
        seenRevision = repo.sourceRevision
        items = []
        error = nil
        showSourcePicker = false
        Task { @MainActor in
            await loadSources()
            await loadPage(1, reset: true)
        }
    }

    func loadMore() {
        guard more, !loadingMore, items.count < maxItems else { return }
        loadingMore = true
        Task { @MainActor in
            let next = page + 1
            let result = await fetchPage(next)
            switch result {
            case .ok(let p):
                let known = Set(items.map(\.id))
                let fresh = p.list.filter { !$0.id.isEmpty && !known.contains($0.id) }
                if fresh.isEmpty {
                    more = false
                } else {
                    page = p.page
                    items = (items + fresh).prefix(maxItems).map { $0 }
                    more = p.more && items.count < maxItems
                }
            case .err:
                more = false
            }
            loadingMore = false
        }
    }

    /// 源解析是纯本地操作（核心内存缓存），但仍切到后台避免偶发 JNI 阻塞主线程
    private func loadSources() async {
        let opts = await repo.sourceOptions()
        let cid = await repo.currentSourceId()
        let name = await repo.currentSourceName()
        await MainActor.run {
            self.sources = opts.value ?? []
            self.currentSourceId = cid
            self.currentSourceName = name
        }
    }

    private func fetchPage(_ p: Int) async -> ModuleResult<SeriesPage> {
        keyword.isEmpty
            ? await repo.lists(page: p)
            : await repo.search(keyword: keyword, page: p)
    }

    @MainActor
    private func loadPage(_ p: Int, reset: Bool) async {
        if reset || items.isEmpty {
            isLoading = true
            error = nil
            if reset { items = [] }
        }
        let result = await fetchPage(p)
        switch result {
        case .ok(let pageData):
            items = pageData.list
            page = pageData.page
            more = pageData.more && items.count < maxItems
        case .err(let m):
            if items.isEmpty { error = m }
            more = false
        }
        isLoading = false
    }
}

struct DramaSeriesView: View {
    @StateObject private var vm = DramaListViewModel()
    @State private var searchInput = ""
    /// 非 nil 时 push 到短剧详情页
    @State private var detailTarget: SeriesItem?
    /// true 时 push 到模块管理页
    @State private var showModules = false

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // 当前模块条：点按切换源
                    HStack(spacing: 6) {
                        Circle().fill(Theme.accent).frame(width: 7, height: 7)
                        Button {
                            vm.showSourcePicker = true
                        } label: {
                            HStack(spacing: 3) {
                                Text(vm.currentSourceName ?? "未选择模块")
                                    .font(.system(size: 13, weight: .semibold))
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 11))
                            }
                            .foregroundColor(Theme.accent)
                        }
                        Spacer()
                    }

                    // 搜索框
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundColor(Theme.textSecondary)
                        TextField("搜索短剧", text: $searchInput)
                            .foregroundColor(Theme.textPrimary)
                            .submitLabel(.search)
                            .onSubmit { startSearch(searchInput) }
                        if !searchInput.isEmpty {
                            Button {
                                searchInput = ""
                                vm.refresh()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(Theme.textSecondary)
                            }
                            .buttonStyle(.plain)
                        }
                        Button("搜索") { startSearch(searchInput) }
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(Theme.accent)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(Theme.surface)
                    .cornerRadius(12)

                    VStack(alignment: .leading, spacing: 12) {
                        SectionTitle(text: searchInput.isEmpty ? "短剧推荐" : "「\(searchInput)」的结果")
                        LoadStateView(isLoading: vm.isLoading && vm.items.isEmpty, error: vm.error) {
                            vm.refresh()
                        }
                        if !vm.items.isEmpty { seriesGrid }
                    }
                }
                .padding()
            }
            .navigationTitle("短剧")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 16) {
                        Button { vm.refresh() } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundColor(Theme.textPrimary)
                        }
                        Button { showModules = true } label: {
                            Image(systemName: "square.grid.2x2")
                                .foregroundColor(Theme.textPrimary)
                        }
                    }
                }
            }
            .oledBackground()
            .background(SeriesDetailPushLink(target: $detailTarget))
            .background(ModulesPushLink(active: $showModules))
        }
        .navigationViewStyle(.stack)
        .onAppear { vm.syncIfSourceChanged() }
        .confirmationDialog("切换短剧模块", isPresented: $vm.showSourcePicker, titleVisibility: .visible) {
            ForEach(vm.sources) { source in
                Button {
                    vm.switchSource(source.id)
                } label: {
                    Text(source.displayName + (source.id == vm.currentSourceId ? "  ✓" : ""))
                }
            }
            Button("管理模块…") { showModules = true }
            Button("取消", role: .cancel) {}
        }
    }

    private var seriesGrid: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                  alignment: .leading, spacing: 14) {
            ForEach(vm.items) { item in
                SeriesCard(item: item) { detailTarget = item }
                    .onAppear {
                        if item.id == vm.items.last?.id && vm.more && !vm.isLoading {
                            vm.loadMore()
                        }
                    }
            }
            if vm.more && !vm.items.isEmpty {
                HStack {
                    Spacer()
                    ProgressView().tint(Theme.accent)
                    Spacer()
                }
                .padding(.vertical, 8)
            }
        }
    }

    private func startSearch(_ kw: String) {
        let w = kw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty else { return }
        searchInput = w
        vm.search(w)
    }
}

/// 短剧卡片：竖屏封面 9:16 + 集数标签
struct SeriesCard: View {
    let item: SeriesItem
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 0) {
                ZStack(alignment: .bottomLeading) {
                    GeometryReader { geo in
                        DramaCoverImage(raw: item.cover, cornerRadius: 10)
                            .frame(height: geo.size.width * 16 / 9)
                    }
                    .aspectRatio(9 / 16, contentMode: .fit)
                    if !item.epText.isEmpty {
                        Text(item.epText)
                            .font(.system(size: 10))
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.65))
                            .cornerRadius(3)
                            .padding(5)
                    }
                }
                Text(item.title.isEmpty ? "未命名" : item.title)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textPrimary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 30, alignment: .topLeading)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
            }
            .background(Theme.surface)
            .cornerRadius(10)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Theme.divider.opacity(0.6), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }
}

/// 隐藏 NavigationLink：短剧详情页 push
struct SeriesDetailPushLink: View {
    @Binding var target: SeriesItem?
    var body: some View {
        NavigationLink(
            destination: SeriesDetailView(item: target ?? SeriesItem(id: "", title: "", cover: "", epText: "", intro: "")),
            isActive: Binding(
                get: { target != nil },
                set: { active in if !active { target = nil } }
            )
        ) { EmptyView() }
    }
}

/// 隐藏 NavigationLink：模块管理页 push
struct ModulesPushLink: View {
    @Binding var active: Bool
    var body: some View {
        NavigationLink(destination: ModulesView(), isActive: $active) { EmptyView() }
    }
}

// MARK: - 短剧详情 + 播放页（竖屏视频竖向放大全屏 + 选集浮层）

final class SeriesDetailViewModel: ObservableObject {
    @Published var detail: SeriesDetail?
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var currentEpisode: SeriesEpisode?

    let player = AVPlayer()
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    /// 视频宽高比（nil=未知）；<1 为竖屏视频
    @Published var videoRatio: Double?
    var isPortraitVideo: Bool {
        if let r = videoRatio, r > 0 { return r < 1 }
        return true
    }

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: AnyCancellable?
    private var rateObservation: AnyCancellable?

    private let repo = ModuleDramaRepository.shared

    func load(id: String) {
        isLoading = true
        errorMessage = nil
        Task { @MainActor in
            let result = await repo.detail(id: id)
            switch result {
            case .ok(let d):
                detail = d
                isLoading = false
                if currentEpisode == nil,
                   let first = d.eps.first(where: { !$0.src.isEmpty }) ?? d.eps.first {
                    play(first)
                }
            case .err(let m):
                isLoading = false
                errorMessage = m
            }
        }
    }

    /// 播放指定集：先经核心 resolve 拿真实地址（签名/解密由核心完成），再交给 AVPlayer
    func play(_ ep: SeriesEpisode) {
        guard let d = detail else { return }
        let index = d.eps.firstIndex(where: { $0.id == ep.id }) ?? 0
        currentEpisode = ep
        errorMessage = nil
        cleanupObservers()
        isLoading = true

        Task { @MainActor in
            let result = await repo.resolve(dramaId: d.drama.id, chapterJSON: ep.id, index: index)
            isLoading = false
            switch result {
            case .ok(let url):
                startPlayback(url)
            case .err(let m):
                errorMessage = m
            }
        }
    }

    private func startPlayback(_ urlString: String) {
        guard let url = URL(string: urlString) else {
            errorMessage = "播放地址无效"
            return
        }
        let item = AVPlayerItem(url: url)
        player.replaceCurrentItem(with: item)

        sizeObservation = item.publisher(for: \.presentationSize)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] size in
                guard let self else { return }
                if size.width > 0, size.height > 0 {
                    self.videoRatio = Double(size.width / size.height)
                }
            }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            DispatchQueue.main.async {
                if observed.status == .failed {
                    self?.errorMessage = observed.error?.localizedDescription ?? "播放失败"
                }
            }
        }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] t in
            guard let self else { return }
            let s = CMTimeGetSeconds(t)
            self.currentTime = s.isFinite ? s : 0
            let d = self.player.currentItem?.duration.seconds ?? 0
            if d.isFinite && d > 0 { self.duration = d }
        }
        rateObservation = player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                self?.isPlaying = (status == .playing)
            }
        player.play()
    }

    func togglePlay() {
        if isPlaying { player.pause() } else { player.play() }
    }

    func seek(to seconds: Double) {
        let target = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
    }

    func cleanup() {
        cleanupObservers()
        player.replaceCurrentItem(with: nil)
    }

    private func cleanupObservers() {
        if let o = timeObserver { player.removeTimeObserver(o); timeObserver = nil }
        statusObservation?.invalidate(); statusObservation = nil
        sizeObservation?.cancel(); sizeObservation = nil
        rateObservation?.cancel(); rateObservation = nil
    }
}

struct SeriesDetailView: View {
    let item: SeriesItem

    @StateObject private var vm = SeriesDetailViewModel()
    @State private var showControls = true
    @State private var isFullscreen = false
    @State private var showEpSheet = false
    @Environment(\.presentationMode) private var presentationMode
    @State private var controlsTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if isFullscreen { fullscreenStage } else { inlineStage }
        }
        .navigationBarHidden(true)
        .onAppear { vm.load(id: item.id) }
        .onDisappear {
            controlsTask?.cancel()
            vm.cleanup()
            if isFullscreen { applyFullscreen(false) }
        }
        .sheet(isPresented: $showEpSheet) { episodeSheet }
        .statusBar(hidden: isFullscreen)
    }

    private var inlineStage: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                playerBox
                    .aspectRatio(vm.videoRatio ?? 9 / 16, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                VStack(spacing: 0) {
                    topBar
                    Spacer().allowsHitTesting(false)
                    inlineControlBar
                }
            }
            .background(Color.black)
            infoPanel
            bottomEpBar
        }
        .background(Theme.background)
    }

    private var inlineControlBar: some View {
        HStack(spacing: 22) {
            Button { vm.togglePlay() } label: {
                Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 20))
            }
            Button { showEpSheet = true } label: {
                Image(systemName: "rectangle.stack").font(.system(size: 16))
            }
            Spacer()
            Button { applyFullscreen(true) } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").font(.system(size: 15))
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.55))
    }

    private var bottomEpBar: some View {
        Button { showEpSheet = true } label: {
            HStack {
                Image(systemName: "rectangle.stack").font(.system(size: 15)).foregroundColor(Theme.accent)
                Text("选集 · \(currentEpLabel)")
                    .font(.system(size: 14)).foregroundColor(Theme.textPrimary)
                Spacer()
                if let d = vm.detail {
                    Text("共\(d.eps.count)集").font(.system(size: 12)).foregroundColor(Theme.textSecondary)
                }
                Image(systemName: "chevron.up").font(.system(size: 12)).foregroundColor(Theme.textSecondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Theme.surfaceElevated)
            .cornerRadius(10)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var infoPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let d = vm.detail {
                    Text(d.drama.title.isEmpty ? item.title : d.drama.title)
                        .font(.system(size: 17, weight: .semibold)).foregroundColor(Theme.textPrimary)
                    if !d.drama.intro.isEmpty {
                        Text(d.drama.intro).font(.system(size: 12)).foregroundColor(Theme.textSecondary)
                    }
                    if !d.drama.epText.isEmpty {
                        Text(d.drama.epText).font(.system(size: 12)).foregroundColor(Theme.accent)
                    }
                } else if vm.isLoading {
                    HStack { Spacer(); ProgressView().tint(Theme.accent); Spacer() }.padding(.top, 20)
                } else if let msg = vm.errorMessage {
                    VStack(spacing: 10) {
                        Text(msg).font(.footnote).foregroundColor(Theme.textSecondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { vm.load(id: item.id) }
                            .font(.footnote.weight(.semibold)).foregroundColor(Theme.accent)
                    }
                    .frame(maxWidth: .infinity).padding(.top, 20)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var currentEpLabel: String {
        guard let ep = vm.currentEpisode else { return "未播放" }
        return "第\(ep.epNo)集"
    }

    private var fullscreenStage: some View {
        ZStack(alignment: .bottom) {
            playerBox.frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 0) {
                topBar
                Spacer().allowsHitTesting(false)
                if showControls { seriesControlBar }
            }
        }
        .ignoresSafeArea()
    }

    private var playerBox: some View {
        ZStack {
            PlayerUIView(player: vm.player)
            Color.black.opacity(0.001)
            if let ep = vm.currentEpisode, let msg = vm.errorMessage {
                VStack(spacing: 8) {
                    Text("播放失败").font(.system(size: 15, weight: .semibold)).foregroundColor(.white)
                    Text(msg).font(.footnote).foregroundColor(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                    Button("重试") { vm.play(ep) }
                        .font(.footnote.weight(.semibold)).foregroundColor(Theme.accent)
                }
                .padding()
            } else if vm.isLoading {
                ProgressView().tint(Theme.accent)
            }
        }
        .background(Color.black)
        .contentShape(Rectangle())
        .onTapGesture {
            if isFullscreen {
                showControls.toggle()
                scheduleControlsHide()
            }
        }
    }

    private func scheduleControlsHide() {
        controlsTask?.cancel()
        guard showControls else { return }
        controlsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation { showControls = false }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button { presentationMode.wrappedValue.dismiss() } label: {
                HStack(spacing: 3) {
                    Image(systemName: "chevron.left").font(.system(size: 18, weight: .semibold))
                    Text("返回").font(.system(size: 14))
                }
            }
            Text(vm.detail?.drama.title.isEmpty == false ? (vm.detail?.drama.title ?? item.title) : item.title)
                .font(.system(size: 15, weight: .semibold)).lineLimit(1)
            Spacer()
        }
        .foregroundColor(.white)
        .padding()
        .background(Color.black.opacity(0.6))
    }

    private var seriesControlBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Text(timeString(vm.currentTime)).font(.system(size: 11, design: .monospaced)).foregroundColor(.white)
                Slider(value: Binding(get: { vm.currentTime }, set: { vm.seek(to: $0) }),
                       in: 0...max(vm.duration, 1)).tint(Theme.accent)
                Text(timeString(vm.duration)).font(.system(size: 11, design: .monospaced)).foregroundColor(.white)
            }
            HStack(spacing: 22) {
                Button { vm.togglePlay() } label: {
                    Image(systemName: vm.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 24))
                }
                Button { showEpSheet = true } label: {
                    Image(systemName: "rectangle.stack").font(.system(size: 18))
                }
                Spacer()
                Button { applyFullscreen(!isFullscreen) } label: {
                    Text(isFullscreen ? "退出全屏" : "全屏").font(.system(size: 13, weight: .medium))
                }
            }
            .font(.system(size: 18)).foregroundColor(.white)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(Color.black.opacity(0.78))
    }

    private var episodeSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("选集").font(.system(size: 16, weight: .semibold)).foregroundColor(Theme.textPrimary)
                if let d = vm.detail {
                    Text("共\(d.eps.count)集").font(.system(size: 12)).foregroundColor(Theme.textSecondary)
                }
                Spacer()
                Button { showEpSheet = false } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 20)).foregroundColor(Theme.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16).padding(.top, 16)

            if let d = vm.detail, !d.eps.isEmpty {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                    ForEach(d.eps) { ep in
                        let selected = vm.currentEpisode?.id == ep.id
                        Button {
                            vm.play(ep)
                            showEpSheet = false
                        } label: {
                            Text(ep.epNo.isEmpty ? "-" : ep.epNo)
                                .font(.system(size: 13, weight: selected ? .bold : .regular))
                                .foregroundColor(selected ? .black : Theme.textPrimary)
                                .frame(maxWidth: .infinity)
                                .frame(height: 42)
                                .background(selected ? Theme.accent : Theme.surfaceElevated)
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
            } else {
                Text("暂无剧集").font(.footnote).foregroundColor(Theme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            }
            Spacer(minLength: 0)
        }
        .background(Theme.background)
    }

    private func applyFullscreen(_ enable: Bool) {
        isFullscreen = enable
        guard enable, !vm.isPortraitVideo else {
            if !enable { restoreOrientation() }
            return
        }
        if #available(iOS 16.0, *) {
            let mask: UIInterfaceOrientationMask = .landscape
            if let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask))
                scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
        } else {
            UIDevice.current.setValue(UIInterfaceOrientation.landscapeRight.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    private func restoreOrientation() {
        if #available(iOS 16.0, *) {
            if let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene }).first {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        } else {
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }

    private func timeString(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let total = Int(s)
        return String(format: "%d:%02d", (total % 3600) / 60, total % 60)
    }
}
