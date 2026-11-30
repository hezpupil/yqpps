import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 短剧模块管理（四 Tab：已安装 / 在线仓库 / 内置 / 手动）
// 对齐 Android ui/modules/ModulesScreen，能力：装卸、启用、默认源、成人风险确认、更新到新版。

final class ModulesViewModel: ObservableObject {
    @Published var tab = 0
    @Published var installed: [SourceModule] = []
    @Published var store = ModuleStore()
    @Published var loadingInstalled = true
    @Published var loadingIndex = false
    @Published var busy = false
    @Published var message: String?
    @Published var pendingInstall: SourceModule?
    @Published var pendingUninstall: SourceModule?
    @Published var showAddressDialog = false
    @Published var urlInput = ""
    @Published var adultChecked = false
    @Published var preferredSource: String?
    @Published var adultConfirmed = false
    @Published var enabled: [String: Bool] = [:]

    private let repository = ModuleRepository.shared
    private let prefs = ModulePreferences.shared

    let tabs = ["已安装", "在线仓库", "内置", "手动"]

    init() { refresh() }

    // MARK: 加载

    func refresh() {
        Task { @MainActor in
            loadingInstalled = true
            let r = await repository.installed()
            switch r {
            case .ok(let list):
                installed = list
            case .err(let m):
                message = "读取已安装模块失败：\(m)"
            }
            loadingInstalled = false
            syncPreferences()
            await loadIndex()
        }
    }

    @MainActor
    func loadIndex() async {
        loadingIndex = true
        let r = await repository.store()
        switch r {
        case .ok(let s):
            store = s
        case .err(let m):
            if store.warning.isEmpty { store.warning = m }
        }
        loadingIndex = false
    }

    func setTab(_ index: Int) {
        if index >= 0 && index < tabs.count { tab = index }
    }

    /// 已安装模块的新版本（来自索引）
    func updateFor(_ module: SourceModule) -> IndexModule? {
        store.items.first { $0.id == module.id && isNewerVersion($0.version, module.version) }
    }

    func isInstalled(_ id: String) -> Bool { installed.contains { $0.id == id } }

    // MARK: 安装

    func installFromIndex(_ entry: IndexModule) {
        Task { @MainActor in
            let r = await repository.prepareIndexed(id: entry.id, bundled: entry.bundled)
            handlePrepare(r)
        }
    }

    func installFromUrl(_ url: String) {
        guard url.hasPrefix("http://") || url.hasPrefix("https://") else {
            message = "下载地址必须以 http:// 或 https:// 开头"
            return
        }
        Task { @MainActor in
            let r = await repository.prepareUrl(url.trimmingCharacters(in: .whitespacesAndNewlines))
            handlePrepare(r)
        }
    }

    func installFromFile(_ url: URL) {
        Task { @MainActor in
            guard let path = copyToCache(url) else {
                message = "无法读取该文件，或文件超过 8MB"
                return
            }
            let r = await repository.prepareFile(path)
            handlePrepare(r)
        }
    }

    @MainActor
    private func handlePrepare(_ r: ModuleResult<SourceModule>) {
        busy = false
        switch r {
        case .ok(let m):
            pendingInstall = m
            adultChecked = false
            adultConfirmed = prefs.adultConfirmed
        case .err(let m):
            message = "准备安装失败：\(m)"
        }
    }

    func confirmInstall() {
        guard let pending = pendingInstall else { return }
        if pending.adult && !prefs.adultConfirmed && !adultChecked {
            message = "安装限制级模块前请先确认已年满 18 周岁"
            return
        }
        Task { @MainActor in
            busy = true
            pendingInstall = nil
            let r = await repository.install(token: pending.token)
            busy = false
            switch r {
            case .ok:
                if pending.adult { prefs.confirmAdult() }
                message = "已安装：\(pending.displayName)"
                ModuleDramaRepository.shared.bumpSourceRevision()
                refresh()
            case .err(let m):
                message = "安装失败：\(m)"
            }
        }
    }

    // MARK: 卸载 / 启用 / 默认源

    func requestUninstall(_ module: SourceModule) { pendingUninstall = module }

