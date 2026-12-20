# Lagoon for iPhone and iPad

This preview uses iOS and iPadOS 17 or later. Build with Xcode 27, Swift 6 and the 27 SDK. It implements the same [SSH device and Harness model](DEVICE_MODEL.md) as Android. No hub, new network listener or backend migration is required.

## Try a session

1. Choose **Add SSH Device**, enter a host such as `user@workstation:22`, choose an authentication method and save. Saving is offline. Give Lagoon Local Network access when connecting to a LAN host.
2. Choose **Connect** under OpenCode 2.x Native. Before trusting a new SSH key, compare the displayed algorithm and SHA256 fingerprint with the host administrator. A mismatch stops login. Changing endpoints or resetting trust retires the old local sessions and drafts after confirmation.
3. Attach to a running OpenCode 2.x service. For the default registration, **Manage Harness** also offers explicit start and restart actions. Keep Python 3 and process inspection available on the host for [listener verification](../ios/TransportDependencies/README.md).
4. Open a session or create one in the chosen execution folder. Inspect **Files**, **Changes** and **Activity** from the conversation. Files are read through scoped SFTP. Text previews are limited to 512 KiB. Native inline attachments share a 20 MiB budget and images are resized to at most 2,000 pixels per side.
5. Use **Queue** for later input and **Steer** to address active work when offered. If the receipt is lost, check history and queued input before reusing the draft. Interrupting a turn requires confirmation. Review permissions and questions in the app. Another client may have already resolved them.

Each SSH device can host several Harnesses. A disabled parent preserves its children’s settings. Disabling a single Harness keeps its siblings connected. Discovery runs on request. Optional operations depend on the host protocol and advertised capabilities.

| Connection | Scope and limitations |
| --- | --- |
| OpenCode 2.x Native | Primary connected test path. Supports a protected active-session inventory, SSE, history, prompt delivery, queue control, reviews and schema-dependent changes. Eligible for foreground reconnection. |
| DeepSeek Harness | May start a managed DSH service on explicit connection. RPC, multiplexed events and live review ownership depend on host version. |
| Codex | SSH stdio app-server threads, turns, steering and request-specific grants. Reconcile by turn ID. |
| OpenCode ACP and Antigravity ACP | SSH stdio with capability negotiation. Activity covers observed sessions. History, directory selection, models and inputs depend on the agent. |

Closing a channel-bound connection or suspending the app can interrupt a turn. Test each secondary adapter with the intended host version before relying on it. No automatic approval, terminal, APNs, App Group, push relay or ordinary timeline widget is included.

## Windows, monitoring and privacy

Compact windows have independent Sessions, Inbox and Devices stacks. Wider windows use a split view and contextual inspector. Open a session in another iPad window from its menu. Editing ownership moves explicitly between windows. Connections, request ownership and delivery records are shared in the process.

System navigation, toolbars, sheets, text fields, pickers and safe-area bars use SwiftUI’s native materials. The Send action uses the system prominent glass style on 26 and later. SDK 27 field, picker, toolbar and compact Island adaptations have availability guards. Transcript, code and diff surfaces use ordinary content styles. See Apple’s [Liquid Glass adoption guide](https://developer.apple.com/documentation/technologyoverviews/adopting-liquid-glass), [materials guidance](https://developer.apple.com/design/human-interface-guidelines/materials) and [Live Activities guidance](https://developer.apple.com/design/human-interface-guidelines/live-activities).

SSH secrets use the unlocked, device-only Keychain. A separate Keychain key protects encrypted SQLite records for the device library, drafts and recent history. Clearing cached history preserves drafts. Keep a separate recovery copy of irreplaceable keys. A changed signing identity can make existing Keychain data inaccessible.

Enable **Task notifications** per Harness. Denial leaves Inbox available. Generic local alerts omit hostnames, commands, file paths, prompts and answers. Tapping one routes to the app. A saved reminder rechecks no server data by itself. The Live build can follow one confirmed root task using **Follow on Lock Screen**. Activity state contains a random reference, status and times. Updates become stale after 90 seconds without confirmation. Switching the followed run never stops remote work.

Foreground streams stop on suspension. Optional background refresh is a short, discretionary read of tracked Native work using a previously verified connection while protected data is accessible. There is no guaranteed off-app discovery or delivery. Reopen Lagoon to reconcile.

## Build, test and sideload

Use an Apple silicon Mac with Xcode 27 and both iPhone and iPad simulator runtimes installed. From the checkout root, with Python 3.14 available as `python3`, run

```sh
bash ios/TransportDependencies/prepare.sh "$HOME/.build/Lagoon/iOS/ssh"
python3 -B scripts/ios/verify.py
python3 -B -m unittest discover -s scripts/ios -p 'test_*.py'
bash scripts/ios/test.sh
bash scripts/ios/archive.sh
```

Set `LAGOON_SSH_ROOT` to the same absolute directory if using a different scratch root. The [Linux transport suite](../ios/TransportDependencies/README.md) exercises real SSH without Apple frameworks. The simulator script creates disposable devices and a loopback SSH service, then requires the connected unit and UI journeys on both device families. Test credentials stay in test bundles in a temporary copy.

The [iOS workflow](../.github/workflows/ios.yml) runs for relevant PRs and by manual dispatch. Like Jiran Monitor’s unsigned build, it archives with signing disabled, checks the payload and uploads an Actions artifact. It has read-only repository access and no release step. Download **lagoon-ios-unsigned** within seven days, extract it, and run `shasum -a 256 -c SHA256SUMS` in the extracted directory. Local output is under `~/.build/Lagoon/iOS/dist-ios`.

| Artifact | Contents | Installation |
| --- | --- | --- |
| `Lagoon-iOS-*-Live.ipa` | Host plus LagoonActivity.appex | Re-sign both targets with related unique IDs and matching profiles. Verify the extension survives installation. |
| `Lagoon-iOS-*-Core.ipa` | Host only, with local notifications | Use when a signer cannot preserve or provision the extension. |

An unsigned IPA needs signing before installation. For a direct source install, sign into Xcode with a free Apple Account, enable Developer Mode on a paired device and open `ios/Lagoon.xcodeproj`. Set `DEVELOPMENT_TEAM` and a unique `LAGOON_BUNDLE` in the ignored `ios/Config/Local.xcconfig`, then run the **Lagoon** or **LagoonCore** scheme using automatic signing. For a downloaded IPA, use a trusted local re-signer that supports your device and the chosen variant. Never provide credentials or signing material to this workflow.

[Apple’s Personal Team profiles](https://developer.apple.com/help/account/basics/about-your-developer-account) expire after seven days. Renew before expiry with the same team and bundle IDs. Live and Core use the same host ID and replace one another. Keep a known-good signed build and checksum. Verify storage compatibility before switching or downgrading.

## Device acceptance still required

Record OS build, model, installer version, variant and outcome for each test. Do not include secrets or private task text.

- Install and renew each variant with Xcode Personal Team and the selected free re-signer. Verify Keychain continuity, draft recovery, notification denial and extension presence.
- Check iPhone Lock Screen, compact, expanded, minimal and limited-width Island presentations where supported. Verify stale state, user dismissal and completion. Check the iPad Lock Screen separately.
- Resize iPad windows through three, two and one column. Confirm independent navigation, keyboard shortcuts, draft ownership, VoiceOver, largest Dynamic Type, increased contrast, reduced transparency and reduced motion in English and Simplified Chinese.
- Verify lock and app-switcher privacy, key mismatch, unavailable Local Network access, network changes, simultaneous sessions, another client resolving a review and reconnection after suspension.

An archive or simulator result cannot establish these hardware and installer outcomes.
