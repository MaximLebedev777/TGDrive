<p align="center">
  🌐 <strong>English</strong> · <a href="./README.ru.md">Русский</a>
</p>

# TGDrive

**Your personal cloud, powered by Telegram.**

A native iOS application (Swift 6, SwiftUI, iOS 16.0+) that turns a private Telegram channel into your personal cloud storage for original photos and videos with zero compression, optional end-to-end AES-256-GCM (Argon2id) encryption, streaming ZIP64 archiving and splitting for huge videos, an in-process local `tg-ws-proxy` transport without VPN APIs, full post-reinstall recovery, and safe iPhone storage cleanup.

---

## Features & Architecture

- **Real Telegram MTProto Integration (`TDLibKit` / TDLib 1.8.71)**: Native user authentication via API ID, API Hash, phone number, verification code, and Telegram 2FA cloud password (SRP). No Telegram Bot API is used.
- **Reinstall Recovery & Cloud Discovery**: Your private `TGDrive` channel is tagged with a `TGDrive service channel` service marker containing a unique `TGDrive UUID`. After reinstalling the app, TGDrive automatically locates your existing cloud channel (or prompts you to pick one if multiple exist) without creating duplicates, and rebuilds the local SQLite database from verified `*.tgdrive.manifest.json` files.
- **Lossless Originals Without Compression**: Photos and videos are uploaded strictly as Telegram documents (`disableContentTypeDetection = true`), preserving original filenames, resolution, and file formats (including HEIC, RAW/DNG, PNG, MOV, and MP4).
- **Huge Videos (Streaming ZIP64 + ~1 GiB Volumes)**: Large videos are streamed directly into ZIP64 (Store mode — no transcoding, never loaded whole into RAM) and split into ~1 GiB volumes adapted to your account's live Telegram file limit (standard / Premium), with per-part SHA-256 hashes and a verified manifest.
- **End-to-End AES-256-GCM + Argon2id Encryption**: Optional on-device encryption performed **before** uploading to Telegram, using a unique 32-byte random salt and unique nonce per file/part (reference C `P-H-C/phc-winner-argon2` + `CryptoKit.AES.GCM`). Passwords are never stored in plaintext.
- **In-Process Local Proxy (`tg-ws-proxy` on iOS Without VPN)**:
  - The upstream Python `Flowseal/tg-ws-proxy` cannot be spawned as a subprocess inside the iOS app sandbox.
  - `ProxyManager` implements a native in-process Swift server using `Network.framework` (`NWListener` bound strictly to `127.0.0.1`), `CommonCrypto` (AES-256-CTR), and RFC 6455 TLS WebSocket (`wss://kws*.web.telegram.org/apiws` or an optional Cloudflare Worker WSS domain).
  - Does **not** use iOS VPN APIs or `NetworkExtension`, and never routes traffic from other apps.
  - **Fail-closed**: When **Enable Proxy** is on and the local proxy is unavailable, direct Telegram connections are strictly blocked and a clear error is displayed.
- **Safe “Free Up Space”**: Verifies online in Telegram that the manifest and every archive part exist and match recorded remote identifiers before allowing removal of local copies from Photos. Always requires user confirmation plus the iOS system deletion dialog. Originals in Telegram are never deleted.
- **Full English & Russian Localization (iOS Per-App Language)**:
  - Ships complete `en.lproj` and `ru.lproj` app and permission localizations (`InfoPlist.strings` + `Localizable.strings`).
  - Integrates natively with **iOS Settings → TGDrive → Language**.
  - Accessible directly from inside the app via **Settings → Appearance & Language → App Language** (and from the language button on the initial setup screen).
- **iOS Background Limitations**:
  - Registers `BGProcessingTask` (`com.tgdrive.ios.sync`) for opportunistic background continuation, while respecting iOS system limits — keep the app open in the foreground for multi-gigabyte video uploads.

### Modular Structure (`Packages/TGDriveKit`)

The codebase is split into independent Swift 6 modules:
`TGDriveApp`, `Authentication`, `TelegramClient`, `CloudManager`, `CloudDiscovery`, `PhotoLibrary`, `SyncEngine`, `UploadManager`, `DownloadManager`, `ArchiveManager`, `EncryptionManager`, `ProxyManager`, `StorageManager`, `MetadataDatabase`, `RecoveryManager`, `Settings`, `UI`, and `TGDriveModels`.

---

## Building Unsigned IPA via GitHub Actions (No MacBook Required)

TGDrive is designed so that compilation, testing, and IPA packaging run entirely through your browser and GitHub Actions — **no MacBook and no Apple Developer Account are required**.

### 1. Upload TGDrive to GitHub