    func confirmUninstall() {
        guard let pending = pendingUninstall else { return }
        Task { @MainActor in
            busy = true
            pendingUninstall = nil
            let r = await repository.uninstall(id: pending.id)
            busy = false
            switch r {
            case .ok:
                if prefs.preferredSource == pending.id { prefs.setPreferredSource(nil) }
                message = "已卸载：\(pending.displayName)"
                ModuleDramaRepository.shared.bumpSourceRevision()
                refresh()
            case .err(let m):
                message = "卸载失败：\(m)"
            }
        }
    }

    func toggleEnabled(_ module: SourceModule) {
        prefs.setEnabled(module.id, !prefs.isEnabled(module.id))
        ModuleDramaRepository.shared.bumpSourceRevision()
        syncPreferences()
    }

    func setPreferred(_ module: SourceModule) {
        prefs.setPreferredSource(module.id)
        ModuleDramaRepository.shared.bumpSourceRevision()
        syncPreferences()
        message = "已将 \(module.displayName) 设为默认短剧源"
    }

    func dismissPending() { pendingInstall = nil; pendingUninstall = nil }
    func consumeMessage() { message = nil }

    private func syncPreferences() {
        preferredSource = prefs.preferredSource
        adultConfirmed = prefs.adultConfirmed
        var map: [String: Bool] = [:]
        for m in installed { map[m.id] = prefs.isEnabled(m.id) }
        enabled = map
    }

    /// 把安全域里的 zip 拷贝到缓存目录，返回真实路径给核心
    private func copyToCache(_ url: URL) -> String? {
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        let target = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("module-import.zip")
        do {
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            try FileManager.default.copyItem(at: url, to: target)
            let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            if size > 8 * 1024 * 1024 {
                try? FileManager.default.removeItem(at: target)
                return nil
            }
            return target.path
        } catch {
            return nil
        }
    }
}

// MARK: - 主视图

struct ModulesView: View {
    @StateObject private var vm = ModulesViewModel()
    @State private var showFilePicker = false
    @Environment(\.presentationMode) private var presentationMode

