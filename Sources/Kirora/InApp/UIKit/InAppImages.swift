#if canImport(UIKit) && !os(watchOS)
import ImageIO
import UIKit

/// Images for messages: only `https`, and never with cookies. Kept decoded in memory while
/// the app runs, and as downloaded on disk in Caches (which iOS may clear), as the image's
/// server allows, so the inbox doesn't download them again at each launch.
@MainActor
final class InAppImages {
    static let shared = InAppImages()

    private let cache: NSCache<NSURL, UIImage> = {
        let cache = NSCache<NSURL, UIImage>()
        cache.totalCostLimit = 50 * 1024 * 1024
        return cache
    }()
    /// Images being loaded: a second view asking for one waits for the same load.
    private var loading: [NSURL: Task<UIImage?, Never>] = [:]
    // Not Kirora's API, but its rules: no cookies, and a total time, so an image that
    // trickles in can't hold a request open. Unlike the API, it may be cached.
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.kirora(idle: 15, total: 30)
        configuration.requestCachePolicy = .useProtocolCachePolicy
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("io.kirora.sdk/images", isDirectory: true)
        configuration.urlCache = URLCache(memoryCapacity: 0, diskCapacity: 50 * 1024 * 1024, directory: folder)
        return URLSession(configuration: configuration, delegate: InAppImages.downloads, delegateQueue: nil)
    }()
    /// Bigger than 10 MB, an image isn't shown: it would take too long and too much memory.
    nonisolated private static let downloads = CappedDownloads(largest: 10 * 1024 * 1024)

    /// How big an image is made, in points: no bigger than it's shown.
    enum Fit {
        /// The screen's longer side at most.
        case screen
        /// Its longer side this at most: an icon.
        case inside(CGFloat)
        /// Just big enough to fill this: a picture that's cut to fit.
        case covering(CGSize)

        /// Tells one size of an image from another in the cache.
        fileprivate var name: String {
            switch self {
            case .screen: return ""
            case .inside(let side): return "#kirora-\(Int(side))"
            case .covering(let size): return "#kirora-\(Int(size.width))x\(Int(size.height))"
            }
        }

        /// The longest side in pixels of an image `width` by `height`, on a screen whose
        /// longer side is `screen` points.
        fileprivate func longest(_ width: CGFloat, _ height: CGFloat, screen: CGFloat, scale: CGFloat) -> CGFloat {
            let own = max(width, height)
            switch self {
            case .screen: return min(own, screen * scale)
            case .inside(let side): return min(own, side * scale)
            case .covering(let size):
                return min(own, screen * scale, own * max(size.width * scale / width, size.height * scale / height))
            }
        }
    }

    /// Images are decoded off the main thread, away from the downloads, which would wait;
    /// two at a time, as a big one takes much memory.
    nonisolated private static let decoding: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// The image at `url` if it's in memory at this size.
    func cached(_ url: URL, _ fit: Fit = .screen) -> UIImage? { cache.object(forKey: Self.key(url, fit)) }

    /// One image is kept once for each size it's shown at.
    private static func key(_ url: URL, _ fit: Fit) -> NSURL {
        NSURL(string: url.absoluteString + fit.name) ?? url as NSURL
    }

    /// The image at `url`, or nil when it can't be loaded.
    func load(_ url: URL, _ fit: Fit = .screen) async -> UIImage? {
        if let image = cached(url, fit) { return image }
        guard url.scheme == "https" else { return nil }
        let key = Self.key(url, fit)
        if let load = loading[key] { return await load.value }
        let session = self.session
        let screen = max(UIScreen.main.bounds.width, UIScreen.main.bounds.height)
        let scale = UIScreen.main.scale
        let animates = !UIAccessibility.isReduceMotionEnabled
        let load = Task { () -> UIImage? in
            let image: UIImage? = await withCheckedContinuation { continuation in
                Self.downloads.start(url, in: session) { data, response in
                    let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
                    guard ok, let data else { return continuation.resume(returning: nil) }
                    Self.decoding.addOperation {
                        continuation.resume(returning: Self.decode(data, animates: animates) {
                            fit.longest($0, $1, screen: screen, scale: scale)
                        })
                    }
                }
            }
            if let image { self.cache.setObject(image, forKey: key, cost: image.decodedBytes) }
            return image
        }
        loading[key] = load
        let image = await load.value
        loading.removeValue(forKey: key)
        return image
    }

    /// The image in `data`, its longer side the pixels `longest` answers for its size, so a photo far bigger than the screen never sits in memory at full size.
    nonisolated private static func decode(_ data: Data, animates: Bool, longest: (CGFloat, CGFloat) -> CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return UIImage(data: data)
        }
        let width = (properties[kCGImagePropertyPixelWidth] as? CGFloat) ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? CGFloat) ?? 0
        guard width > 0, height > 0 else { return UIImage(data: data) }
        // Decoded here, at its own size or the screen's if smaller: a `UIImage(data:)`
        // would wait to decode until first drawn, on the main thread.
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longest(width, height),
        ] as CFDictionary
        guard let first = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        let still = UIImage(cgImage: first)
        let count = CGImageSourceGetCount(source)
        // An animated GIF plays, as in a browser, unless it would take too much memory.
        guard animates, count > 1, CGImageSourceGetType(source).map({ $0 as String }) == "com.compuserve.gif",
              still.decodedBytes * count <= largestAnimation else { return still }
        var frames: [(image: UIImage, hundredths: Int)] = []
        for index in 0..<count {
            guard let frame = CGImageSourceCreateThumbnailAtIndex(source, index, options) else { return still }
            let gif = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let seconds = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? 0.1
            // Browsers show a frame of almost no time for a tenth of a second.
            frames.append((UIImage(cgImage: frame), seconds < 0.02 ? 10 : Int(min(seconds, 60) * 100)))
        }
        // UIKit gives each frame the same time: a longer one is there more than once.
        let step = frames.map(\.hundredths).reduce(0) { step, next in
            var (a, b) = (step, next)
            while b != 0 { (a, b) = (b, a % b) }
            return a
        }
        let total = frames.map(\.hundredths).reduce(0, +)
        guard step > 0, total / step <= 2000 else { return still }
        return UIImage.animatedImage(with: frames.flatMap { Array(repeating: $0.image, count: $0.hundredths / step) }, duration: Double(total) / 100)
    }

    /// The most memory an animation's frames may take.
    nonisolated private static let largestAnimation = 30 * 1024 * 1024
}

