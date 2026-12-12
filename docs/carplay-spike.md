# CarPlay spike: voice-based conversational app

Status: spike, December 11, 2026. This is a throwaway prototype written to answer questions. It is not the feature. The prototype code is on the branch [`carplay-spike-prototype`](https://github.com/markdlabrecque/converse/tree/carplay-spike-prototype), which is not for merge.

The owner has approved two things for this spike. Opening Converse on the CarPlay screen counts as an explicit start; `STRATEGY.md` will be amended separately. CarPlay gets at most three screens:

1. A voice control screen showing the phone's statuses, with End and Mute through the call controls.
2. A screen shown when no server address is saved.
3. An error screen with fixed failure phrases.

CarPlay shows no transcript, history, approve buttons, settings or voice commands.

## Evidence labels

Each result has one of these labels:

- **Source-derived**: read in an Apple document or another cited source. Not observed.
- **Third-party report**: what another developer says they saw, on Apple's forums. Unverified, and no Apple reply.
- **Automated test**: a deterministic test was run. The environment is named with the result.
- **Simulator-observed** and **Device-observed**: seen by the owner in Apple's CarPlay simulator or on a real iPhone and car. There are none yet, so every such row below is **Pending**.

The agent that wrote this spike ran on Linux with no Mac, Xcode or iPhone. The CarPlay scene delegate has **not been compiled**.

## Sources

- **[S1]** Apple, *CarPlay Developer Guide*, October 2026 (PDF dated 2026-10-13): <https://developer.apple.com/download/files/CarPlay-Developer-Guide.pdf>
- **[S2]** Apple docs, *Voice-based conversation*: <https://developer.apple.com/documentation/carplay/voice-based-conversation>
- **[S3]** Apple docs, *CarPlay Voice-Based Conversation App* entitlement: <https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.carplay-voice-based-conversation>
- **[S4]** Apple docs, `CPVoiceControlTemplate`, `CPVoiceControlState`, `activateVoiceControlState(withIdentifier:)`, `CPVoiceControlState.actionButtons` and `maximumActionButtonCount`: <https://developer.apple.com/documentation/carplay/cpvoicecontroltemplate>
- **[S5]** Apple docs, `CPInterfaceController` methods `setRootTemplate`, `pushTemplate` and `presentTemplate`: <https://developer.apple.com/documentation/carplay/cpinterfacecontroller>
- **[S6]** Apple docs, *Preparing your iOS app for CarPlay development*: <https://developer.apple.com/documentation/carplay/preparing-your-ios-app-for-carplay-development>
- **[S7]** Apple docs, *Testing your app in CarPlay Simulator*: <https://developer.apple.com/documentation/carplay/testing-your-app-in-carplay-simulator>
- **[F1]** Apple Developer Forums thread 849047, September 2026, no replies: <https://developer.apple.com/forums/thread/849047>
- **[F2]** Apple Developer Forums thread 825736, May 2026, no Apple reply: <https://developer.apple.com/forums/thread/825736>
- **[F3]** Apple Developer Forums thread 763312, with an Apple Frameworks Engineer reply, September 2024: <https://developer.apple.com/forums/thread/763312>

## 1. Category rules

All items in this section are **source-derived**.

| Rule | What Apple says | Source |
| --- | --- | --- |
| Entitlement | `com.apple.developer.carplay-voice-based-conversation`, iOS 26.4 or later. It cannot be combined with another CarPlay category. | S1 (Entitlements table), S3 |
| Template limit | "Fueling and voice-based conversational apps are limited to a depth of 3 templates… These include the root template." | S1 (Templates) |
| Launch into voice | "Voice-based conversational apps must have a primary modality of voice upon launch; and after launch, appropriately respond to questions or requests and perform actions." Apple's docs add: "Give people a way to initiate conversations from your app's main template." | S1 (Additional guidelines), S2 |
| Voice control template | "Your app must display the voice control screen while voice-based services are active." From iOS 26.4 it can have up to 2 action buttons plus leading and trailing navigation bar buttons. | S1 (Voice control template), S4 |
| Allowed templates | Action sheet, alert, grid, list, tab bar, information, point of interest, and voice control (voice control needs iOS 26.4). Contact, map, now playing and search are not allowed. "Attempting to use an unsupported template triggers an exception at runtime." | S1 (template table), S2 |
| Showing text | "Optimize for voice interaction in the driving environment (for example, don't show text or imagery in response to queries)." For all CarPlay apps: "Never show the content of messages, texts, or emails on the CarPlay screen." | S1 |
| Wording about the iPhone | "Never instruct people to pick up their iPhone to perform a task… alerts or messages must not include wording that asks people to manipulate their iPhone." "All CarPlay flows must be possible without interacting with iPhone." | S1 (Guidelines for all CarPlay apps, 2 and 3) |
| Audio | "Only hold an audio session open when voice features are actively being used." Recording is generally not allowed in CarPlay, but voice-based conversational apps may record "only in conjunction with the voice control template." | S1 (Additional guidelines, Audio handling) |
| Locked iPhone | "CarPlay is frequently used while iPhone is in a locked state." Files with `NSFileProtectionComplete` or `CompleteUnlessOpen`, and keychain items that require an unlocked device, cannot be read while locked. | S1 |
| No car or phone control | Not in Apple's guide. Press reports from February 2026 say these apps "cannot control vehicle or iPhone functions", and guidelines 2 and 3 cover the iPhone side. Converse needs neither. | S1, press |
| Review | Request the entitlement at <https://developer.apple.com/contact/carplay> and agree to the CarPlay Entitlement Addendum. "Apple reviews each application using predefined criteria." Once the entitlement ships, "your app icon will appear on the CarPlay home screen. You cannot selectively show or hide CarPlay for certain people." App Store Review then applies the CarPlay guidelines. | S1 (Entitlements), S6 |

Three findings need an owner decision:

- **The approved setup wording breaks a guideline.** "Set up your server on your iPhone" asks the driver to handle the phone, which guideline 2 forbids. The prototype states the condition instead: "Converse needs a server address before it can start." Several of the phone's error phrases have the same problem, for example "Open Converse and tap Start conversation again." and "Microphone access is denied. Enable it in Settings." CarPlay needs its own fixed phrases (see question 2).
- **The guide allows 2 action buttons, and press reports say 4.** S1 says "up to 2 action buttons". MacRumors reported four. The prototype never uses more than 2. `CPVoiceControlState.maximumActionButtonCount` gives the real limit at runtime.
- **A voice-only root template may need a start control.** S2 asks for "a way to initiate conversations from your app's main template". The prototype starts automatically when CarPlay opens it, and shows a Start action button once the conversation has ended.

## 2. Templates and one source of truth

| Screen | Template | Why |
| --- | --- | --- |
| 1. Voice | `CPVoiceControlTemplate`, with one `CPVoiceControlState` per status: Ready, Connecting, Listening, Waiting for reply, Playing reply, Muted, Reconnecting | Required while voice is active (S1). Statuses switch with `activateVoiceControlState(withIdentifier:)` (S4). |
| 2. Setup | `CPInformationTemplate`: one label, no actions | An allowed template for static labels (S1, S2). |
| 3. Error | `CPInformationTemplate`: one fixed phrase and a "Try again" text button | Same template. A `CPAlertTemplate` would also work, but only one modal can be shown at a time (S5). |

Every screen is installed as the root template. The navigation depth therefore stays at 1, well under the limit of 3.

**Open: can the voice control template be the root?** (Source-derived, unresolved.) Apple's docs say `presentTemplate` accepts only action sheet, alert and voice control templates (S5), so the voice control template has always been modal. Neither `setRootTemplate` nor the category docs say whether it can be the root. Apple's forum reply in F3 says only that the app "should show the voice control template, open the microphone, and process the user's speech". The prototype first tries `setRootTemplate(voiceTemplate)`. If CarPlay refuses, it installs an information template as the root and presents the voice control template over it. The log line `Voice control as root: true|false` shows which happened.

**One source of truth: yes.** (Source-derived design, with an automated test.)

- `CarPlayScreen` in `Core/CarPlayScreen.swift` is a pure function of the values `SessionController` already publishes: `state`, `isConversationActive`, `isMuted`, `hasServerAddress` and `errorMessage`.
- The scene delegate subscribes to `session.objectWillChange` and re-renders. It stores only the last screen it showed, so it never shows the same one twice in a row.
- End and Mute still go through `CallKitCall` (`requestEnd` and `requestMute` run CallKit transactions), the same path the Live Activity uses.
- Automated test, run December 11, 2026 in the `swift:6.4.2-noble` container: `CarPlayScreenTests` passed, 4 tests, through `scripts/test-portable-core.sh --filter CarPlayScreenTests`. This covers the mapping only. Nothing CarPlay-specific was compiled.

Four caveats:

- **Rate limit.** "The voice control template applies a rate limit for voice control states, ignoring state changes occurring too rapidly or frequently" (S4). A quick Listening → Waiting → Playing sequence could leave a stale status on screen. This is Pending in the checklist. A fix would make the delegate re-send the current state after a short delay, without keeping state of its own.
- **Reconnecting does not exist yet.** `SessionController` has no 60-second retry window: a dropped connection ends the conversation. The Reconnecting state is declared but cannot be reached until the retry window ships, which is its own ticket.
- **Phrases are matched as text.** `errorMessage` is a `String`, so the prototype maps the phone's phrases to CarPlay phrases by prefix. That is a second copy of the phrases. The real ticket should change it to an enum carrying both texts.
- **Statuses are merged.** "Preparing speech recognition", "Starting to listen" and "Finishing speech recognition" all show as Listening on CarPlay. The phone keeps its finer statuses.

## 3. CarPlay and the existing CallKit call

| Question | Finding | Label |
| --- | --- | --- |
| Does CarPlay show its own call screen? | Apple's guide does not say whether a CallKit call from a non-communication app appears in CarPlay's Phone UI. CallKit is required only for the communication category. In F1, a developer with this exact entitlement reports that an outgoing `CXStartCallAction` call showed a call on the phone, but "the CarPlay Phone screen showed nothing" and the instrument cluster did not change. Only the microphone indicator appeared. | Source-derived (silent). Third-party report (no call screen). Simulator: **Pending**. Device: **Pending**. |
| Can both coexist? | Probably yes: nothing in S1 forbids a CallKit call while the voice control template is shown. Recording is allowed only together with the voice control template, so the voice template must stay on screen for the whole conversation. A system call screen covering it would break that rule. F2 reports that once the microphone is live, CarPlay turns the steering-wheel buttons into call controls, which do nothing without a CallKit call. With Converse's call they may end the conversation. | Third-party report. Simulator and device: **Pending**. |
| Who owns End and Mute? | CallKit does. Every End or Mute, whatever its source, becomes a CallKit transaction and comes back through `CXProviderDelegate`. If CarPlay shows no call controls (F1 suggests it may not), the only End or Mute on the CarPlay screen would be voice control action buttons that run the same transactions. The prototype has them behind `CarPlaySceneDelegate.showCallButtons` (default `false`, matching the approved design). | Code (prototype). Observed: **Pending**. |
| Does starting from CarPlay work while the phone is locked? | Unknown. `requestConversationStart` waits for `UIApplication.applicationState == .active` and a `foregroundActive` scene. Nobody has observed whether a CarPlay scene meets that with the phone locked. The saved address is in `UserDefaults`, which is not in the protection classes S1 lists. | Source-derived (partial). Device: **Pending**. |
| Does the app listen with no tap? | Risk. If CarPlay reopens Converse when the car connects, `didConnect` runs and the prototype starts listening without a tap, which would break the guardrail about an explicit start. | Device: **Pending**. |

## 4. Simulator and the entitlement

**Source-derived:** Apple says it will not run.

- "You can't [run] your app in a CarPlay environment until you have the requested entitlement, and add it to the App ID and provisioning profile for your app" (S6). The bracketed word is missing in Apple's text.
- "If your project uses automatic signing, instead of a custom provisioning profile, iOS doesn't install the app in CarPlay" (S6).
- "Xcode and Simulator require a Provisioning Profile that supports CarPlay" (S1).
- "In iOS 27 and later, CarPlay development requires an iPhone connected to your Mac and the CarPlay Simulator app" (S7). Starting with Xcode 27, that is Device Hub → Device → CarPlay Simulator. The owner's recorded toolchain is Xcode 27.2 with iOS 27.2 simulators (`docs/development.md`), so the old iOS Simulator CarPlay window may not be offered at all.
- During signing, Xcode checks that the CarPlay entitlement in the entitlements file matches the provisioning profile (S6). A device build of the prototype branch should fail to sign until Apple grants the entitlement.

**Simulator-observed: Pending.** Checklist rows A1–A3 below check whether an iOS 26.4 simulator runtime with the external CarPlay display still accepts the entitlement without a profile.

**Once Apple grants the entitlement** (source-derived, S1 and S6):

1. Enable the CarPlay capability on the App ID `com.converse.app`.
2. Create a manual provisioning profile for it.
3. Turn off automatic signing for the app target. `project.yml` sets `CODE_SIGN_STYLE: Automatic` today, so the ticket must add manual signing settings for the app and the widget extension.
4. Keep `CODE_SIGN_ENTITLEMENTS` pointing at `App/Converse.entitlements`. XcodeGen writes it from `project.yml`.

With all four done, the app appears in CarPlay Simulator from a connected iPhone and in any car, for every user of that build.

## 5. Code shape and ticket size

The prototype is on branch [`carplay-spike-prototype`](https://github.com/markdlabrecque/converse/tree/carplay-spike-prototype), at about 320 lines:

| File | Change |
| --- | --- |
| `ios/Converse/App/CarPlaySceneDelegate.swift` | New, about 190 lines. A `CPTemplateApplicationSceneDelegate`: start on connect, render on `objectWillChange`, three root templates, optional action buttons. |
| `ios/Converse/Core/CarPlayScreen.swift` | New, about 70 lines. A pure mapping from session values to a screen, plus CarPlay-safe phrases. |
| `ios/Converse/Tests/CarPlayScreenTests.swift` | New, 4 tests. Also added to `scripts/test-portable-core.sh`. |
| `ios/Converse/App/ConverseApp.swift` | Adds `static var session` and `static var call`, so the CarPlay scene uses the same runtime. |
| `ios/Converse/project.yml`, `App/Info.plist` | Adds a `UIApplicationSceneManifest` with `UIApplicationSupportsMultipleScenes` and only a `CPTemplateApplicationSceneSessionRoleApplication` entry. SwiftUI's `WindowGroup` keeps the phone scene. |
| `ios/Converse/App/Converse.entitlements`, `project.yml` | Adds the `com.apple.developer.carplay-voice-based-conversation` entitlement. |
| `ios/Converse/Package.swift` | Excludes the new App files from the SwiftPM test target. |

`Converse.xcodeproj` was not regenerated on Linux. Run `xcodegen generate` first.

### Recommended ticket scope

The ticket is blocked until Apple grants the entitlement. It has four parts:

1. **Error reasons as an enum** (a prerequisite, separate and small). Change `SessionController.errorMessage` to a typed reason that carries the phone text and a CarPlay-safe text. This removes the prefix matching.
2. **CarPlay scene.** Keep `CarPlayScreen` and its tests and the scene delegate. After the checklist, keep only one of the root or present paths. Use the guideline-compliant setup wording.
3. **Signing.** Switch to manual signing for both targets in `project.yml` and document the profile names in `docs/development.md`.
4. **Device checklist.** Port the rows below into `docs/development.md` as the acceptance record.

Estimate: about 1 day of code and tests for parts 1–3, plus one owner session in a car or CarPlay Simulator for part 4. The Reconnecting state depends on the separate retry-window ticket. Leave that state hidden until the retry window ships.

What looks too complex:

- The root-then-present fallback. Delete whichever path the checklist shows is unneeded.
- End and Mute action buttons, unless the checklist shows CarPlay has no call controls. Even then they are two buttons that call the existing CallKit requests.
- The three-screen limit is generous for this design. Do not add a list or tab bar root just to have somewhere to start from.
- Starting automatically on `didConnect`. If CarPlay relaunches Converse when the car connects, this must become a Start button on the voice template's Ready state, and the guardrail stays intact.

## Owner checklist (Xcode, CarPlay simulator)

Before you start:

1. `git fetch && git switch carplay-spike-prototype`
2. `cd ios/Converse && xcodegen generate`
3. Open `Converse.xcodeproj`.
4. Run a Mac server as usual and save its address in Converse's Settings.
5. In Console.app, filter on subsystem `com.converse.app`, category `carplay`, to see the log lines this checklist names.

Record the date, Xcode version, simulator or iPhone and iOS version, and SHA for each row. Leave a row Pending if it was not run.

### A. Entitlement before Apple grants it (question 4)

| # | Step | Expected (source-derived) | Result |
| --- | --- | --- | --- |
| A1 | Build and run on an **iOS Simulator** (iPhone 17, newest runtime). Does **I/O → External Displays → CarPlay** exist? | It may not exist on the iOS 27 runtime (S7). | Pending |
| A2 | If you have an iOS 26.4+ simulator runtime with the CarPlay display, run on it and open the CarPlay display. Does the Converse icon appear? Tap it. | Apple says no, because there is no profile (S1, S6). | Pending |
| A3 | If A2 shows the icon: does Console log `CarPlay connected`, and `Voice control as root: …`? | Not covered by the sources. | Pending |
| A4 | Select your **iPhone** as the destination with automatic signing and build. | Fails to sign: the profile lacks the CarPlay entitlement (S6). | Pending |
| A5 | Remove the entitlement line from `project.yml`, regenerate, then run on the iPhone and open Device Hub → Device → CarPlay Simulator. Is Converse on the CarPlay home screen? | No: no entitlement means no CarPlay app (S6). | Pending |

### B. CallKit and CarPlay (question 3)

Run this section where A2 or A3 worked, or later in CarPlay Simulator from a connected iPhone once the entitlement and profile exist.

| # | Step | Look for | Result |
| --- | --- | --- | --- |
| B1 | Tap Converse on the CarPlay screen. | Voice template visible? `Voice control as root: true` or the fallback? Did a conversation start without a further tap? Status goes Connecting → Listening. | Pending |
| B2 | While Listening, look at the CarPlay screen. | Does CarPlay show its own call screen, banner or call indicator on top of the voice template? Does the voice template stay visible? | Pending |
| B3 | Look for End and Mute on the CarPlay screen. | Are there system call controls? If none, set `showCallButtons = true`, rebuild, and check that the two action buttons appear and work. | Pending |
| B4 | Mute and unmute from the phone's Live Activity. | CarPlay shows Muted, then Listening. | Pending |
| B5 | End from the phone's Live Activity, or the call controls. | CarPlay shows Ready with a Start (mic) button. The microphone indicator goes away. | Pending |
| B6 | Speak a short turn and let the reply play. | Listening → Waiting for reply → Playing reply → Listening are all shown. Note any status skipped (rate limit). | Pending |
| B7 | In Settings, clear the server address, then reopen Converse on CarPlay. | Setup screen with "Converse needs a server address before it can start." | Pending |
| B8 | Stop the server and tap Converse on CarPlay. | Error screen with "Converse could not reach your server." and Try again. | Pending |
| B9 | Lock the iPhone (device only), then tap Converse on CarPlay. | Does the call start and listening begin? Console: `Start from CarPlay (connect): accepted…` or `unavailable`. | Pending |
| B10 | With Converse last on the CarPlay screen, disconnect CarPlay and reconnect it. | Does Converse reopen by itself and **start listening with no tap**? If yes, that is a guardrail problem (see question 3). | Pending |
| B11 | During a conversation, press the CarPlay Simulator's steering-wheel or hardware call button. | Does it end the call (F2)? | Pending |
| B12 | Background the phone app while only CarPlay shows Converse, with no active conversation. | Does the session disconnect (the `didEnterBackground` observer)? | Pending |
