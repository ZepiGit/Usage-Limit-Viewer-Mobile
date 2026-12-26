<p align="center"><img src="docs/media/brand/app-icon.png" width="76" alt="Usage Limits app icon"></p>

<h1 align="center">Usage Limits Mobile</h1>

<p align="center"><strong>Every AI limit. One glance.</strong><br>Usage and reset times for your AI subscriptions and prepaid API balances, in the app, on widgets and next to the clock.</p>

<p align="center">
  <a href="https://rookieenough.github.io/Orion-Data/app/?id=usage-limit-viewer-mobile"><img src="https://raw.githubusercontent.com/RookieEnough/Orion-Store/refs/heads/main/assets/orion-badge.png" width="155" height="44" alt="Get it on Orion Store"></a>
  &nbsp;
  <a href="https://raw.githack.com/ZepiGit/Usage-Limit-Viewer-Mobile/e63f204ab5e8e7b4ea86983734903620715d57ed/docs/demo/index.html"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/try-the-demo-dark.png"><img src="docs/images/readme/try-the-demo-light.png" width="155" height="44" alt="Try the demo"></picture></a>
</p>

<p align="center">
  <a href="https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/releases/latest"><img src="https://img.shields.io/github/v/release/ZepiGit/Usage-Limit-Viewer-Mobile?label=GitHub%20Releases&style=for-the-badge" height="28" alt="Download the latest GitHub release"></a>
  &nbsp;
  <a href="LICENSE"><img src="https://img.shields.io/github/license/ZepiGit/Usage-Limit-Viewer-Mobile?style=for-the-badge" height="28" alt="MIT license"></a>
</p>
<p align="center">
  <a href="docs/DEVICES.md"><img src="https://img.shields.io/badge/Android-SDK%2037-3DDC84?style=for-the-badge&logo=android&logoColor=white" height="28" alt="Android, compiles and targets SDK 37"></a>
  &nbsp;
  <a href="docs/DEVICES.md"><img src="https://img.shields.io/badge/iOS-16%2B-000000?style=for-the-badge&logo=apple&logoColor=white" height="28" alt="iOS 16 or later"></a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/01-hero-dark.png">
    <img src="docs/images/readme/01-hero-light.png" width="880" alt="Four phones: usage limits as a list, usage limits as rings, prepaid API credit balances, and upcoming resets grouped by day.">
  </picture>
</p>

<p align="center"><a href="#widgets">Widgets</a> · <a href="#cliproxyapi">CLIProxyAPI</a> · <a href="#services">Services</a> · <a href="#appearance">Appearance</a> · <a href="#your-data">Your data</a> · <a href="#install">Install</a></p>

<h2 id="widgets">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/headings/widgets-dark.png">
    <img src="docs/images/readme/headings/widgets-light.png" alt="Widgets" height="56">
  </picture>
</h2>


Usage widgets can show all accounts, one service, one account or a Custom selection. On Android, pin up to three accounts in total, mixing usage and prepaid balances. On iPhone, the **Pinned accounts** Lock Screen widget shows up to three usage accounts. Choose one balance separately for the **Credits** Lock Screen widget.

See [Widgets](docs/widgets.md) for layouts and [Notifications](docs/notifications.md) for pins, quiet hours, provider and account rules, and optional low-balance alerts.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/08-widgets-dark.png">
  <img src="docs/images/readme/08-widgets-light.png" width="880" alt="Widgets in every style and size: Account Rings, Mini Rings, Usage Bars, Usage Summary and Credits, from the real widget renders.">
</picture>

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/06-notifications-dark.png">
  <img src="docs/images/readme/06-notifications-light.png" width="820" alt="Status bar icon settings and the notification shade, with a close-up of the pinned status-bar icons: clock 4:20, Codex at 99% left, Claude exhausted, Grok at 76% left.">
</picture>
</p>

<p align="center"><img src="docs/images/readme/cliproxyapi-logo.png" width="64" height="64" alt="CLIProxyAPI logo"></p>

<h3 id="cliproxyapi" align="center">Use CLIProxyAPI? Connect it once.</h3>

<p align="center">See the limits of the Claude, Codex, Grok and Antigravity accounts on your server, in the app and on widgets, without signing in to each one again.</p>

<p align="center">
  <strong>1.</strong> Open the app.<br>
  <strong>2.</strong> Tap <strong>Sync CLIProxyAPI</strong> below <strong>Add account</strong> on Overview (or open <strong>Settings → CLIProxyAPI</strong>).<br>
  <strong>3.</strong> Enter the address and management key, then tap <strong>Connect</strong>.
</p>

<p align="center">It then stays in step by itself: accounts you add or turn off on the server appear or disappear at the next refresh.</p>

<p align="center">You need a recent CLIProxyAPI with remote management on, an <code>https://</code> address your phone can reach, and the management key (the password of your server’s control page).</p>