private extension UIImage {
    /// What it takes in memory: four bytes a pixel, for each frame.
    var decodedBytes: Int {
        let frame = Int(size.width * scale * size.height * scale) * 4
        return frame * Set((images ?? [self]).map(ObjectIdentifier.init)).count
    }
}

/// Downloads bodies of `largest` bytes at most, cancelling one as soon as it says or
/// turns out to be bigger, so a huge image never fills the app's memory first.
final class CappedDownloads: NSObject, URLSessionDataDelegate, Sendable {
    private struct Download {
        var data = Data()
        let done: @Sendable (Data?, URLResponse?) -> Void
    }

    private let largest: Int
    private let downloads = Locked<[Int: Download]>([:])

    init(largest: Int) {
        self.largest = largest
    }

    /// Downloads `url` in `session`, whose delegate this is; `done` gets nil for one too big.
    func start(_ url: URL, in session: URLSession, done: @escaping @Sendable (Data?, URLResponse?) -> Void) {
        let task = session.dataTask(with: url)
        downloads.withLock { $0[task.taskIdentifier] = Download(done: done) }
        task.resume()
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let length = response.expectedContentLength
        guard length <= Int64(largest) else { return completionHandler(.cancel) }
        // Its size known: room made once, not grown by copying as it arrives.
        if length > 0 { downloads.withLock { $0[dataTask.taskIdentifier]?.data.reserveCapacity(Int(length)) } }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tooBig = downloads.withLock { downloads -> Bool in
            downloads[dataTask.taskIdentifier]?.data.append(data)
            return (downloads[dataTask.taskIdentifier]?.data.count ?? 0) > largest
        }
        if tooBig { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let download = downloads.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else { return }
        download.done(error == nil ? download.data : nil, task.response)
    }
}
#endif
