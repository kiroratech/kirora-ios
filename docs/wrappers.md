# Wrapping the iOS SDK (React Native, Flutter)

For the authors of Kirora's React Native and Flutter SDKs. On iOS they call this SDK, which
does the work: queue, sessions, consent, push, retries, sign-out. The wrapper's own language
only forwards calls and answers. The contract is "Wrapper SDKs" in `docs/sdk-interface.md` in
the omnichannel repo.

## Linking

The SDK isn't on the CocoaPods trunk, which becomes read-only on 2 December 2026, so a
wrapper can't depend on a `Kirora` pod. Instead:

- **CocoaPods (React Native; Flutter by default): bundle the SDK.** Copy `Sources/Kirora/`
  from a release tag into the wrapper's package, and compile it in the wrapper's own podspec
  with the bridge, taking `Kirora.podspec`'s `source_files`, `resource_bundles` and
  `frameworks` with the copy's path in front:

  ```ruby
  s.source_files = 'ios/**/*.swift', 'ios/vendor/kirora-ios/Sources/Kirora/**/*.swift'
  ```

  The bridge is then in the same module as the SDK: it needs no `import Kirora`, and sees
  the `@_spi(Wrapper)` API without one. An app using the wrapper must not also add the
  `Kirora` pod. Keep a script that refreshes the copy from a given tag, and say in the
  wrapper's release notes which tag it carries.