    var body: some View {
        ZStack {
            Theme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                // 顶栏
                HStack(spacing: 12) {
                    Button {
                        presentationMode.wrappedValue.dismiss()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 18, weight: .semibold))
                            Text("返回").font(.system(size: 14))
                        }
                    }
                    Text("短剧模块")
                        .font(.system(size: 16, weight: .semibold))
                    Spacer()
                }
                .foregroundColor(Theme.textPrimary)
                .padding()
                .background(Theme.surface)

                // 四个 Tab
                HStack(spacing: 0) {
                    ForEach(vm.tabs.indices, id: \.self) { i in
                        Button {
                            vm.setTab(i)
                        } label: {
                            VStack(spacing: 6) {
                                Text(vm.tabs[i])
                                    .font(.system(size: 13, weight: vm.tab == i ? .semibold : .regular))
                                    .foregroundColor(vm.tab == i ? Theme.accent : Theme.textSecondary)
                                Rectangle()
                                    .fill(vm.tab == i ? Theme.accent : Color.clear)
                                    .frame(height: 2)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 8)
                .background(Theme.surface)

                // Tab 内容
                Group {
                    switch vm.tab {
                    case 0: installedTab
                    case 1: catalogTab(bundled: false)
                    case 2: catalogTab(bundled: true)
                    default: manualTab
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if vm.busy {
                ZStack {
                    Color.black.opacity(0.5).ignoresSafeArea()
                    VStack(spacing: 12) {
                        ProgressView().tint(Theme.accent)
                        Text("正在处理模块…").font(.footnote).foregroundColor(Theme.textPrimary)
                    }
                    .padding(24)
                    .background(Theme.surfaceElevated)
                    .cornerRadius(12)
                }
            }
        }
        .navigationBarHidden(true)
        .alert("提示", isPresented: Binding(
            get: { vm.message != nil },
            set: { _ in vm.consumeMessage() }
        )) {
            Button("好的", role: .cancel) { vm.consumeMessage() }
        } message: {
            Text(vm.message ?? "")
        }
        .sheet(item: $vm.pendingInstall) { pending in installDialog(pending) }
        .alert("卸载模块？", isPresented: Binding(
            get: { vm.pendingUninstall != nil },
            set: { present in if !present { vm.dismissPending() } }
        )) {
            Button("取消", role: .cancel) { vm.dismissPending() }
            Button("确认卸载", role: .destructive) { vm.confirmUninstall() }
        } message: {
            Text("模块将从本机删除，追剧记录与缓存不会被清除。")
        }
        .alert("输入模块下载地址", isPresented: $vm.showAddressDialog) {
            TextField("https://example.com/module.zip", text: $vm.urlInput)
                .autocapitalization(.none)
                .disableAutocorrection(true)
            Button("取消", role: .cancel) { vm.showAddressDialog = false }
            Button("下一步") {
                let url = vm.urlInput
                vm.showAddressDialog = false
                vm.installFromUrl(url)
            }
        } message: {
            Text("支持指向 manifest.json + main.js 打包的 zip 文件，最大 8MB。")
        }
        .sheet(isPresented: $showFilePicker) {
            DocumentPicker { url in vm.installFromFile(url) }
        }
    }

    // MARK: 已安装

    private var installedTab: some View {
        Group {
            if vm.loadingInstalled {
                VStack { ProgressView().tint(Theme.accent) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.installed.isEmpty {
                EmptyHint(title: "还没有安装短剧模块",
                          hint: "去「在线仓库」或「内置」安装一个，就能在短剧页看到内容。")
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(vm.installed) { module in
                            installedCard(module)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }

    private func installedCard(_ module: SourceModule) -> some View {
        let update = vm.updateFor(module)
        let isOn = vm.enabled[module.id] ?? true
        let isDefault = vm.preferredSource == module.id
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(module.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                if module.adult { AdultBadge() }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { isOn },
                    set: { _ in vm.toggleEnabled(module) }
                ))
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: Theme.accent))
            }
            Text("\(module.id)  ·  v\(module.version)")
                .font(.system(size: 11))
                .foregroundColor(Theme.textSecondary)
            if !module.description.isEmpty {
                Text(module.description)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
            }
            if module.isBroken {
                Text("加载失败：\(module.error)")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.danger)
            }
            HStack(spacing: 10) {
                if let update {
                    SmallButton("更新到 \(update.version)") { vm.installFromIndex(update) }
                }
                if isDefault {
                    Text("当前默认").font(.system(size: 11)).foregroundColor(Theme.accent)
                } else {
                    SmallButton("设为默认") { vm.setPreferred(module) }
                }
                SmallButton("卸载", warning: true) { vm.requestUninstall(module) }
                Spacer()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .cornerRadius(12)
    }

    // MARK: 在线仓库 / 内置

    private func catalogTab(bundled: Bool) -> some View {
        VStack(spacing: 0) {
            if !bundled {
                HStack {
                    Spacer()
                    Button {
                        Task { await vm.loadIndex() }
                    } label: {
                        Text("刷新仓库").font(.system(size: 12)).foregroundColor(Theme.accent)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
            }
            if !vm.store.warning.isEmpty {
                Text(vm.store.warning)
                    .font(.system(size: 11))
                    .foregroundColor(Theme.danger)
                    .padding(.horizontal, 12)
                    .padding(.top, 4)
            }
            if vm.loadingIndex {
                VStack { ProgressView().tint(Theme.accent) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let entries = vm.store.items.filter { $0.bundled == bundled && !vm.isInstalled($0.id) }
                if entries.isEmpty {
                    EmptyHint(
                        title: bundled ? "内置模块都已安装" : "在线仓库暂无可安装模块",
                        hint: bundled ? "也可以在「手动」里安装本地 zip。" : "检查网络后点「刷新仓库」重试。"
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(entries) { entry in indexCard(entry) }
                        }
                        .padding(12)
                    }
                }
            }
        }
    }

    private func indexCard(_ entry: IndexModule) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(entry.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.textPrimary)
                if entry.adult { AdultBadge() }
                Spacer()
            }
            Text("\(entry.id)  ·  v\(entry.version)")
                .font(.system(size: 11))
                .foregroundColor(Theme.textSecondary)
            if !entry.description.isEmpty {
                Text(entry.description)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.textSecondary)
            }
            if entry.adult {
                Text("限制级：仅限成年用户自行安装，内容风险自负。")
                    .font(.system(size: 11))
                    .foregroundColor(Theme.danger)
            }
            SmallButton("安装") { vm.installFromIndex(entry) }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        .cornerRadius(12)
    }

    // MARK: 手动

    private var manualTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("手动安装模块")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(Theme.textPrimary)
            Text("模块是包含 manifest.json 与 main.js 的 zip 文件（最大 8MB）。安装前会显示模块详情，限制级模块需成年用户确认。")
                .font(.system(size: 12))
                .foregroundColor(Theme.textSecondary)
            Button {
                showFilePicker = true
            } label: {
                Text("选择本地 zip 文件").frame(maxWidth: .infinity)
            }
            .buttonStyle(AccentButtonStyle())
            Button {
                vm.showAddressDialog = true
            } label: {
                Text("输入网络 zip 地址")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(Theme.accent)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.accent, lineWidth: 1))
            }
            Spacer()
        }
        .padding(16)
    }

    // MARK: 安装确认弹窗

    private func installDialog(_ pending: SourceModule) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(pending.previous.isEmpty ? "安装 \(pending.displayName)？" : "更新 \(pending.displayName)？")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(Theme.textPrimary)
            Text("ID：\(pending.id)")
                .font(.system(size: 12)).foregroundColor(Theme.textSecondary)
            Text(pending.previous.isEmpty
                 ? "版本：\(pending.version)"
                 : "版本：\(pending.previous) → \(pending.version)")
                .font(.system(size: 12)).foregroundColor(Theme.textSecondary)
            if !pending.description.isEmpty {
                Text(pending.description)
                    .font(.system(size: 12)).foregroundColor(Theme.textPrimary)
            }
            if pending.adult {
                Text("限制级模块：仅限成年用户自行安装与使用，内容风险由使用者自行承担。")
                    .font(.system(size: 12)).foregroundColor(Theme.danger)
                if !vm.adultConfirmed {
                    Toggle("我已年满 18 周岁", isOn: $vm.adultChecked)
                        .font(.system(size: 12))
                        .toggleStyle(SwitchToggleStyle(tint: Theme.accent))
                }
            }
            if !pending.hosts.isEmpty {
                Text("访问域名：\(pending.hosts.prefix(4).joined(separator: "、"))")
                    .font(.system(size: 11)).foregroundColor(Theme.textSecondary)
                    .lineLimit(2)
            }
            HStack(spacing: 12) {
                Button {
                    vm.dismissPending()
                } label: {
                    Text("取消").frame(maxWidth: .infinity)
                }
                .buttonStyle(AccentButtonStyle(enabled: false))
                Button {
                    vm.confirmInstall()
                } label: {
                    Text("确认安装").frame(maxWidth: .infinity)
                }
                .buttonStyle(AccentButtonStyle())
            }
            .padding(.top, 8)
        }
        .padding(20)
        .background(Theme.surface)
    }
}

// MARK: - 小组件

private struct SmallButton: View {
    let text: String
    var warning = false
    let action: () -> Void

    init(_ text: String, warning: Bool = false, action: @escaping () -> Void) {
        self.text = text
        self.warning = warning
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(text)
                .font(.system(size: 12))
                .foregroundColor(warning ? Theme.danger : Theme.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Theme.surfaceElevated)
                .cornerRadius(8)
        }
        .buttonStyle(.plain)
    }
}

private struct AdultBadge: View {
    var body: some View {
        Text("限制级")
            .font(.system(size: 9))
            .foregroundColor(.white)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Theme.danger)
            .cornerRadius(4)
    }
}

private struct EmptyHint: View {
    let title: String
    let hint: String

    var body: some View {
        VStack(spacing: 8) {
            Text(title).font(.system(size: 14)).foregroundColor(Theme.textSecondary)
            Text(hint).font(.system(size: 12)).foregroundColor(Theme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

// MARK: - 本地 zip 文件选择器

private struct DocumentPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.zip], asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = false
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) }
        }
    }
}
