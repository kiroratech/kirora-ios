# Kirora iOS SDK

Connect your iOS app's signed-in users to their Kirora contacts. Track their events for segments, journeys, goals and campaigns, register their devices for push notifications, and show them in-app messages and an inbox.

The SDK has an offline event queue, session tracking, separate consent controls and an optional notification service extension for delivery reports, images and buttons. It has no third-party dependencies; FirebaseMessaging is optional and supplied by your app if you send through Firebase.

[Quickstart](#quickstart) · [How Kirora uses this data](#how-kirora-uses-this-data) · [Events and sessions](#events-and-sessions) · [Consent](#consent) · [Push notifications](#push-notifications) · [In-app messages and the inbox](#in-app-messages-and-the-inbox) · [API reference](#api-reference) · [Troubleshooting](#troubleshooting)

## Installation

Swift 5.9; iOS 13+, Mac Catalyst 14+ and macOS 10.15+. Automatic lifecycle and push handling need UIKit.

In Xcode, choose **File → Add Package Dependencies**, enter `https://github.com/kiroratech/kirora-ios`, choose **Up to Next Major Version** from `0.1.0` and add:

| Product | Target | Purpose |
| --- | --- | --- |
| `Kirora` | Your app | Identity, events, sessions, consent, push, in-app messages and the inbox |
| `KiroraNotificationService` | Your Notification Service Extension | Delivery reports, images and buttons; independent of `Kirora` |

In a `Package.swift`: `.package(url: "https://github.com/kiroratech/kirora-ios", from: "0.1.0")`.

With CocoaPods, from the release tag (the SDK isn't on the CocoaPods trunk):

```ruby
target 'MyApp' do
  pod 'Kirora', :git => 'https://github.com/kiroratech/kirora-ios.git', :tag => '0.1.0'
end

target 'NotificationService' do
  pod 'KiroraNotificationService', :git => 'https://github.com/kiroratech/kirora-ios.git', :tag => '0.1.0'
end
```

For Flutter, use [`kirora_flutter`](https://pub.dev/packages/kirora_flutter) (`flutter pub add kirora_flutter`); for React Native, the Kirora React Native SDK. Each bundles this SDK. Bridge maintainers: see [Wrapper SDKs](docs/wrappers.md).

## Quickstart

### 1. Get your workspace credentials

In Kirora, open **Developer → SDK**. An admin or the owner chooses **Set up the SDK**:

- **Public key** (`kirora_pk_…`): the client key. Include it in your app.
- **Secret key**: the SDK token secret, shown once. Keep it on your server, e.g. as `KIRORA_SDK_TOKEN_SECRET`.

Never put the token secret or a server API key in the app, the extension, source control or logs.

### 2. Return a user token from your server

Add an authenticated endpoint that signs a token for the session's user. Take the user ID from your server's session, never from the app.

The token is an HS256 JWT signed with the SDK token secret, with a string `sub`, `iat`, and an `exp` at most 24 hours after `iat` (one hour is a good start). `sub` is the contact's `externalId` in Kirora: the ID your server uses for that person in Kirora's API. An unknown `sub` becomes a new contact on its first request.

```ts
import { createUserToken } from '@kirora/node';

app.get('/kirora-token', requireSignedIn, (req, res) => {
  res.set('Cache-Control', 'no-store');
  res.type('text/plain').send(
    createUserToken(process.env.KIRORA_SDK_TOKEN_SECRET!, String(req.user.id)),
  );
});
```

`requireSignedIn` and `req.user` are your own auth middleware. Return `401` when nobody is signed in.

### 3. Create one client at launch

Keep one client for the app. For automatic push handling, create it on the main thread before your app delegate's launch method returns.

```swift
import Kirora
import UIKit

enum AppServices {
    static let kirora = Kirora(options: KiroraOptions(
        clientKey: "kirora_pk_…",
        fetchUserToken: { try await MyAPI.kiroraToken() },
        requireTrackingConsent: true
    ))
}

final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        _ = AppServices.kirora
        return true
    }
}
```

`MyAPI.kiroraToken()` is your app's authenticated request to the endpoint above. It returns the plain-text JWT and throws on network errors, non-success responses or an empty body.

In a SwiftUI app (iOS 14+), attach the same delegate with `@UIApplicationDelegateAdaptor(AppDelegate.self)`.

Creating the client never throws or blocks your thread, and doesn't sign anyone in. With push on, it may finish a device detachment an earlier logout left unconfirmed, using the device secret.

### 4. Apply the user's tracking choice

With `requireTrackingConsent: true`, nothing is tracked until your consent flow calls:

```swift
AppServices.kirora.setTrackingConsent(true)  // or false when the user refuses or withdraws
```

Without it (the default is `false`), tracking is allowed until you call `setTrackingConsent(false)`.

### 5. Identify and track

Once your app has a signed-in user, at sign-in and at every launch:

```swift
let kirora = AppServices.kirora

Task {
    do {
        try await kirora.identify()
        kirora.track("Order Completed", properties: [
            "order_id": "1042",
            "total": 46.5,
            "currency": "USD"
        ])
    } catch {
        // Keep the app usable; identify again once auth or connectivity recovers.
    }
}
```

Events are sent automatically. To check your setup, call `await kirora.flush()` and look for the event in Kirora (`flush()` is an attempt, not a delivery receipt).

## How Kirora uses this data

The person signed in to your app is a **contact** in Kirora, matched by the token's `sub` (the contact's `externalId`). Every event the SDK sends belongs to that contact, and Kirora uses it like events your server tracks through the API:

- **Segments** can select contacts by an event, how often and how recently it happened, with property filters, e.g. everyone with an `Order Completed` whose `total` is over 50 in the last 30 days. Push reachability conditions also use the device's language, app version and OS version, sent when it registers for push. With in-app messages on, the app version is also sent when the SDK connects, so segments can find users on an old version even if they never allowed push.
- **Journeys** can start when an event happens, filter entry on its properties, and exit on another event. An event that reaches Kirora more than 72 hours after it happened doesn't start a journey, but still counts for segments and goals.
- **Goals** are measured from your own events (Starter plan and above).
- **Campaigns** send to a list, a segment or rules; a push campaign names the push app.

The SDK doesn't set contact attributes (name, email, plan) itself: set those from your server. A question in an in-app message can save the user's answer to an attribute, such as their email, when the campaign says so. It tracks nothing anonymously: events from before sign-in wait on the device and are sent as the next user to sign in.

## Identity and logout

```swift
try await kirora.identify()      // Uses fetchUserToken.
try await kirora.identify(token) // Uses a token you already have.
```

**Call `identify()` at every launch while your app has a signed-in user.** Tokens are kept only in memory, so after a relaunch nobody is signed in to the SDK until you do; until then, events wait on the device.

If you call `identify()` while a user is already signed in, events tracked before the call stay theirs. Events tracked while it fetches a token go to whoever that token signs in. If the fetch fails, those events wait for the next `identify()` that works, and the first user stays signed in.

Events tracked before sign-in go to the next user who signs in. An event tracked while user A is signed in is only ever sent as A, never as B.

With `fetchUserToken`, the SDK fetches a fresh token before the current one expires, when the app returns after it expired, and once on a `401`. A replacement token must name the same user. If the device's clock is wrong, the token's lifetime is counted from when it arrived.

When a token fails in the background, `onAuthenticationFailed` is called on the main thread, once per failure, with `.fetchFailed` (`fetchUserToken` threw, returned nothing or timed out) or `.refused` (Kirora answered `401` and no fresh token was accepted). Events are kept, and the next `identify()` sends them. Sign the user out, or ask them to sign in again:

```swift
onAuthenticationFailed: { reason in
    AuthSession.shared.expire() // Your app's own sign-in flow.
}
```

Call `logout()` from your app's sign-out only, before clearing your own authentication:

```swift
await kirora.logout()
```

Logout tries to send the user's events and detach the device within five seconds, then clears the user and the events they left. Anything tracked, and any `identify()` made, during logout belongs to the next user. Overlapping logouts run one after another.

Detaching uses the outgoing user's token, or the device secret (random bytes that can only detach this device) when nobody is signed in to the SDK or the token is refused. **Offline logout is not immediate revocation:** a failed detach is saved and retried for up to 24 hours, including after a relaunch, and can't undo a newer registration.

## Events and sessions

```swift
kirora.track("Lesson Completed", properties: ["lesson_id": "lesson-12"])
kirora.trackScreenView("Checkout") // "Screen Viewed" with a name property; screens aren't detected automatically
```

Names are case-sensitive; keep them stable to match your segments, journeys and goals:

- Event names in Title Case, object then past-tense action (`Order Completed`), up to 128 characters, at most 1,000 distinct names per workspace. Put variable details in properties.
- Property names in lowercase `snake_case`, up to 64 characters; at most 16 KB of properties per event.
- Names beginning with `contact.` are Kirora's own.

Kirora refuses an event that breaks these, and the SDK drops it, logs it and sends the rest.

Property values may be strings, finite numbers, booleans, `NSNull`, arrays and string-keyed dictionaries; dates become ISO 8601 strings, URLs and UUIDs strings. An unsupported value drops the event with a log, never a throw. Properties are copied when you call `track`.

Each event carries a `context`: app name, version, build and bundle id; OS version; screen size; the SDK's random device id; the session id; language and time zone. No device model, hardware or advertising id.

### Redact before storage

`beforeSend` can change or drop each event before it's stored:

```swift
let options = KiroraOptions(
    clientKey: "kirora_pk_…",
    beforeSend: { event in
        var redacted = event
        redacted.properties.removeValue(forKey: "email")
        return redacted
    }
)
```

It runs once per event, automatic ones included. Return `nil` (or throw) to drop it. Kirora refuses context fields it doesn't know, so don't add any. In-app messages are triggered on the device by the event as you tracked it, even if `beforeSend` changes or drops it.

### Sessions and lifecycle events

Sessions are on by default: a new visit tracks `Session Started`, and events carry `context.sessionId`. A visit ends after 30 minutes without activity. Set `trackSessions: false` to turn this off.

With `trackAppLifecycle: true`, the SDK also tracks `Application Installed`, `Application Updated`, `Application Opened` and `Application Backgrounded`.

### Delivery and storage

- Events are sent at 20 queued, otherwise after about 30 seconds, and when the app goes to the background or comes back online. Batches hold up to 100 events.
- Failures back off to about five minutes, honouring `Retry-After`. Events keep their idempotency key and capture time on retry, so they're never counted twice.
- An event Kirora refuses as invalid is dropped alone; the rest are sent.
- The queue keeps up to 1,000 events (1 MB) on disk, dropping the oldest. Writes are batched about once a second, so a crash can lose the last second of events.

## Consent

| Control | Scope | Effect |
| --- | --- | --- |
| `setTrackingConsent(_:)` | This device and workspace | Behavioural events, sessions and influenced app-open reports |
| `requestPushPermission()` | iOS notification permission | Asks iOS whether notifications may be shown |
| `setPushEnabled(_:)` | This device and workspace | Registers or detaches this device; saved at once, and survives logout |
| `setPushConsent(_:)` | The signed-in user | Records their marketing push choice with Kirora |

Withdrawing tracking clears queued events and ends the session; data Kirora already accepted is not recalled. Push registration, delivery reports and taps are operational and don't depend on tracking consent. Transactional push needs iOS permission; marketing push also needs the user's marketing consent.

The tracking choice is saved, and a saved refusal always wins. If the saved choice can't be read, tracking waits.

## Push notifications

### Enable push

1. Add the **Push Notifications** capability to your app target.
2. In Kirora, set up an iOS push app with your APNs `.p8` key, key ID, team ID and bundle ID.
3. Add `push: .enabled` to the client's options, or `KiroraPushOptions(pushAppId: "…")` to choose a particular push app.
4. Identify the user, then ask for permission at a suitable moment:

```swift
let permission = await kirora.requestPushPermission() // .granted, .denied, .unanswered or .unsupported
let status = await kirora.getPushStatus()             // .enabled, .disabled, .denied, .unanswered or .unsupported
```

`.granted` also turns push back on if `setPushEnabled(false)` turned it off, and registers the device. Check `getPushStatus()` to see whether registration succeeded.

An in-app message can also ask for permission, from a button set up in Kirora. If the user allows it and the button says so, it also saves their marketing consent, as `setPushConsent(true)` does.

The SDK hooks the APNs callbacks and notification taps automatically. It sets itself as `UNUserNotificationCenter.current().delegate` and passes everything that isn't Kirora's on to the delegate your app had, or sets later; reading `delegate` back gives Kirora's. It registers again when the user or token changes, or after a day, sending the app and OS versions, language and time zone.

**Firebase:** if your push app uses FCM, install and configure FirebaseMessaging (with its APNs key) in your app. Kirora reads its token at runtime. In Firebase's installation-ID mode (FirebaseMessaging 12.16 or later, with `FirebaseMessagingInstallationIdEnabled` set to `YES` in Info.plist), Kirora registers the device with Firebase and sends its installation ID instead.

### Device preference and marketing consent

```swift
await kirora.setPushEnabled(false) // Detach this device, for any user.
await kirora.setPushEnabled(true)  // Register again if iOS permission is granted; no prompt.

try await kirora.setPushConsent(true) // The signed-in user's marketing choice.
```

`setPushConsent` throws if Kirora didn't record the choice, including when nobody is signed in: don't show it as saved until it returns.

### Taps, foreground display and links

Kirora handles only its own pushes (those with the top-level `kirora` marker). A tap reports `opened`, or `clicked` when it has a link. Kirora's pushes are always shown in the foreground; anyone else's go to your notification delegate.

Links open with `UIApplication.open` by default: the browser, or the app that owns the link. To route them yourself, set `handleDeepLink`, which runs on the main actor and returns `true` when your app handled the URL. To keep your own universal links in the app, list their hosts in Info.plist under `KiroraUniversalLinkHosts` (an array: `shop.example.com`, or `*.example.com`); they then go to your app delegate's `application(_:continue:restorationHandler:)`. **In a scene-based app, claim your universal links in `handleDeepLink`**, or they open in the browser. `javascript:`, `data:`, `file:` and `vbscript:` links are refused.

**Buttons need the Notification Service Extension** ([below](#delivery-reports-and-images)). A button opens the app, reports `clicked` and opens its link. iOS shows a push's buttons when the user presses and holds it. If your app calls `setNotificationCategories`, it replaces Kirora's: buttons on pushes already delivered disappear.

To hear taps in your own code:

```swift
Kirora.addNotificationClickListener { tap in
    // tap.data: the push's keys, your own included. tap.buttonIndex: nil for the
    // notification itself. tap.actionIdentifier: the notification action's identifier.
    // tap.link: the link the SDK opened, if any.
}
```

It's called on the main thread after the link is opened and the tap reported (or after 1.5 seconds, if the report is slow). It can be added before the client exists: the tap that launched the app is held for the first listener. Keep the returned registration to `remove()` it.

### Manual integration

To forward callbacks yourself, set `KiroraAppDelegateProxyEnabled` to `NO` in Info.plist, set your own `UNUserNotificationCenter.current().delegate` at launch (and keep it alive), and forward:

```swift
func application(_ application: UIApplication,
                 didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    Kirora.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
}

func application(_ application: UIApplication,
                 didFailToRegisterForRemoteNotificationsWithError error: Error) {
    Kirora.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
}

nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                            didReceive response: UNNotificationResponse,
                            withCompletionHandler completionHandler: @escaping () -> Void) {
    if Kirora.userNotificationCenter(center, didReceive: response,
                                     withCompletionHandler: completionHandler) { return }
    completionHandler() // Your handling for other providers.
}

nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                            willPresent notification: UNNotification,
                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
    if Kirora.userNotificationCenter(center, willPresent: notification,
                                     withCompletionHandler: completionHandler) { return }
    completionHandler([]) // Your presentation policy for other providers.
}
```

When these return `true`, Kirora calls the completion handler (possibly a moment later); don't call it yourself.

### Delivery reports and images

Add a **Notification Service Extension** target, add the `KiroraNotificationService` product to it, and replace the generated class with:

```swift
import KiroraNotificationService

final class NotificationService: KiroraNotificationServiceExtension {}
```

It reports the push delivered, attaches its image and adds its buttons, then shows it. It needs no client key or App Group.

If you already have an extension, call `KiroraNotificationService.didReceive(_:withContentHandler:)` first; when it returns `false`, the push isn't Kirora's and is yours to handle. Forward expiry as `KiroraNotificationService.serviceExtensionTimeWillExpire(for: request)`.

If the app sets `apiUrl`, add a `KiroraApiUrl` string with the same address to the **extension's** Info.plist.

Without the extension, there are no delivery reports, images or buttons. Taps still work.

## In-app messages and the inbox

In-app messages are on by default and follow your workspace's setting. While a user is signed in and the app is in the foreground, the SDK keeps a connection to Kirora open. Kirora decides who gets which message and when. The SDK checks with Kirora just before it shows each one, and draws it with UIKit in light or dark mode, at the user's text size and with VoiceOver support. Nothing needs setting up for modal, fullscreen and banner messages.

```swift
let kirora = Kirora(options: KiroraOptions(
    clientKey: "kirora_pk_…",
    fetchUserToken: { try await MyServer.kiroraToken() },
    inApp: KiroraInAppOptions(startPaused: true), // nothing covers your splash screen
    linkSchemes: ["myapp"],                       // links may open https and myapp://
    handleInAppAction: { action in
        if action.action == "openChat" { Chat.open(topic: action.value) }
    }
))

// Once your first screen shows:
kirora.resumeInApp()
```

- **Screens.** A message can be limited to some screens. The SDK matches the name from your latest `trackScreenView(_:)`, so call it on each screen you want to target.
- **Links.** A message's links open `https` and the schemes in `linkSchemes`; `handleDeepLink` gets each one first. A link with another scheme isn't opened. A link can carry the option the user chose, such as `?plan=pro_yearly`. Anyone can change a link, so look up the plan's price yourself.
- **App actions.** A button can ask your app to do something, such as open your chat: `handleInAppAction` gets the action's name and value. The value can be the option the user chose.
- **Pausing.** `pauseInApp()` keeps new messages off screen, for example during checkout, until `resumeInApp()`.
- **On demand.** `try await kirora.showMessage("<campaign id>")` shows a campaign set to show on demand, for a help link. It runs after the calls you made before it, so the message goes to whoever `identify()` signed in. If nobody is signed in or the connection to Kirora isn't open yet, it waits up to 10 seconds for both.
- **Custom HTML.** Messages with custom HTML show only with `allowCustomHtml: true`, in a web view that can load nothing but HTTPS images and fonts.
- **Off.** `inApp: .off` turns in-app messages and the inbox off in this app.
- **Upgrading.** In-app messages are on by default, including after you upgrade from 0.1. If you aren't ready to show them, set `inApp: .off` until you are.

### Inline messages and tooltips

An inline message shows inside your screen, at a placement you add. The placement takes no room until it has a message:

```swift
// SwiftUI
KiroraPlacement(placementId: "home-banner")
// UIKit
let placement = KiroraPlacementView(placementId: "home-banner")
```

A tooltip points at a view you mark with the id named in Kirora. It waits until that view is on screen:

```swift
Button("Save") { save() }.kiroraElement("save-button") // SwiftUI
saveButton.kiroraElementId = "save-button"              // UIKit
```

### Light and dark mode

Messages and the inbox follow the device's light or dark mode, or `UIUserInterfaceStyle` in your `Info.plist` if you set it. If your app has its own dark mode switch, set `colorScheme` to match it when you create the client, and call `setColorScheme(_:)` when the user changes it:

```swift
let kirora = Kirora(options: KiroraOptions(
    clientKey: "kirora_pk_…",
    colorScheme: .dark                                             // or .light, or .system (the default)
))

kirora.setColorScheme(.light)                                      // later, when the user changes it
```

Do this even if your app sets `overrideUserInterfaceStyle` on its window. Modal, fullscreen, banner and tooltip messages are drawn in a separate window, so they don't follow your window's style. With `.system`, inline messages and the inbox button and list follow the screen you put them in.

A message on screen changes at once, and the user keeps their answers and their step. The choice isn't saved, so set it each time your app starts.

### The inbox

`KiroraInboxButton()` (SwiftUI) or `KiroraInboxButtonView()` (UIKit) draws the inbox button as your workspace's inbox settings say, with the unread count, and opens the SDK's inbox panel. Put it where you want it, such as in a navigation bar. `openInbox()` opens the same panel from your own button. When the user taps a link in the panel, it closes if the link opens in your app: `handleDeepLink` returned `true`, or it's one of your app's own links. It stays open for a link in the browser or another app.

To show the inbox in a screen or tab of your own instead, place `KiroraInbox()` (SwiftUI) or `KiroraInboxView()` (UIKit). It draws the same list as the panel and fills the space you give it:

```swift
NavigationView {
    KiroraInbox().navigationBarTitle("Messages")
}
```

It has no title or close button, since the screen is yours. VoiceOver still reads the inbox's title. It shows nothing while nobody is signed in or in-app messages are off. Links open through `handleDeepLink`, as they do from the panel.

The inbox starts with the newest 100 messages. The list loads older ones as the user scrolls down, and reconnects when they pull down while offline.

The inbox's own words, such as "Mark all as read", are in the language iOS shows your app in, or in English if Kirora doesn't have them in that language. iOS picks it from the languages your app supports, so an app only in English has an English inbox on a French phone. If your app has its own language menu, or translates in its own code, set `language`, and call `setLanguage(_:)` when the user changes it:

```swift
let kirora = Kirora(options: KiroraOptions(
    clientKey: "kirora_pk_…",
    language: "pt-BR"                                              // the language your app is showing
))

kirora.setLanguage("fr")                                           // later, when the user changes it
```

It isn't saved, so set it each time your app starts. `setLanguage(nil)` goes back to the language iOS shows your app in. Without `language`, an app translated without `.lproj` folders must list its languages under `CFBundleLocalizations` in its `Info.plist`; otherwise iOS uses the app's development language. Messages keep their own language.

The button and the list follow your workspace's theme. To change their look in code, set `inboxTheme`, or call `setInboxTheme(_:)` later:

```swift
kirora.setInboxTheme(KiroraInboxTheme(
    colors: [
        "accent": "#0F7B5F",                                       // light and dark mode
        "background": .init(light: "#FBF7F0", dark: "#101814"),
    ],
    fontFamily: "Inter",                                           // a font your app bundles
    baseFontSize: 17
))
```

What you leave out keeps the workspace's look, and `setInboxTheme(nil)` goes back to it. In-app messages don't change. The inbox follows `colorScheme`; set the theme's `mode` to `.light`, `.dark` or `.system` only if the inbox should differ from your messages. `borderRadius` and `shadow` have no effect on iOS yet, because the panel fills the screen.

To draw your own list, read the messages and listen for changes. Show each message's whole title and body:

```swift
let registration = kirora.addInboxListener { change in
    badge.count = change.unreadCount
    list.show(change.messages) // KiroraInboxMessage: title, body, iconUrl, imageUrl, actionUrl, buttons, sentAt, read, deletable
}
try await kirora.fetchNextInboxPage()                         // loads older messages, while change.hasMore is true
kirora.openInboxMessage(message.messageId)                    // opens its link, marks it read, reports the tap
try await kirora.markInboxMessageRead(message.messageId, read: false)
try await kirora.deleteInboxMessage(message.messageId)        // only where message.deletable is true
registration.remove()
```

### Hearing what happens

`addInAppListener` tells your app when a message is shown, clicked, dismissed, or fails to show. Each `KiroraInAppEvent` has the `messageId` and `dispatchId`, the `componentId` of the button tapped, the `reason` a message failed, and the message's `extras` when it has any. It only hears: it can't change what the message does.

```swift
kirora.addInAppListener { event in
    Analytics.log("in-app \(event.kind)", ["message": event.messageId])
}
```

Without tracking consent, Kirora hears only the user's answers and a tap that saves a choice; your listeners still hear everything.

## API reference

### Options

| Option | Default | Purpose |
| --- | --- | --- |
| `clientKey` | Required | Workspace's public SDK key |
| `fetchUserToken` | `nil` | `@Sendable () async throws -> String?`; fetches a token from your server (30-second timeout). Throw or return `nil` when there's none: `identify()` then throws `UserTokenError` |
| `onAuthenticationFailed` | `nil` | `@MainActor @Sendable (AuthenticationFailureReason) -> Void`; the user's token failed in the background |
| `push` | `nil` | `.enabled` or `KiroraPushOptions(pushAppId:)` |
| `requireTrackingConsent` | `false` | Track nothing until `setTrackingConsent(true)` |
| `trackSessions` | `true` | Session events and `context.sessionId` |
| `trackAppLifecycle` | `false` | Automatic application lifecycle events |
| `logLevel` | `.error` | `.none`, `.error` or `.debug` |
| `handleDeepLink` | `nil` | `@MainActor @Sendable (URL) -> Bool`; your own routing for push and in-app links |
| `apiUrl` | `https://api.kirora.io` | API address for staging or private deployments |
| `beforeSend` | `nil` | Change or drop each event before it's stored |
| `inApp` | on | `KiroraInAppOptions(enabled:startPaused:)`, or `.off` |
| `colorScheme` | `.system` | `.system`, `.light` or `.dark`; how in-app messages and the inbox are drawn |
| `language` | `nil` | A language tag such as `fr` or `pt-BR`, for the inbox's own words; `nil` uses the language iOS shows your app in |
| `inboxTheme` | `nil` | `KiroraInboxTheme`; the look of the inbox button and list, over your workspace's theme |
| `linkSchemes` | `[]` | Schemes in-app links may open besides `https` |
| `allowCustomHtml` | `false` | Show messages with custom HTML, sandboxed |
| `handleInAppAction` | `nil` | `@MainActor @Sendable (KiroraInAppAction) -> Void`; runs a message's app actions; `KiroraInAppAction` has the `action`, its `value`, `messageId` and `dispatchId` |

### Methods

| Method | Result / behaviour |
| --- | --- |
| `identify(_ userToken: String? = nil) async throws` | Signs a user in; sends their waiting events and registers for push |
| `logout() async` | Sends events and detaches the device (five seconds at most), then signs out |
| `track(_ name: String, properties: [String: Any] = [:])` | Queues an event; never throws |
| `trackScreenView(_ name: String)` | Queues `Screen Viewed` |
| `setTrackingConsent(_ granted: Bool)` | Applies and saves the tracking choice |
| `trackingConsent: Bool` | Whether tracking is allowed now |
| `requestPushPermission() async -> PushPermission` | Asks iOS for permission when needed, then registers |
| `getPushStatus() async -> PushStatus` | Permission and registration status; never prompts |
| `setPushEnabled(_ enabled: Bool) async` | This device's push preference; never throws |
| `setPushConsent(_ granted: Bool) async throws` | The signed-in user's marketing choice |
| `getState() -> KiroraState` | Local snapshot for diagnostics; no network request |
| `flush() async` | Tries to send queued events now |
| `destroy()` | Stops the client; queued events stay for the next one |
| `Kirora.addNotificationClickListener(_:) -> KiroraListenerRegistration` | Static. Hears taps on Kirora pushes and their buttons |
| `pauseInApp()` / `resumeInApp()` | Keeps new in-app messages off screen, or shows what's ready |
| `showMessage(_ campaignId: String) async throws` | Shows a campaign set to show on demand |
| `addInAppListener(_:) -> KiroraListenerRegistration` | Hears messages shown, clicked, dismissed and failed |
| `openInbox()` / `closeInbox()` | Opens or closes the SDK's inbox panel |
| `addInboxListener(_:) -> KiroraListenerRegistration` | Hears the inbox at once and on every change |
| `setColorScheme(_ scheme: KiroraColorScheme)` | Changes messages and the inbox to light or dark mode, or to follow the device |
| `setLanguage(_ language: String?)` | Changes the language of the inbox's own words; `nil` goes back to the language iOS shows your app in |
| `setInboxTheme(_ theme: KiroraInboxTheme?)` | Changes the look of the inbox button and list; `nil` goes back to your workspace's |
| `getInboxMessages() -> [KiroraInboxMessage]` | The inbox messages loaded so far, newest first |
| `fetchNextInboxPage() async throws` | Loads the next older messages; does nothing when there are none |
| `markInboxMessageRead(_:read:) async throws` / `markAllInboxMessagesRead() async throws` | Read or unread on all the user's devices |
| `deleteInboxMessage(_:) async throws` | Deletes it on all the user's devices, where it's deletable |
| `openInboxMessage(_:button:)` | Opens its link or a button's, marks it read and reports the tap |

`removeInAppListener(_:)` and `removeInboxListener(_:)` do what the registration's `remove()` does.

`KiroraState` has `isInitialized`, `isIdentified`, `deviceId`, `sessionId`, `pushToken`, `trackingConsent`, `pushConsent` and `queuedEventCount`. It's for diagnostics, not proof that Kirora accepted anything.

### Errors

- `KiroraApiError` (a `KiroraError`): the API's status, optional `code` and `retryAfterMs`. `isRetryable` is true when trying again later may work.
- `UserTokenError`: `fetchUserToken` threw, returned nothing or timed out; `underlying` is the cause.
- `KiroraError`: a setup or network failure.

`track()` never throws; refused events are logged under the subsystem `io.kirora.sdk`. Keep sensitive values out of event names.

## Privacy and local storage

The SDK never sends hardware or advertising identifiers: no IDFA, IDFV, Keychain or device model, and no App Tracking Transparency prompt. The device id is a random UUID kept in the app's storage, scoped to the client key and the API's host and port, and deleted with the app.

For push, it sends the app and OS versions, language and time zone when it registers; when a Kirora push is delivered or tapped; and, with tracking consent, when the app is opened (influenced opens).

Files live under `Application Support/io.kirora.sdk/`, excluded from backups, inside the app's sandbox; the SDK adds no encryption of its own. Keep credentials and unneeded sensitive data out of event properties.

| Storage | Contents |
| --- | --- |
| `events-<hash>.json` | The queued events |
| `state.json` | Device id and secret, visit, preferences, last push registration |
| `consent.json` | A second copy of a tracking refusal |
| `in-app-<hash>.json` | The signed-in user's waiting in-app messages and inbox, the banners and inline messages shown this visit, and closed messages' ids |
| `in-app-reports-<hash>.json` | In-app reports waiting to be sent |
| `Caches/io.kirora.sdk/images/` | Message and inbox images, up to 50 MB, which iOS may clear |
| Extension's `UserDefaults` | The order of Kirora's button categories |
| Memory only | User tokens |

Both products include a `PrivacyInfo.xcprivacy` manifest. It covers what the SDK collects by itself. Your App Store disclosures must still cover the events and properties you choose to send, and, if your campaigns ask questions, what users type in: for example email address, phone number or other user content.

## Verify your integration

1. Your token endpoint returns `401` when signed out, and a token naming the session user when signed in.
2. With opt-in, nothing is tracked before consent; after consent and `identify()`, an event shows in Kirora.
3. Events stay with the right user across offline use, account switches and restarts.
4. On a provisioned device: permission, foreground display and a tap that launches the app.
5. A real campaign push (not a dashboard test, which may carry no tracking) shows delivery and tap reports.
6. Images and buttons, with the extension, and offline logout.

## Troubleshooting

| Symptom | Check |
| --- | --- |
| Events stay queued | `identify()`, the tracking choice, connectivity and the token endpoint. |
| `401` or token error | The token secret, `sub`, expiry and your token request. Never log the token. |
| No APNs token | Push capability, bundle ID and provisioning; callback forwarding if the proxy is off. |
| No Firebase token or installation ID | FirebaseMessaging, `FirebaseApp.configure()` and Firebase's APNs key. |
| Permission granted but status disabled | Identify the user, `setPushEnabled(true)`, and check the logs for registration errors. |
| No image or delivery report | The extension target and product; dashboard tests may carry no tracking. |
| No action buttons | The extension; press and hold the notification; your app isn't calling `setNotificationCategories`. |
| Link opens in the browser | List the host in `KiroraUniversalLinkHosts`, or handle it in `handleDeepLink` (required in scene-based apps). |
| No reports with a custom `apiUrl` | Set `KiroraApiUrl` in the extension's Info.plist. |

## Support and contributing

Report integration issues in this repository's issues, with your SDK and iOS versions. Send vulnerabilities to **security@kirora.io**; see [SECURITY.md](SECURITY.md). For development, see [CONTRIBUTING.md](CONTRIBUTING.md) and [AGENTS.md](AGENTS.md).

Licensed under the [MIT License](LICENSE).
