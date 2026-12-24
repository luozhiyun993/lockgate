# Lockgate

[简体中文](README.md) · [English](README.en.md)

<img src="assets/icon.png" width="128" alt="Lockgate friendly padlock icon">

A native macOS desktop app that checks the proxy environment used by Claude without depending on a particular proxy client. It provides launch checks, continuous monitoring, process termination on confirmed faults, persistent lockout, and manual recovery. Lockgate only inspects the proxy environment: it does not provide a proxy and never changes the system proxy settings.

## Features

- Native SwiftUI window and menu bar, with a friendly illustrated padlock icon.
- Automatic detection of static system HTTPS proxies and actual tunnel routes.
- Separate network and process-inspection status and event entries. Unavailable process inspection does not overwrite network results, but still blocks managed launching and recovery.
- Exit-country validation and optional manually pinned exit IP.
- Protected launching and monitoring for Claude Desktop and Claude Code.
- Confirmed faults terminate selected processes and lock protection until manual recovery.
- Network timeouts leave existing Claude processes running while blocking new managed launches.
- Isolated fault simulations, an explicitly confirmed real emergency-stop test, a read-only diagnostic tool, and local event history.
- Token usage panel: token consumption and estimated cost recorded on this Mac, broken down by agent (Claude Code / Codex), Claude Code subagent, model, project, and day.
- Optional multi-device usage sync: several Macs upload per-day usage totals to a server you host, and the iOS app shows them together.
- In-app updates: checks daily or on demand, then downloads, verifies the signature, installs and relaunches once you confirm.
- Optional launch at login.
- iOS app (`iOS/`): checks the exit IP and region for a list of domains and shows token usage from your Macs. It has no launch gate or emergency stop.

The current interface is in Simplified Chinese. This English README documents the same behavior.

## Network blocking

The current interface has no network-blocking switch; ordinary builds provide process-level termination only. Blocking through the built-in proxy (0.4.x) was removed together with the built-in proxy. The source of the system-extension mechanism remains in the repository.

### System-extension mechanism (not offered in the interface)

The settings page does not offer this switch, and saving settings turns it off. The design notes below are kept for reference.

The design is an opt-in network-blocking switch with default Claude addresses, custom domain / wildcard / IP rules, and a separate option to cover other applications accessing those addresses. The switch alone does not mean filtering is active: managed launches require a fresh acknowledgement from the system extension. Ordinary ad-hoc builds show that filtering is unavailable.

The signed extension is designed to block selected Claude processes' outbound flows, including local proxy connections, after a confirmed unsafe proxy or exit. Recovery remains manual. Probe timeouts retain a previously approved connection state. Closing the window retains protection; normal pause or quit disables filtering first. Losing the host heartbeat for approximately eight seconds blocks identified protected flows. Close existing Claude sessions before first activation.

Source compilation and policy tests are verified; **signed system-extension interception has not been validated on a real system**. Unknown process identities, unavailable hostnames, pre-existing connections and proxy forwarding limit coverage. See [network filter setup and acceptance tests](docs/network-filter.md) for signing prerequisites and limitations.

## Install

Install the released build with Homebrew (requires macOS 13 or later):

```sh
brew install --cask luozhiyun993/tap/lockgate
```

Homebrew 7 and later only load third-party taps you have trusted; if the command above is refused, run `brew trust luozhiyun993/tap` first. The release is ad-hoc signed and not notarized, so macOS blocks the first launch. To allow it:

```sh
xattr -dr com.apple.quarantine /Applications/Lockgate.app
```