1. Create a new repository on [github.com/new](https://github.com/new) (public or private), e.g., `TGDrive`.
2. Push the contents of the `TGDrive/` folder to the root of your repository (via Git or the GitHub web interface):
   ```bash
   cd TGDrive
   git init
   git branch -M main
   git add .
   git commit -m "Initial TGDrive iOS app"
   git remote add origin https://github.com/<YOUR_USERNAME>/TGDrive.git
   git push -u origin main
   ```
3. Verify that the repository contains exactly one GitHub Actions workflow file:
   `.github/workflows/build.yml`

### 2. Run the Single Build Workflow

The **Build TGDrive Unsigned IPA** workflow runs automatically on:
- every `push` to `main` or `master`;
- every Pull Request.

To trigger a build manually from your iPhone or browser:
1. Open your repository on GitHub.
2. Go to the **Actions** tab.
3. Select **Build TGDrive Unsigned IPA** in the left sidebar.
4. Click **Run workflow** → choose branch `main` → click **Run workflow**.

On the `macos-15` runner with **Xcode 16.4** and **Deployment Target iOS 16.0**, the workflow will:
1. Generate `TGDrive.xcodeproj` from `project.yml` via XcodeGen.
2. Resolve Swift Package Manager dependencies (`TDLibKit`, `phc-winner-argon2`).
3. Run the `TGDriveTests` unit test suite on an iOS Simulator.
4. Build the Release target for `iphoneos` with `CODE_SIGNING_ALLOWED=NO` and `CODE_SIGNING_REQUIRED=NO`.
5. Package `Payload/TGDrive.app` into `TGDrive-unsigned.ipa` and verify archive integrity, `Info.plist`, `CFBundleIdentifier` (`com.tgdrive.ios`), `MinimumOSVersion` (`16.0`), `en.lproj` / `ru.lproj` localization bundles, and absence of any code signature.

### 3. Download `TGDrive-unsigned.ipa` (GitHub Actions Artifacts)

1. Open the **Actions** tab and click a completed green workflow run.
2. Scroll down to the **Artifacts** section.
3. Click **`TGDrive-unsigned-IPA`** to download a ZIP containing:
   - `TGDrive-unsigned.ipa` — ready-to-sign unsigned IPA (iOS 16.0+);
   - `xcodebuild-release.log` — full Release compilation log;
   - `xcodebuild-test.log` — full unit test execution log;
   - `build-environment.txt` — Swift version, Xcode version, Deployment Target, Bundle ID, and SHA-256 of the IPA.

> If the build fails, no dummy IPA is created or uploaded — inspect the failed step log in GitHub Actions.

---

## Self-Signing & Installing the IPA

**TGDrive contains no built-in signing system, certificates, or provisioning profiles.** Choose your preferred sideloading or signing tool to install `TGDrive-unsigned.ipa` on your iPhone (iOS 16.0+):

| Installation Method | How It Works | Limitations |
|---|---|---|
| **AltStore / SideStore** | Signs the IPA with your free or paid Apple ID and installs it on iPhone (SideStore refreshes directly on-device without a PC after initial setup). | With a free Apple ID: max 3 active sideloaded apps (including AltStore/SideStore), signatures expire every **7 days** and require renewal; certain restricted entitlements are unavailable. |
| **Personal Apple Developer Certificate** (\$99/year paid account or compatible ad-hoc/enterprise signer) | Sign `TGDrive-unsigned.ipa` with your own certificate and provisioning profile using `ios-app-signer`, `zsign`, `Feather`, `ESign`, etc. | Requires an active paid Apple Developer certificate; valid up to 1 year. |
| **LiveContainer** | Runs unsigned/re-signed IPAs inside a container app on iOS without consuming the 3-app free Apple ID limit. | Requires LiveContainer to be installed first (via AltStore/SideStore); background execution and certain system integrations depend on LiveContainer's runtime constraints. |
| **TrollStore** | Permanent installation without 7-day signature expiration on supported devices. | Supported **only** on specific iOS versions (e.g., iOS 14.0 – 16.6.1 / 17.0 depending on SoC and CoreTrust exploit availability). Unavailable on iOS 17.0.1+ / iOS 18+. |

> **iOS Compatibility**: TGDrive targets **iOS 16.0 and later**. Actual installation compatibility depends on your chosen signing/installation tool and device iOS version.

---

## Switching App Language on iOS

TGDrive supports **English** and **Russian** natively via iOS per-app language preferences:
- Inside TGDrive, open **Settings → Appearance & Language → App Language** (or tap the globe button on the onboarding screen) to jump straight to **iOS Settings → TGDrive**.
- Tap **Language** and choose **English** or **Русский** — iOS restarts TGDrive immediately in the selected language, including system dialogs and Photos permission alerts.

---

## Obtaining Telegram API ID & API Hash

1. Visit [https://my.telegram.org](https://my.telegram.org) and sign in with your Telegram account.
2. Open **API development tools**.
3. Create an application (iOS platform) and copy your **App api_id** and **App api_hash**.
4. Enter them on TGDrive's first-launch setup screen. If Telegram is restricted on your network, toggle **Enable Proxy** directly on the setup screen.
