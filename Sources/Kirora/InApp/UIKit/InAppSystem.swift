#if canImport(UIKit) && canImport(StoreKit) && !os(watchOS)
import StoreKit

/// The store's own rating prompt (format 9.11), which iOS may decline to show.
@MainActor
func requestStoreReview() {
    if #available(iOS 14.0, *), let scene = activeWindowScene() {
        SKStoreReviewController.requestReview(in: scene)
    } else {
        // iOS 13's call, by name: it's deprecated since, and the branch above takes over.
        _ = (SKStoreReviewController.self as AnyObject).perform(NSSelectorFromString("requestReview"))
    }
}

/// A message's `copyText` (format 9.12).
@MainActor
func copyToClipboard(_ text: String) {
    UIPasteboard.general.string = text
}
#endif
