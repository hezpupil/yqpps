import SwiftUI
import UIKit

/// 短剧封面加载器：核心返回的是第三方 CDN 直链，普遍带防盗链，
/// 裸 GET 会被 403（封面一片空白）。补桌面浏览器 UA + 同源 Referer，
/// 覆盖绝大多数只校验 Referer 是否为自身域名的图床。对齐 Android CoverRequests.kt。
final class DramaCoverLoader {
    static let shared = DramaCoverLoader()

    private static let ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Safari/537.36"

    private let memory = NSCache<NSString, UIImage>()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 3
        config.urlCache = URLCache(memoryCapacity: 12 * 1024 * 1024,
                                   diskCapacity: 48 * 1024 * 1024,
                                   diskPath: "youqu-drama-covers")
        return URLSession(configuration: config)
    }()

    private init() {
        memory.countLimit = 120
        memory.totalCostLimit = 24 * 1024 * 1024
    }

    func cached(_ key: String) -> UIImage? { memory.object(forKey: key as NSString) }

    func load(_ urlString: String) async -> UIImage? {
        guard let url = URL(string: urlString) else { return nil }
        let key = urlString as NSString
        if let hit = memory.object(forKey: key) { return hit }

        var request = URLRequest(url: url)
        request.setValue(Self.ua, forHTTPHeaderField: "User-Agent")
        if let scheme = url.scheme, let host = url.host, !host.isEmpty {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse,
               !(200..<300).contains(http.statusCode) { return nil }
            guard !Task.isCancelled, let image = UIImage(data: data) else { return nil }
            memory.setObject(image, forKey: key, cost: data.count)
            return image
        } catch {
            return nil
        }
    }
}

/// 短剧竖屏封面：懒加载 + 防抖 + 离屏取消，未加载时显示占位动图。
struct DramaCoverImage: View {
    let raw: String
    var cornerRadius: CGFloat = 10

    @State private var image: UIImage?
    @State private var failed = false
    @State private var loadTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Theme.surfaceElevated)
            if let ui = image {
                Image(uiImage: ui).resizable().scaledToFill()
            } else if failed {
                Image(systemName: "film")
                    .font(.system(size: 22))
                    .foregroundColor(Theme.textSecondary)
            } else {
                CoverLoadingMotion()
            }
        }
        .clipped()
        .cornerRadius(cornerRadius)
        .onAppear(perform: arm)
        .onDisappear(perform: cancel)
    }

    private func arm() {
        guard loadTask == nil, image == nil, !failed, !raw.isEmpty else { return }
        if let hit = DramaCoverLoader.shared.cached(raw) {
            image = hit
            return
        }
        loadTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let loaded = await DramaCoverLoader.shared.load(raw)
            guard !Task.isCancelled else { return }
            if let loaded { image = loaded } else { failed = true }
            loadTask = nil
        }
    }

    private func cancel() {
        loadTask?.cancel()
        loadTask = nil
        if image == nil { failed = false }
    }
}