- **Swift Package Manager (Flutter's option): depend on this repo.** In the plugin's
  `ios/<plugin>/Package.swift`, beside Flutter's own `FlutterFramework` dependency:

  ```swift
  .package(url: "https://github.com/kiroratech/kirora-ios.git", from: "0.1.0"),
  // in the target: .product(name: "Kirora", package: "kirora-ios")
  ```

  It resolves versions from this repo's git tags, so a release must be tagged first. The
  native module imports the wrapper surface, which is Swift SPI:

  ```swift
  @_spi(Wrapper) import Kirora
  ```

  A plugin that ships both keeps the import behind a flag its podspec sets for the bundled
  build (`s.pod_target_xcconfig = { 'SWIFT_ACTIVE_COMPILATION_CONDITIONS' => '$(inherited)
  KIRORA_BUNDLED' }`, then `#if !KIRORA_BUNDLED`), not `canImport(Kirora)`, which an app's
  own `Kirora` pod would make true.

The app's Notification Service Extension adds `KiroraNotificationService` itself, from Swift
Package Manager or a Podfile `:git`/`:tag` line (see the README's "Delivery reports and
images").

## At launch

The tap that launched the app reaches the SDK only if it's hooked into the app's push
callbacks when launching finishes, long before JavaScript or Dart creates the client. Call
`KiroraWrapper.installPushIntegration()` from the wrapper's native code at launch:

- **Flutter:** in the plugin's `register(with:)`, which `GeneratedPluginRegistrant` calls
  during `didFinishLaunching`.
- **React Native:** from an Objective-C `+load` in the module, calling the module's Swift
  (Swift can't define `+load`), so it works whatever the app's `AppDelegate` looks like.
  This is how React Native Firebase's messaging module hooks in.

It's safe before the app exists, more than once, and before creating the client. A tap it
hears before the client exists is reported to Kirora at once and held for the tap listener.
It does nothing if the app set `KiroraAppDelegateProxyEnabled` to `NO`; such an app forwards
the callbacks itself (see the README).

The link of that launch tap waits for the wrapper's first `setDeepLinkHandler` call, with a
handler or with `nil`, up to 10 seconds: opened at once, before JavaScript runs, React
Native's `Linking` would miss it. So call `setDeepLinkHandler` once the wrapper's language is
ready, even with `nil` when the app has no handler. Only the latest launch link waits; one
tapped while another waits takes its place.

## Setup, in order

```swift
// 1. Before creating the client: the wrapper's name in `Kirora-SDK`. Kirora refuses every
//    call whose version isn't 1 to 40 of 0-9 A-Z a-z . + - (so not `1.0.0_rc1`): such a
//    version is ignored and logged, and the SDK's own name sent.
KiroraWrapper.setSDK(name: "kirora-react-native", version: wrapperVersion)

// 2. Tokens answered from JavaScript or Dart.
let tokens = KiroraWrapper.TokenRequests { requestId in
    emit("kirora.fetchUserToken", ["requestId": requestId])
}

// 3. The client, with the app's options forwarded. No beforeSend: see below.
let kirora = Kirora(options: KiroraOptions(
    clientKey: clientKey,
    fetchUserToken: hasFetchUserToken ? { try await tokens.fetchUserToken() } : nil,
    // reason.rawValue is "fetch_failed" or "refused", the spec's names.
    onAuthenticationFailed: hasAuthenticationFailedHandler
        ? { reason in emit("kirora.authenticationFailed", ["reason": reason.rawValue]) } : nil,
    push: pushOptions,
    requireTrackingConsent: requireTrackingConsent,
    trackSessions: trackSessions,
    trackAppLifecycle: trackAppLifecycle,
    logLevel: logLevel,
    apiUrl: apiUrl,
    inApp: inAppOptions,
    linkSchemes: linkSchemes,
    allowCustomHtml: allowCustomHtml,
    // Only when the app has one: with it set, every app action counts as handled.
    handleInAppAction: hasInAppActionHandler ? { action in emit("kirora.inAppAction", action) } : nil,
    // Only what the app set: .system when it left colorScheme out, and a nil `mode` in
    // inboxTheme when it left that out, or the inbox stops following colorScheme.
    colorScheme: colorScheme,
    language: language, // nil when the app left it out
    inboxTheme: inboxTheme
))

// 4. Callbacks the app answers, if it set them.
KiroraWrapper.setDeepLinkHandler { url in await askApp("handleDeepLink", url) }
KiroraWrapper.setForegroundPresentationHandler { data in await askApp("showInForeground", data) }

// 5. Taps, once the wrapper's language is listening.
KiroraWrapper.setTapListener { tap in emit("kirora.pushTapped", tap) }
```

From the wrapper's language, answer a token request with `tokens.answer(requestId, token:)`
or `tokens.fail(requestId, message:)`. A `nil` or empty token (the app's `fetchUserToken`
gave none) is a failed fetch, as `fail` is.

## What the SDK guarantees

- **Tokens.** The 30-second limit covers the whole round trip. A request unanswered by then
  fails as `UserTokenError`; an answer that comes later, or one for an earlier user's
  request, is discarded. Every request is answered once, so nothing waits for good.
- **Order.** Forward `identify()` with `kirora.startIdentify(token)` and `logout()` with
  `kirora.startLogout()`, straight from the bridge call, not inside a `Task`: each takes its
  place in the order before it returns, as `track()` does, so an event never joins the wrong
  user. Settle the wrapper's promise or future from the task each returns. A sign-in called
  after a logout waits for that logout to finish, about 5 seconds at most. Forward
  `setPushConsent()` the same way, with `kirora.startSetPushConsent(granted)`, so a choice
  is never recorded for the next user. Forward `setPushEnabled()` with
  `kirora.startSetPushEnabled(enabled)`, which saves the choice before it returns. The last
  call wins, so the wrapper needs no queue of its own. The inbox's changes work the same
  way: `kirora.startMarkInboxMessageRead(id, read:)`, `kirora.startMarkAllInboxMessagesRead()`
  and `kirora.startDeleteInboxMessage(id)`. Kirora hears them in the order you call them, as
  the user they were called for, and a logout called next lets them go first.
- **Taps.** The SDK reports the tap to Kirora and opens its link before the listener hears
  it (it waits up to 1.5 seconds for the report). Taps before the listener is attached (one
  that launched the app) are held, the latest ten, and delivered in order when it is. A tap
  carries the push's data as JSON values, the button's position (nil for the notification
  itself), the action identifier, and the link opened.
- **Native listeners.** An app may also add `Kirora.addNotificationClickListener` in native
  code; both hear each tap. Each holds the taps it missed (the latest ten) until it has a
  listener, so a detached wrapper's next listener hears them whatever the app listens to.
- **Buttons.** A push's buttons come from the app's Notification Service Extension
  (`KiroraNotificationService`), which the wrapper doesn't create: its README says so.
- **Callbacks.** `handleDeepLink` and foreground display wait 1.5 seconds at most for the
  app's answer, then act as if there were no callback: the link is opened, the push shown.
  An app's own native `handleDeepLink` decides first. A Kirora push's foreground display is
  decided by the SDK before the app's notification delegate is asked, so plugins answering
  `willPresent` for pushes they didn't make (`firebase_messaging`, `flutter_local_notifications`)
  can't hide it: the wrapper's foreground handler is the app's only say.
- **Teardown.** When the wrapper's language goes away but the app doesn't (a Flutter
  engine torn down, a React Native bridge invalidated), call `KiroraWrapper.wrapperDetached()`,
  not `setDeepLinkHandler(nil)`: taps are held again and a tap's link waits for the next
  `setDeepLinkHandler`, as at launch. `nil` means "set up, with no handler": links open at once.
- **Launch links.** After `installPushIntegration()`, a tap's link heard before the first
  `setDeepLinkHandler` call waits for it (10 seconds at most), then goes the usual way. The
  tap listener hears that tap after its link has gone.
- **Web links.** A tap's link that neither the app's handler nor the wrapper's claims opens
  with iOS, in the browser or the app that owns it. The app's delegate isn't asked (Flutter's
  and React Native's claim any web link) unless the app lists the link's host in
  `KiroraUniversalLinkHosts` in its Info.plist. Route the app's own universal links in the
  wrapper's deep-link handler.
- **Methods.** Every method and option in the public interface is there to forward; nothing
  is reimplemented.

## In-app messages and the inbox

- **The inbox's own words** are in the app's `language`, or without one, in the language iOS
  shows the app in. Pass on `language` and `setLanguage(_:)` as they are: the SDK checks the
  tag. An app translated in JavaScript or Dart must set `language`, or list its languages
  under `CFBundleLocalizations` in its `Info.plist`; otherwise the inbox uses the app's
  development language, usually English. Say so in the wrapper's guide.
- **Links** in messages and the inbox go to the handler of `setDeepLinkHandler`, as a push's
  do: after a native `handleDeepLink`, and for 1.5 seconds at most. The message goes on to
  its next action meanwhile. The inbox panel closes only once a link has opened in the app.
- **Placements.** Where the wrapper's own layout sets the frame of a `KiroraPlacementView`
  (Yoga, a Flutter platform view), its `onHeightChange` is called with the message's height at
  the view's width: at once when you set it, each time the height changes, and with 0 when
  the message leaves.
  Give the view its width even while its height is 0. A message is drawn in a view with no
  height, but doesn't count as displayed there.
- **Placement ids** are 1 to 64 letters, digits, hyphens and underscores. No message can
  use any other id, and the SDK doesn't report one to Kirora.
- **Tooltips** point at a `UIView` with a `kiroraElementId`; clear it when a view is reused.
  A wrapper whose elements aren't views (Flutter) puts an empty one over each, with
  interaction off and its alpha left at 1, keeps its frame up to date, hides it
  (`isHidden`) while the element can't be seen, and removes it with the element.
- **Scrolling to an element.** The SDK scrolls any `UIScrollView` itself. For the rest, set
  `KiroraWrapper.setElementScroller`: it's asked when a tour moves on to an element that
  isn't on screen. Move and show the marker before answering; the SDK looks at the marker,
  not the answer, and waits 1.5 seconds at most. If the marker still isn't on screen, you
  aren't asked for it again on that screen until it has been seen.
- **Replacing the client.** Call `destroy()` on the old client before making a new one: its
  message and the inbox panel leave the screen. Placements, the inbox button and the inbox
  list already on screen go over to the new client; listeners don't, so add them again.

## `beforeSend`

It must answer before an event is stored, which an asynchronous bridge can't. Run it in the
wrapper's language on every event the app tracks (`track`, `trackScreenView`) before
forwarding, with the rules of "Redaction before storage". The SDK's automatic events
(`Session Started`, the `Application …` events) carry no app-supplied values and don't pass
through it; the wrapper's README says so.

Forward both the event as the app recorded it and what `beforeSend` returned:

```swift
kirora.track(name, properties: properties, storedProperties: redactedProperties)
kirora.trackScreenView(name, storedProperties: redactedProperties)
```

- `properties` are the app's own. They only decide which in-app messages the event triggers,
  on the device, and are never stored, sent or logged. This happens even when `beforeSend`
  drops the event or the user has refused tracking.
- `storedProperties` are what is stored and sent, if the user allows tracking. Pass nil when
  `beforeSend` dropped the event. An empty dictionary is an event with no properties. If they
  can't be read as JSON, the problem is logged and nothing is stored.
- `trackScreenView` always sets the current in-app screen to `name`.
- Without a `beforeSend`, pass the same properties twice.
- If `properties` can't be read as JSON, the problem is logged and the event triggers no
  message. `storedProperties` are still stored.

## A fallback in the wrapper's language

A wrapper may carry its own implementation for where the native module isn't linked (Expo
Go, unit tests). It follows the interface like any SDK, and never runs beside this one for
the same workspace on a device.
