import SwiftUI
import UIKit

/// Small in-memory cache for thumbnails.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()
    private let cache = NSCache<NSURL, UIImage>()
    init() { cache.countLimit = 400 }
    func image(for url: URL) -> UIImage? { cache.object(forKey: url as NSURL) }
    func set(_ image: UIImage, for url: URL) { cache.setObject(image, forKey: url as NSURL) }
}

/// Loads an image from a Frigate server. With `refresh` set it reloads periodically
/// while visible and keeps showing the previous frame until the next one arrives.
struct RemoteImage: View {
    let url: URL?
    var session: URLSession = .shared
    var refresh: TimeInterval? = nil
    var contentMode: ContentMode = .fill
    /// Shown from the cache until `url` has loaded, e.g. a smaller image of the same scene.
    var placeholder: URL? = nil

    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Theme.placeholder
            if let image = image ?? placeholder.flatMap(ImageCache.shared.image(for:)) {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .transition(.opacity)
            }
            if image == nil && failed {
                Image(systemName: "photo").foregroundStyle(Theme.textSecondary.opacity(0.5))
            }
        }
        .clipped()
        // Also when the interval changes: a tile loaded while its camera was offline (no refresh)
        // otherwise never started refreshing once the camera came online, and stayed blank.
        .task(id: LoadKey(url: url, refresh: refresh)) { await load() }
    }

    private struct LoadKey: Hashable {
        let url: URL?
        let refresh: TimeInterval?
    }

    private func load() async {
        guard let url else { return }
        if refresh == nil, let cached = ImageCache.shared.image(for: url) {
            image = cached
            return
        }
        // A picture that loads once gets two more tries when Frigate did not answer (a timeout,
        // a 5xx while it is busy): one slow moment left object cards empty for good.
        var retries = 0
        repeat {
            var req = URLRequest(url: url)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            ProxyHeaders.apply(to: &req)
            let token = try? await OAuthAuth.validToken(for: url)
            if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            var result = try? await session.data(for: req)
            if let http = result?.1 as? HTTPURLResponse,
               OAuthAuth.applies(to: url),
               OAuthAuth.isAuthChallenge(http, for: url, body: result?.0),
               let fresh = try? await OAuthAuth.refreshAfterUnauthorized(for: url, failedToken: token) {
                req.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
                result = try? await session.data(for: req)
            }
            let status = (result?.1 as? HTTPURLResponse)?.statusCode ?? 200
            if let (data, _) = result, status < 300, let img = await decode(data) {
                image = img
                failed = false
                ImageCache.shared.set(img, for: url)
            } else if refresh == nil, retries < 2, status >= 500 || result == nil, !Task.isCancelled {
                retries += 1
                try? await Task.sleep(for: .seconds(2 * Double(retries)))
                continue
            } else if image == nil {
                failed = true
            }
            guard let refresh else { return }
            try? await Task.sleep(for: .seconds(refresh))
            // Not while nobody can see it (on the Mac also a covered or minimised window).
            while !AppVisibility.shared.isVisible && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
            }
        } while !Task.isCancelled
    }

    private func decode(_ data: Data) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            UIImage(data: data)?.preparingForDisplay()
        }.value
    }
}