<p align="center">The key gives full control of the server. It stays encrypted on your phone and goes only to that server. The app changes nothing there.</p>

<p align="center"><a href="docs/cliproxyapi.md">Read the full guide →</a></p>

<h2 id="services">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/headings/services-dark.png">
    <img src="docs/images/readme/headings/services-light.png" alt="Services" height="56">
  </picture>
</h2>


Twelve subscriptions and ten prepaid credit APIs, on Android and iOS, including CCode, Ollama Cloud, MiniMax Token Plan, Vercel AI Gateway, DeepInfra and TokenRouter.

The same Ollama key can be a usage account and a credit account. Anthropic and OpenAI API balances cannot be shown. [See all supported services and details →](docs/PROVIDERS.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/10-providers-dark.png">
  <img src="docs/images/readme/10-providers-light.png" width="880" alt="Icons and names of the eleven supported subscriptions with what the app reads, and the ten prepaid credit APIs, including Ollama Cloud, MiniMax Token Plan, Vercel AI Gateway, DeepInfra and TokenRouter.">
</picture>

## Reading your usage

After an update, the first time you open the app you’ll see the installed version and a short list of changes. A fresh install skips this notice.

Open a usage account to see **Daily consumption** for the last seven days. The bars compare days within each limit. A drop from 70% left to 60% left counts as 10 percentage points. Gaps and resets can hide usage; **No data** does not mean zero. When recent readings suggest you’ll run out before the next known reset, the app estimates how long you have left. The estimate needs at least three readings and an increase within the last hour, even if you refresh less often.

**Settings → Diagnostics → Refresh by account** on Android or **Settings → Refresh by account** on iOS shows the last successful update, the last attempt and an estimate of the next refresh for usage and credit accounts. The system decides when background refreshes run. If a provider has paused automatic refresh, check the time shown before retrying. For an expired session, sign in again with the same account. For a rejected key, check the [key type, region and permissions](docs/PROVIDERS.md).

<h2 id="appearance">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/headings/appearance-dark.png">
    <img src="docs/images/readme/headings/appearance-light.png" alt="Appearance" height="56">
  </picture>
</h2>


Four themes — Warm dark, Pure black, Cool graphite and Light paper — plus bundled fonts. The Claude Code figure follows the account’s headline. English and German.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/11-themes-dark.png">
  <img src="docs/images/readme/11-themes-light.png" width="880" alt="Overview in the Warm dark, Pure black, Cool graphite and Light paper themes.">
</picture>

<h2 id="your-data">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/headings/your-data-dark.png">
    <img src="docs/images/readme/headings/your-data-light.png" alt="Your data" height="56">
  </picture>
</h2>


The app talks straight to each service, or to your own [CLIProxyAPI server](docs/cliproxyapi.md) if you connect one. This project runs no server and does no tracking; keys are encrypted with an Android Keystore key, or kept in the iOS Keychain. Widgets read cached data, not keys. You can [back up settings and account details](docs/security.md#encrypted-backups) for the same platform. Credentials and history stay off the backup. Phones, tablets and widget sizes are in [Devices](docs/DEVICES.md).

<h2 id="install">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/readme/headings/install-dark.png">
    <img src="docs/images/readme/headings/install-light.png" alt="Install" height="56">
  </picture>
</h2>


Get the signed Android APK of the [latest release](https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/releases/latest) from GitHub Releases or from the Orion Store:&nbsp;<a href="https://rookieenough.github.io/Orion-Data/app/?id=usage-limit-viewer-mobile"><img src="https://raw.githubusercontent.com/RookieEnough/Orion-Store/refs/heads/main/assets/orion-badge.png" height="44" alt="Get it on Orion Store" valign="middle"></a>

**Android** (SDK Platform 37, JDK 21), from the repository root:

```bash
./gradlew :app:assembleDebug        # build the app
./gradlew :app:testDebugUnitTest    # run the tests
```

**iOS** (macOS with Xcode and [XcodeGen](https://github.com/yonaskolb/XcodeGen)):

```bash
swift test --package-path ios/UsageLimitsKit   # run the shared logic tests
cd ios/UsageLimits && xcodegen generate         # create the Xcode project
```

Open the generated project in Xcode to sign and run it. GitHub Releases also includes an unsigned iOS archive; this repository has no App Store listing.

A [click-through demo](https://raw.githack.com/ZepiGit/Usage-Limit-Viewer-Mobile/e63f204ab5e8e7b4ea86983734903620715d57ed/docs/demo/index.html) shows the screens in a browser. Build notes and the rest of the reference are in [Details](docs/DETAILS.md). Found a problem? Open an [issue](https://github.com/ZepiGit/Usage-Limit-Viewer-Mobile/issues/new/choose).

[MIT](LICENSE), copyright (c) 2026 ZepiGit.