You can also download the DMG from [Releases](https://github.com/luozhiyun993/lockgate/releases) and install it manually.

### Updates

Version 0.6.1 and earlier have no in-app updater and need one manual upgrade as described above. After that, check for updates from **通用 → 软件更新**, the app menu, or the menu bar icon:

- Lockgate checks once a day by default; you can turn this off. A failed check is retried after about 30 minutes. A new version is only announced in the sidebar and the menu bar. Nothing is downloaded or installed on its own.
- **更新并重启** downloads the update, verifies its signature, replaces the app and relaunches it. While protection is running, it stops after the download and waits for a second confirmation; if you do not relaunch, the update is installed after you quit Lockgate. The app returns to observation mode after relaunching, so protection has to be enabled again; any existing lockout is kept.
- Update information and downloads come from this repository's GitHub Releases. Requests contain only the app name, version numbers and system language. Both the feed and the disk image are signed with the same private key, and nothing is installed if verification fails.

## Build and run

Requires macOS 13 or later, Swift 5.9 or later, and a network tool providing a system tunnel or a static macOS HTTPS proxy. The only third-party dependency is [Sparkle](https://sparkle-project.org), used for updates and fetched by SwiftPM during the build. From the project root:

```sh
bash scripts/build-app.sh
open "dist/Lockgate.app"
```

For development, use `swift run Lockgate`. The packaged app is ad-hoc signed locally and is not notarized. The packaging script builds both arm64 and x86_64 and creates a universal Apple Silicon / Intel application.

The app starts in **observation mode**: it checks the environment without terminating Claude. In **Exit & Rules (出口与规则)**, confirm the target country code and optional pinned IP, save your settings, then enable protection from **Overview (保护概览)**.

**Check Now (立即检查)** appears only on Overview and refreshes the real environment. The four simulations on the test page do not change live protection state.

Overview also provides **Emergency-stop all Claude (一键急停全部 Claude)**. After confirmation, it terminates all verified Claude Desktop / Code processes owned by the current user, regardless of the selected protection toggles. It never kills an unresolved process by name alone; save your work first.

Under **出口与规则**, the card **急停时一并关闭的软件** lets you add custom software (an `.app` bundle or a single executable). Automatic emergency stops, lockout enforcement and the one-click stop also terminate these apps and their helper processes. They are matched by executable path only and do not take part in the launch gate.

Closing the window leaves the menu bar app running. The **在 Dock 栏显示图标** toggle on the **通用** page hides the Dock icon (applied immediately); the app then lives only in the menu bar, and the window is reopened from the Lockgate menu bar icon via **打开控制面板**. Quitting stops monitoring and process enforcement. Reopening returns to observation mode while retaining any existing lockout. This version does not install a system daemon.

**通用 → 开机启动** opens Lockgate when you log in to your Mac. It is off by default and can also be managed in System Settings → General → Login Items & Extensions. The app still starts in observation mode and **does not enable protection by itself**: right after login the proxy is often not ready, and enabling protection then can count as a fault and lock immediately.

## Token usage

The "Token 用量" page parses local session logs read-only (`~/.claude/projects`, `~/.codex/sessions`). Usage counting does not read conversation content and is independent of the protection state; unless you turn on multi-device sync (below), usage never leaves this Mac. Switch between estimated cost and token views and filter by today / 7 days / 30 days / all; the page has a trend chart, a five-week calendar heatmap, and breakdowns by model / directory / subagent / day; while the page is open it re-reads appended log lines about every 30 seconds, and can be refreshed manually; it never calls any vendor API.

- Input, output, cache-read, and cache-write tokens do not overlap; Codex logs report cached tokens inside input, so they are split apart.
- A request that appears more than once in the logs, or is copied into a resumed session, is counted once.
- Counted usage is cached in `~/Library/Application Support/Lockgate/token-usage-cache.plist`, so later refreshes only read newly appended log lines; usage already cached survives an agent pruning its old logs (Claude Code keeps about 30 days by default). "清空用量缓存" at the bottom of the page recounts from the logs still on disk, which drops usage that only existed in the cache. Logs pruned before the first count cannot be recovered. Claude Desktop does not record usage locally.
- Cost is an estimate at public standard API rates (built-in price table; its check date is shown at the bottom of the page). It distinguishes Claude 5-minute / 1-hour cache writes and fast mode, and ignores long-context surcharges; subscription plans and third-party relays bill differently. Models without a known price are excluded from cost and marked "+"; click "更新价格表" at the bottom of the page to update prices: only on click, it downloads the public price file maintained by the LiteLLM project from GitHub, with no credentials, and stores it as `model-prices-remote.json` in the same directory (delete that file to return to built-in prices). You can also add or override prices by hand, with highest priority, in `~/Library/Application Support/Lockgate/model-prices.json` as `{"model-id": {"input": 2, "output": 10, "cacheRead": 0.1}}` (USD per million tokens).
- `swift run lockgate-diagnostics --usage` prints the same summary in a terminal.

### Multi-device sync and the iOS app

With several Macs, you can collect their usage in one place and read it on your phone:

1. Run the usage server in `server/` on a machine you control (Go standard library only, no database) and give it an access token.
2. On each Mac, turn on "多设备同步" at the bottom of the "Token 用量" page and enter the same server address and token. Days whose content changed are then uploaded about every 5 minutes, including while the main window is closed.
3. Open `iOS/LockgateMobile.xcodeproj` in Xcode, install the app on your phone, and enter the same address and token under "设置".

Sync is off by default. What is uploaded is per-day totals (date, agent, model, subagent type, the four token counts, and estimated cost), with no conversation content, session identifiers, or full paths; project directory names are uploaded only if you tick the separate option, and only the last path component. The iOS app also has an "出口检测" page: it requests `/cdn-cgi/trace` on a list of domains over the phone's current network and shows the current exit plus each domain's exit IP, region, and latency, and can say whether the exit satisfies the same rules as the Mac app (target region, pinned exit IP). The iOS app only checks and displays; it has no launch gate or emergency stop.

Deployment, address requirements (public hostnames must use HTTPS), the uploaded fields, and the API are described in [docs/usage-sync.md](docs/usage-sync.md), currently in Chinese.

## Protection rules

| Condition | Existing Claude processes | Managed launch / manual unlock |
| --- | --- | --- |
| Local proxy and exit checks pass | Keep running | Allowed; an existing lock still requires manual recovery |
| IP changes within the target country, without IP pinning | Warn and keep running | Allowed |
| Exit country does not match | Terminate and lock | Blocked |
| IP pinning is enabled and the address does not match | Terminate and lock | Blocked |
| System HTTPS proxy port explicitly refuses connections | Terminate and lock | Blocked |
| No system HTTPS proxy and complete probe routes include a non-tunnel path | Terminate and lock | Blocked |
| System proxy endpoint or proxy/tunnel mode changes during protection | Terminate and lock to avoid retaining the old proxy | Blocked |
| Network unavailable, exit lookup timeout, or unusable response | Keep running, show unknown, retry | Blocked |
| Process, route, or configuration inspection is unavailable | Keep running, show unknown, retry | Blocked |

IP pinning is an additional restriction; it does not override the target country. **Use Current Exit (使用当前出口)** fills the draft setting, which must then be saved. Automatic checks never change the configured country or pinned IP.

Local checks run approximately every 2 seconds. Exit checks repeat approximately 10 seconds after the previous request finishes; requests have a timeout of approximately 10 seconds. Command execution and system scheduling add latency. Network and local monitoring run independently so a slow exit lookup does not block local checks.

A lock remains until the user requests recovery and fresh checks pass. Pausing protection or reopening the app does not clear it. While protection is enabled and locked, "保存并重新检查" on the rules page acts as a manual recovery under the new rules: the lock is cleared only if network, exit and process checks all pass; otherwise it stays locked and the lock reason is updated to what this check found.

## Client-independent network detection

- Does not read client processes, installation paths, subscriptions, or configuration files. No external controller is required.
- Prefers a static macOS HTTPS proxy, checks its TCP endpoint, and explicitly routes the exit probe through that same proxy. Proxy rejection does not fall back to a direct request.
- With no system proxy, verifies that routes to both `1.1.1.1` and `8.8.8.8` use existing `utun`, `tun`, `ppp`, `ipsec`, or `wg` interfaces. An unrelated virtual interface alone does not pass.
- PAC/autodiscovery, SOCKS-only, HTTP-only, conflicting per-interface settings, and ambiguous bypass rules remain unknown. IP/subnet exceptions and wildcard exceptions outside `.local` are conservatively blocked. Compatibility depends on network mode, not client branding.
- Missing routes, interface transitions, and proxy timeouts wait for retry. Confirmed non-tunnel routes or connection refusal trigger a local fault.
- Reads `ip` and `loc` from `/cdn-cgi/trace` on `api.anthropic.com`, `claude.ai` and `platform.claude.com` over the selected transport. These are hosts Claude Code and Claude Desktop actually use; the trace is answered by Cloudflare's edge and carries no credentials. Every exit must satisfy the rules: a region or pinned-IP mismatch on any host trips, which also catches proxy rules that route the hosts through different nodes; a host that cannot be observed only makes the gate wait. When all hosts are observed, the "current exit" shown is the first host's and any host using a different exit is called out separately; otherwise the card says some hosts were not observed and lists the exits that were. With a pinned exit IP, every host's exit must equal that address. Path changes invalidate previous exit observations.
- "Overview → Per-domain exits" lists several domains (default withpersona.com, claude.ai, api.anthropic.com) and requests `https://<domain>/cdn-cgi/trace` for each over the same transport, showing the exit IP and region that the proxy rules use for that domain and whether it matches the current exit. "批量添加…" accepts many domains at once, separated by newlines, spaces, commas or semicolons; URLs are reduced to their host. Only Cloudflare-fronted domains can report an exit IP; other domains that return any HTTP response are shown as reachable with latency, without an exit IP. Redirects are not followed. "添加推荐域名" adds common Claude-related domains (the same list cleanip.io/claude probes). It runs once after the network path is first confirmed at launch, then only when you click "检测". Results from this list are diagnostic only and do not affect the gate; the gate uses the three fixed hosts above.
- In system proxy mode, launch Claude Code through this app: the launcher sets proxy environment variables and clears stale proxy/bypass variables. Externally launched CLIs may ignore system settings. Desktop applications must themselves follow the system proxy; custom application proxies and routing rules need separate validation.

## Protected applications and launching

Process identity prefers the executable path returned by `proc_pidpath`, falling back to the kernel-provided executable path in `KERN_PROCARGS2` when necessary. Mutable `argv[0]` and `ps` display names never authorize termination. Matching is limited to dynamically discovered Claude Desktop applications and Claude Code installations for the current user. Unrelated Node/Bun processes are not candidates based on their names alone; npm launches must match the actual Claude Code script. Exited or zombie candidates do not block inspection.

Unresolved Claude candidates are reported separately and block new managed launches/recovery without discarding verified targets. A confirmed network fault still terminates verified Claude targets; unresolved identities are never killed by name alone.

Claude Desktop and Claude Code can be selected independently. Desktop discovery uses the product bundle ID, system application registration, and outer app metadata from running executables; directory and app name are not fixed. Monitoring and launching share the discovery result. CLI discovery checks the current PATH, common native/Homebrew/npm locations, and nvm/asdf/mise/fnm/Volta layouts, keeping multiple native versions observable. npm scripts are identified through the product package name and `bin.claude` declaration rather than a fixed `cli.js` filename; common Node options and scripts relative to the process working directory are supported.

For shell aliases, unresolved shims or other layouts, enter a trusted `.app` or CLI command path in **Exit & Rules → Installation Location**; absolute paths and `~/` are accepted, while empty fields use automatic discovery. Product IDs, package names, and bounded installer layouts remain matching conventions, not signature authentication. Shell shims are not themselves termination targets. macOS access restrictions and unknown runtime options can still cause misses; use `lockgate-diagnostics --list-installations --list-processes` to verify coverage.

Desktop launches use the system application API. Claude Code launches in Terminal and checks the lockgate heartbeat, lock, settings, local proxy, and exit again immediately before execution. Terminal determines the initial working directory. For a particular project, change directories in Terminal and run:

```sh
"/your/path/Lockgate.app/Contents/MacOS/Lockgate" --guarded-cli
```

While protection is enabled and locked, matching processes launched elsewhere are also terminated after detection. Direct launches bypass the pre-launch gate and the original CLI remains available. Emergency termination sends TERM first, then KILL to remaining processes whose identity still matches. Work in progress may be interrupted.

## Testing

Use `swift run lockgate-diagnostics --list-processes` to inspect matched PIDs and local executable paths. It does not terminate processes or print session arguments.

```sh
swift test --disable-sandbox
bash scripts/verify-discovery.sh
swift run lockgate-diagnostics --list-installations
swift run lockgate-diagnostics --network
(cd server && go test ./...)
```

Tests cover country/IP policy, unknown network states, persistent locks, manual recovery, stale observations, process matching, and identity revalidation, plus the usage-sync data format, request logic, and server API. The automated termination test only terminates a disposable `/bin/sleep` child that the test itself created.

Diagnostics do not launch or terminate Claude and do not write protection state. Network requests are disabled by default; `--network` enables the Cloudflare lookup. Public IP output is hidden unless `--show-ip` is also provided.

The **Protection Tests (保护测试)** page offers:

1. **Safe simulation:** core exit, country drift, pinned-IP mismatch, and network timeout. Uses the real policy and lock model with isolated state and no process termination. This does not replace testing actual network failures.
2. **Real emergency-stop test:** after protection is enabled, explicit confirmation terminates the selected real Claude processes and locks protection. Save your work first. Return to Overview to check and unlock afterward.

Additional acceptance steps and verification results are in [docs/testing.md](docs/testing.md) and [docs/verification.md](docs/verification.md), currently in Chinese.

## Project structure

```text
Sources/LockgateCore/          Inspection, process matching, policy, persistence; exit probe and usage sync are shared with iOS
Sources/LockgateApp/           SwiftUI interface, monitoring, protected launches
Sources/LockgateDiagnostics/   Read-only diagnostic CLI
Tests/LockgateCoreTests/       Policy and process termination tests
iOS/                          iOS app: exit checks and multi-device usage
server/                       Usage server (Go)
scripts/                      App packaging and icon rendering
packaging/                    macOS bundle metadata
assets/                       README icon
docs/                         Requirements, test procedures, verification notes
```

The source repository excludes `.build/`, `dist/`, personal protection settings, server data, and runtime logs. Build the application locally using the commands above.

## Releasing

```sh
bash scripts/package-release.sh dist/release-notes.txt
```

Raise the version and commit first. The script rebuilds from the current commit and writes the DMG, `SHA256SUMS.txt` and `appcast.xml` to `dist/`. It refuses to run with uncommitted changes, a build number that did not increase, or a version that is already published. Upload all three to the release tagged `v<version>` and mark it as the latest: the app reads `appcast.xml` from the latest release, so leaving it out breaks update checks for every user. Increase `CFBundleVersion` in `packaging/Info.plist` for every release, because the app compares that number. The release notes are plain text and appear in the app's update card.

The signing key exists only in the publisher's login keychain (account `lockgate`); the matching public key is `SUPublicEDKey` in `packaging/Info.plist`. **If the private key is lost, installed versions can no longer update from within the app.** Export a copy and keep it offline:

```sh
.build/lockgate-arm64/artifacts/sparkle/Sparkle/bin/generate_keys --account lockgate -x lockgate-update.key
```

## Data and limitations

Settings and lock state are stored in `~/Library/Application Support/Lockgate/state.json`; on first run, existing settings and lock state are copied from the former `AgentAccountGuardian` directory. Events are stored in `events.json` in the same directory, with up to 200 entries. The directory uses mode 0700 and files use 0600. Settings contain the expected IP and last observed IP; events do not record account credentials, subscription URLs, or complete process arguments. The app does not read Claude passwords, cookies, or Keychain items. The events page can copy or export a plain-text report with a status summary and all events for sharing; exit IPs keep only their first two octets and home-directory paths are replaced with `~`.

With multi-device usage sync turned on, the server address and access token are stored in `usage-sync.json` in the same directory (mode 0600), and per-day usage totals are sent to the server you entered; the iOS app keeps its token in the system Keychain. Protection state, exit IPs, and events are never uploaded.

Ordinary builds retain process-level protection. Packets may be sent between a fault and process termination. Without an active signed filter extension, protection is unavailable when the app is not running, is forcibly stopped, or the system is asleep. The optional experimental filter has the limitations described above. Continuing to run during an unknown network state is an intentional availability trade-off, not a guarantee against direct connections.

Cloudflare's country classification may differ from the service provider's. A lookup validates only that request's path, and two route probes do not validate every Claude domain. This version does not comprehensively check DNS, STUN/WebRTC, IPv6 bypass, or all proxy routing rules. It does not implement account switching, fingerprint changes, timezone changes, or a root daemon. IP pinning is not a substitute for network isolation.

## Acknowledgments

The launch-check and emergency-stop ideas were inspired by [YOURSJEYO/claude-switcher](https://github.com/YOURSJEYO/claude-switcher). This is an independent Swift / SwiftUI implementation, not a complete port. It does not guarantee that an account will remain unrestricted.
