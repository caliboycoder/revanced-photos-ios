# Pixel for iOS (Gunshot)

[English](README.md) · [日本語](README.ja.md)

**Gunshot (Pixel for iOS)** is a tweak and injection library for the official iOS Google Photos app that spoofs your device as a Google Pixel, enabling original-quality unlimited cloud backups and custom upload workflows. It integrates an optimized iOS port of the Go core from [xob0t/gotohp](https://github.com/xob0t/gotohp).

It runs inside the Google Photos app without a jailbreak (Sideloading, TrollStore and LiveContainer).

> [!NOTE]
> **This fork** ([caliboycoder/revanced-photos-ios](https://github.com/caliboycoder/revanced-photos-ios)) is built and tested for **LiveContainer**. Its [releases](https://github.com/caliboycoder/revanced-photos-ios/releases) contain `GunshotJailed.dylib` only, and the dylib updates itself from Pixel settings > Updates > **Check for updates**.

---

## 🌟 Key Features

- **Pixel Spoofing Uploads**:
  - **Original Quality (Unlimited)**: Spoofs a Pixel XL (Pixel 1) to upload photos and videos in full original quality without consuming Google account storage quota.
  - **Storage Saver**: Spoofs a Pixel 2 for unlimited uploads in Storage Saver quality.
  - **Account Storage**: Spoofs a Pixel 8 for original quality using standard account quota.
- **Native Backup Routing**:
  - Intercepts Google Photos' standard manual and automatic backup triggers and routes them through the Pixel queue.
  - Back up your library simply by using the Google Photos app normally.
- **Automatic Account Detection**:
  - Automatically detects the signed-in Google account and acquires OAuth tokens via Google Photos' existing SSO framework.
  - No need to extract or paste tokens manually.
- **Bulk Album Import**:
  - Imports entire albums directly with batch processing, and **Choose photos and videos** selects any number of items from the whole library (no 100-item limit).
  - The queue limit applies only to unfinished jobs, preserving completion history and deduplication across libraries of 10,000+ items.
- **Full Fidelity & Live Photo Support**:
  - Exports the current full-size PhotoKit rendition without additional re-encoding, preserving edits, portrait effects, and camera crops.
  - Uploads both the edited JPEG/HEIC and original RAW for RAW+JPEG assets, uploads RAW-only (ProRAW) assets with their rendered image, and pairs the matching still and video components of **Live Photos**.
- **Native UI Integration**:
  - Integrates the "Pixel settings" menu directly into the Google Photos profile sheet.
  - Optional banner to display the authentic Google Pixel "Unlimited storage" badge.
- **Multilingual Support**:
  - Fully localized in English and Japanese (includes embedded Simplified Chinese and Vietnamese catalogs).

---

## 🆕 What's New in This Fork

Changes on top of [tqmane/gunshot](https://github.com/tqmane/gunshot). Download: [latest release](https://github.com/caliboycoder/revanced-photos-ios/releases/latest) (`GunshotJailed.dylib`).

### New features

| Feature | Where | Notes |
| :--- | :--- | :--- |
| Check for updates | Pixel settings > Updates | Reads the [latest release](https://github.com/caliboycoder/revanced-photos-ios/releases/latest) of this fork, verifies size and SHA-256, and replaces `GunshotJailed.dylib` in LiveContainer's Tweaks folder. Close and reopen Google Photos to apply. Shows "Up to date" when there is nothing new. Copies injected into an IPA open the release page instead. Test builds also check the latest release, so they move on to it after a merge. |
| Upload from Files | Uploads > Choose from Files | Photos and videos from the Files app, including whole folders (searched recursively). |
| Not backed up | Settings > Library | Lists items with no Pixel upload. **Check with Google** looks up each item's exact file fingerprint in your library without uploading anything. |
| Not uploaded by Pixel | Settings > Library | Items Check with Google found in Google Photos that Pixel did not upload, for example ones from Google Photos' own backup that may use account storage. **Check N new items with Google** finds new ones directly; Not backed up marks unchecked items "not checked with Google yet". Select items to upload them with Pixel, check them again with Google (items deleted on photos.google.com move to Not backed up) or share a list of their dates and file names. Google keeps one item per identical file, so delete the old copy and empty the Trash before uploading again. |
| Free up space | Settings > Library | Lists only items with proof of a full-quality copy (an exact Pixel upload not edited since, or a Check with Google match). **Check N more with Google** confirms older Pixel uploads. Favorites are kept by default; deletion goes through the iOS prompt to Recently Deleted. |
| Duplicate photos | Settings > Library | Finds near-identical photos taken within two minutes of each other, on the device (Vision feature prints). |
| Problems | Settings > Queue management | Failed and retrying uploads with the reason, Retry and Remove. |
| Time left for uploads | Status row (Uploads and Pixel settings) | Items and data still to upload, and "About … remaining at … Mbps", measured from the last 30 minutes of uploads (including preparing and committing each item). |
| Upload speed in history | Upload history | Each upload shows its transfer time, speed (Mbps) and how many times it restarted. |
| Photo details | Share sheet | Camera, lens, exposure, colour, location, codec and bit-rate details of a photo, video or file. |
| Keep uploading in the background | Settings > Upload settings (jailed) | Off by default. Keeps uploading for as long as iOS or LiveContainer's multitasking window keeps the app running. |
| Hide storage offers | Settings > Appearance | Off by default. Hides the Google One low-storage and upgrade banners of Photos 8.3.0; quota itself is unchanged. Applies at the next launch. |
| Pixel settings | Profile menu | The app's own text says "Pixel" instead of "GoToHP" (for example "Upload with Pixel"); the settings entry is named "Pixel settings". Sections: Connection status, Account, Appearance, Google Photos integration, Library, Upload settings, Queue management, Upload history, Updates, Diagnostics, Developer. |
| Google Photos album destination | Uploads > Album | New uploads can be added to an existing Google Photos album or to a new one (created once, after the uploads finish). Album work runs after uploads and never changes upload results; Album status retries failed or uncertain album work. Ported from [nttzb0930/gunshot_for_ntt](https://github.com/nttzb0930/gunshot_for_ntt); see [docs/album-management.md](docs/album-management.md). |
| Integrity report | Settings > Library > Integrity report | Finds uploads Google Photos no longer has (Pixel uploaded them, but a later Check with Google did not find them, for example because they were deleted on photos.google.com) and offers to check again or upload them again. Also lists uploads whose queue copy is missing or damaged (they can never finish) and leftover queue files taking space, with buttons to remove them. Whether an item uses storage is not shown: Google does not report it. |
| Live Photos and capture dates from Files | Uploads > Choose from Files | A still and its video with the same name in one folder (`IMG_1.HEIC` + `IMG_1.MOV`) upload as one Live Photo when their Apple Live Photo identifiers match (the same check the upload uses); other files still upload separately. An XMP sidecar (`IMG_1.HEIC.xmp` or `IMG_1.xmp`, in a chosen folder) gives a file its capture date. Google Photos still prefers a date stored inside the file itself. |
| Upload from links | Uploads > Upload from links | Paste links to photos or videos, one per line (up to 10,000 links). Pixel downloads each one and uploads it. One link to a shared album uploads everything in it, however large (the services' own limits apply: a Google Photos album holds up to 20,000 items; Pixel's guard is 100,000 per paste), with a live count while a large album is read: Google Photos shared albums and links, iCloud Shared Albums (`icloud.com/sharedalbum/…` and the newer `photos.icloud.com/shared/album/…`, which keeps the originals), and iCloud Links ("Copy iCloud Link", which keep the originals and Live Photos). The older iCloud Shared Albums only keep smaller copies (photos up to about 2048 pixels, videos at 720p), and Pixel says so before it starts. Dropbox and Google Drive file links are turned into direct downloads; web pages and folder links are refused with a clear reason, and one bad link does not stop the rest. |
| Network servers (NAS) | Uploads > Network servers | Save SMB servers (Windows and Mac file sharing, Synology, QNAP, TrueNAS and most NAS, and servers that speak only SMB1 such as an AirPort Time Capsule, which has no WebDAV) and WebDAV servers (Nextcloud, NAS WebDAV), browse their folders with photo and video thumbnails (read from the few parts of each file they need, not the whole file), and upload selected files (Select all / Deselect all), a folder, or a folder with all its subfolders. Passwords are kept in the iPhone's keychain. A self-signed HTTPS certificate can be trusted once by its fingerprint. Each file is downloaded, then queued like a file from Files; Pixel checks there is room for both copies first. For a server at home, allow Local Network for LiveContainer in iOS Settings > Privacy & Security > Local Network. SMB2 and SMB3 use [go-smb2](https://github.com/hirochachacha/go-smb2) (BSD-2-Clause); SMB1 servers get a small built-in client that signs in with NTLMv2 or NTLMv1 and never sends a plain-text password. |
| Resume a stopped upload | Uploads > Resume upload | An upload from a network server, links or Files is saved when it starts. If the app closes, iOS stops it in the background, the connection drops or you tap Stop preparing, **Resume upload** shows what is left (for example "NAS · /DCIM · 780 of 1600 left") and continues from there; an upload iOS stopped in the background continues by itself when the app is back. Files from an external drive are reopened from Files' saved access; if Files can no longer open them, choose the same folder again (uploaded files are skipped). **Discard** forgets the stopped upload, and so does Clear all tasks. |
| Already uploaded files are skipped | Uploads > Network servers, Choose from Files | Pixel remembers each uploaded file by name, size and date, also after Clear completed history. A server folder shows "1600 photos and videos · 821 uploaded · 3 in the queue" and marks each file Uploaded, In the queue or Failed; **Upload the N not yet uploaded** and "Upload this folder and its subfolders…" leave out what Pixel already has, and every server or Files upload skips files already uploaded or queued before downloading them ("Already uploaded or in the queue: 821"). Failed files are uploaded again. The queue's content check still catches the same file under another name. Files Pixel has no record of, for example ones uploaded before this version or before clearing the history, can be checked with **Check with Google…** (folder Upload menu, or before uploading a folder with its subfolders): each file is read from the server, three at a time, and looked up in Google Photos by its exact contents; nothing is uploaded, and files found count as uploaded from then on. |
| Faster uploads from servers | Uploads > Network servers | Server files download three at a time, each over its own connection, while the one before is being queued (within 1 GB and the free space for downloads). Each file is still downloaded whole and checked against its size; nothing is recompressed. A dropped connection is tried again after 5 and 10 seconds before the upload stops. |
| Choose photos and videos without a limit | Uploads > Choose photos and videos | Pixel's own library grid replaces the iOS picker (100 items per selection): newest first, tap to select, touch and hold to select everything between that item and the last one tapped, **Select all**, **Select not backed up** and **Deselect all**. Each item shows whether Pixel uploaded it, Check with Google found it, it is waiting in the queue or its upload failed. **Check with Google…** looks up the selected items that have no proven copy; **Upload N selected** queues them through the same batch import as an album, and offers to leave out the ones already uploaded, in Google Photos or in the queue. |
| Check with Google for Files | Uploads > Choose from Files | After choosing files or folders, Pixel says how many are already uploaded or queued (they are left out) and offers **Check with Google…** for the ones it has no record of: each file is read on the iPhone and looked up in Google Photos by its exact contents, three at a time; nothing is uploaded, and files found count as uploaded from then on. The check can be stopped; the upload question then comes back with what is left. |
| Clear failed uploads / Clear all tasks | Settings > Queue management | **Clear failed uploads** removes failed uploads and their prepared copies. **Clear all tasks** stops running uploads and a running import, then removes every task (queued, failed, completed and imports in progress) with its prepared copies. Both ask first; items already in Google Photos stay there, and the upload history Library tools use is kept. Ported from [tqmane/gunshot#79](https://github.com/tqmane/gunshot/pull/79) by seiry. |
| Keep the screen awake during uploads, Auto-dim screen | Settings > Google Photos integration | While Google Photos is in the foreground and uploads or an import run, the screen does not auto-lock; it is handed back when the work ends, the network drops, the sign-in is lost or the app leaves the foreground (a value Google Photos set itself, for example during video playback, is left alone). **Auto-dim screen** (off by default) lowers the brightness and covers the screen with black after 30 seconds without touches; a tap wakes it to the brightness you had. Library checks share the same keep-awake, so neither turns the screen lock back on under the other. Ported from [tqmane/gunshot#80](https://github.com/tqmane/gunshot/pull/80) by seiry. |
| Developer link | Settings > Developer | GitHub [@caliboycoder](https://github.com/caliboycoder). |
| Unlimited storage card | Settings > Appearance > Show unlimited storage | Photos 8.3.0 hid the profile-menu storage card for accounts without quota data, and OneGoogle's Google One card source dropped Photos' own storage card. With the setting on, the card is shown and labelled "Unlimited storage" (display only; Google One offer cards in the menu are hidden while it is on). |

### Bug fixes

| Fix | Upstream issue |
| :--- | :--- |
| A new import of an item whose earlier upload failed retries the failed job (keeping its copied files and any part already saved) instead of being rejected as a duplicate. A job whose last commit has an unknown outcome is not resent automatically, to avoid a duplicate in Google Photos; use Retry in Pixel. | [#73](https://github.com/tqmane/gunshot/issues/73) |
| Retrying a RAW+JPEG upload skips the part that was already saved; if the app closed after both parts were saved, the job is completed instead of reported as an unknown outcome. | [#74](https://github.com/tqmane/gunshot/issues/74) |
| A failed config load closes the upload engine instead of leaking it. | [#75](https://github.com/tqmane/gunshot/issues/75) |
| Initializer hooks keep correct ownership, paging stops on a bad cursor, exports time out after 15 minutes, and the embedded service retries its start-up. | [#77](https://github.com/tqmane/gunshot/issues/77) |
| Leaving the app or a network drop no longer restarts a running upload from zero at once: it continues for 20 seconds and then pauses without using a retry. Wi-Fi only still applies immediately. | — |
| Photos uploaded with Pixel showed as "No Pixel upload" again once their jobs left the upload history (for example after Clear completed history), or when a re-import matched an earlier upload without a photo link. Uploads are now remembered separately from the history. | — |
| Long text at the top and bottom of Not backed up, Free up space, Duplicate photos and Problems was cut off; it now wraps. | — |
| A batch that the queue refused stopped with only "check the connection, free space and queue". Pixel now checks free space before copying each file, says plainly when the iPhone is full, and shows a short code for other refusals; macOS "._" helper files from external drives are skipped. | — |
| One empty (0 KB) video stopped a whole Files batch with "Code: 3/invalid request". Empty files are now skipped and counted ("Skipped 1 empty (0 KB) files"), and any single item the queue refuses fails on its own while the rest of the batch keeps going. | — |
| Large libraries: with thousands of jobs in the history, uploads slowed down until Clear completed history, because the status row and Problems re-read the whole history every 2-3 seconds. They now read a summary and the newest 100 jobs; up to 8 uploads can run at once (was 4). | — |
| Large libraries: "Upload all" copied every original into the queue far faster than uploads finished, which could fill the iPhone's storage; it now prepares more only while fewer than 40 items (1 GB) are waiting. Check with Google redraws at most twice a second and no longer restarts every thumbnail on each item. | — |
| Automatic backups failed with "items can't be backed up": the routing account and Google's sign-in email were compared as exact text, so a difference in capital letters refused every backup. They are now compared ignoring case, and diagnostics record which account check failed. | — |
| ProRAW photos and some edited or imported photos stayed in Google Photos' "items to back up" after Pixel uploaded them: Google Photos recognises a photo by PhotoKit's current rendered image, not the stored file. Pixel now uploads the rendered image with the DNG (ProRAW), or the rendering instead of the stored file when they differ; items uploaded earlier are re-exported once and only the missing bytes are sent. Check with Google also checks the rendered image. Ported from [tanvirbinzahid/gunshot_ios_](https://github.com/tanvirbinzahid/gunshot_ios_). | — |
| Automatic backup rescans of an item Google Photos does not recognise exported and re-uploaded it each time. Each finished upload is now remembered per photo version, so rescans reuse it (an edit makes a new version). Diagnostics count which bytes Google Photos fingerprints (counts only). Ported from tanvirbinzahid/gunshot_ios_. | — |
| Locked Folder items failed with a generic error, and one in a manual selection failed the whole selection. They now stay private with the reason "Locked Folder items stay private and are not uploaded by Pixel", and the rest of the selection is uploaded. Ported from tanvirbinzahid/gunshot_ios_. | — |
| Large iCloud libraries (iPhone Storage optimized): a stalled iCloud download held each item for up to 15 minutes, and a failed one just counted as "could not be read". Pixel now shows "Downloading from iCloud… 42%", gives up on a download whose progress stops for 3 minutes, tries every failed iCloud item once more at the end of the batch, and names the iCloud failures that remain. | — |
| Check for updates shows "Up to date" and errors as pop-ups (they were shown in the status line, which the next refresh replaced). | — |
| Test builds pinned to a test release did not see the main release after a merge; they now take the newer of the two. | — |
| The first test build crashed while LiveContainer loaded the tweak (an Objective-C `+load` method). Fixed, and CI now rejects any `+load` in the dylib. | — |

---

## 📱 Screenshots

<p>
  <img src="docs/images/unlimited-storage.png" width="240" alt="Unlimited storage card in Google Photos profile menu">
  <img src="docs/images/profile-menu.png" width="240" alt="Pixel settings entry in profile menu">
</p>
<p>
  <img src="docs/images/upload-settings.png" width="240" alt="Upload settings showing signed-in account and quality profiles">
  <img src="docs/images/backup-routing.png" width="240" alt="Native backup routing settings">
  <img src="docs/images/appearance-settings.png" width="240" alt="Appearance settings for language and unlimited badge">
</p>

---

## 📦 Packages & Environments

| Environment | Package | Execution Behavior |
| :--- | :--- | :--- |
| **Sideload / TrollStore / LiveContainer** | `gotohp-tweak-jailed.deb`<br>`GunshotJailed.dylib` | Runs embedded inside the Google Photos app. Active when the app is in the foreground. |
> [!TIP]
> This fork publishes `GunshotJailed.dylib` in its [Releases](https://github.com/caliboycoder/revanced-photos-ios/releases) ([GitHub Actions](https://github.com/caliboycoder/revanced-photos-ios/actions) builds). The `gotohp-tweak-jailed.deb` package used in the Sideloadly and TrollStore steps is published by [upstream](https://github.com/tqmane/gunshot/releases).

---

## 🚀 Installation

### Sideloading / TrollStore / LiveContainer (Non-Jailbroken)
See the full [Jailed Installation Guide](docs/jailed.md) for detailed walkthroughs.

- **Using Sideloadly**:
  1. Open your decrypted Google Photos IPA in Sideloadly.
  2. Under **Advanced Options → Inject dylibs/frameworks**, add `gotohp-tweak-jailed.deb`.
     *Note: The deb bundles `CydiaSubstrate.framework`; keep Sideloadly's separate **Cydia Substrate** option unchecked to avoid duplicate injection. Leave **Substitute** and **Sideload Spoofer** disabled for normal use.*
  3. Start the installation to your device.
- **Using TrollStore or Manual Injection**:
  - Inject `gotohp-tweak-jailed.deb` into your decrypted IPA (using tools like Azule or Sideloadly Export) and install via TrollStore.
- **Using LiveContainer** (what this fork is tested with):
  1. Download `GunshotJailed.dylib` from the [latest release](https://github.com/caliboycoder/revanced-photos-ios/releases/latest).
  2. Put it in the LiveContainer Tweaks folder used by Google Photos (keep the name `GunshotJailed.dylib`), with no other Gunshot dylib enabled.
  3. Open Google Photos from LiveContainer. Later versions install from **Pixel settings > Updates > Check for updates**; close and reopen the app to apply.
  - Photo access is granted to LiveContainer itself (iOS Settings > LiveContainer > Photos).

> [!IMPORTANT]
> **Inject and enable Gunshot BEFORE signing into your Google account.**
> GunshotJailed includes automatic SSO identifier and Keychain corrections to prevent sideload sign-in issues.
> If you encounter sign-in issues on specific older configurations, see the [legacy login workaround in the Jailed guide](docs/jailed.md#issue-68-legacy-login-workaround).

---

## 📖 How to Use

1. **Launch Google Photos and Sign In**
   - Pixel automatically connects to your active Google account in the background. No manual token setup needed.
2. **Review Upload Settings**
   - Tap your **Profile icon → Pixel settings**.
   - Choose your desired upload quality (Original / Storage Saver / Account Storage).
3. **Upload Photos & Videos**
   - **Automatic Native Backup**:
     - Turn on **Route manual and automatic backups through Pixel** in settings (ensure Google Photos' built-in backup is also enabled).
     - Photos will automatically route through Pixel's Pixel-spoofed queue. See [Native Backup Routing](docs/native-routing.md).
   - **Manual Upload**:
     - Tap **Uploads → Choose photos and videos** and select any number of items (Select all, Select not backed up, or touch and hold for a range).
     - Or choose **Choose album** to queue entire albums at once (see [Bulk Import Guide](docs/bulk-import.md)).

> [!NOTE]
> Uploading occurs while Google Photos is active in the foreground. Keep the app open while uploading. While uploads or an import run in the foreground, the screen does not auto-lock; turn on **Auto-dim screen** under **Google Photos integration** to darken it after 30 seconds without touches (tap anywhere to wake).

---

## ⚙️ Quality Profiles

| Setting | Spoofed Device | Upload Policy |
| :--- | :--- | :--- |
| **Original** | Pixel XL (Pixel 1) | Original quality with zero Google account quota usage. |
| **Storage Saver** | Pixel 2 | High quality compressed by Google with zero quota usage. |
| **Account Storage** | Pixel 8 | Original quality consuming standard Google account quota. |

---

## 📚 Documentation

- [Documentation Portal](docs/README.md)
- [Jailed / Sideloading Guide](docs/jailed.md)
- [Native Backup Routing Guide](docs/native-routing.md)
- [Bulk Import & Troubleshooting](docs/bulk-import.md)
- [Development, Building & Testing](docs/development.md)
- [Architecture & Design Details](docs/architecture.md)
- [Device Validation Checklist](docs/device-validation.md)
- [Localization Guide](docs/localization.md)
- [Google Photos Analysis Index](docs/analysis/index.md)

---

## 💬 Community

Report problems with this fork on [GitHub Issues](https://github.com/caliboycoder/revanced-photos-ios/issues).

---

## ⚠️ Disclaimer

This is an unofficial open-source project and is not affiliated with, authorized, or endorsed by Google LLC or Apple Inc. Provided **"as is", without warranty of any kind**. Google may change policies or backend APIs at any time, which could impact quota calculation or account standing. Always keep an independent backup of your original media. Google Photos binaries, signing certificates, and proprietary credentials are not distributed in this repository.

---

## 📄 License

- **Gunshot**: [GNU General Public License v3.0 or later](LICENSE) (C) 2026 tqmane; changes in this fork (C) 2026 caliboycoder, under the same license
- **Bundled gotohp Core**: [MIT License](GotohpCore/upstream/LICENSE) (C) 2024 xob0t
- Other third-party dependencies retain their respective licenses (see `ThirdPartyNotices.txt` in release archives).
