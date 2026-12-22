# MeuralSync

A native macOS menu bar app (Swift + SwiftUI) that syncs curated photos from your macOS Photos library to Meural digital frames.

## Features

- **Native macOS Menu Bar App** (`MenuBarExtra`) with an animated sync status icon, live sync progress, log viewer, interactive Caption Preview, and built-in **Meural Galleries & Photos browser** (inspect albums/photos, send any album to your frame, or delete albums/photos safely)
- **Native PhotoKit Integration**:
  - Uses Apple's `PhotoKit` (`PHAsset`, `PHImageManager`) for library enumeration, screenshot/hidden/trashed filtering, curation scores, and automatic iCloud photo downloads — **no Full Disk Access required** for normal syncs
  - On-demand cached reverse geocoding (`CLGeocoder`) for selected photos
  - Optional read-only `Photos.sqlite` People enrichment when Full Disk Access is granted (needed if you use People filters or People names in captions)
- **Native Core Graphics & Core Text Image Pipeline**:
  - EXIF auto-orientation, portrait 1080×1920 fill, paired landscape 1080×1920 vertical stacking
  - Translucent caption overlays with configurable person & location aliases, first-name shortening, US location cleanup, and 38 original bundled vector park/attraction icons (`.svg` + `.png`, plus local override support in `~/Library/Application Support/MeuralSync/icons/`)
- **Native Meural API & AWS Cognito Client** (`URLSession` + `async/await`):
  - Direct AWS Cognito `USER_PASSWORD_AUTH` with transient retries and automatic 401 token refresh
  - Safe ownership-tracked gallery & orphan cleanup that protects user-owned albums and shared photos
  - macOS Keychain credential storage (`Security.framework`) keyed by stable instance UUID
- **Flexible Scheduling, Wake Catch-Up & Launch at Login** (`SMAppService`)
  - **Once a Day (Retry Until Synced)** mode: syncs at the first chance inside an optional allowed time window each day and retries hourly until it succeeds
- **Auto-Updates via Sparkle 2** (EdDSA-verified GitHub Releases + `appcast.xml`)

## Requirements

- macOS 14.0+ (Sonoma or newer, Apple Silicon)
- **Photos Library permission** (required for `PhotoKit`)
- **Full Disk Access** *(optional — only needed if you use People include/exclude filters or People names in captions)*

## Install (Recommended)

Download the latest signed & Apple-notarized release from [GitHub Releases](https://github.com/ablyler/MeuralSync/releases/latest) (includes automatic in-app updates via Sparkle 2):

1. Download `MeuralSync-vX.Y.Z.zip` from the [Latest Release](https://github.com/ablyler/MeuralSync/releases/latest) and unzip it.
2. Move `MeuralSync.app` into `/Applications` and open it.

Or install in one step from Terminal:

```bash
curl -fsSL "$(curl -fsSL https://api.github.com/repos/ablyler/MeuralSync/releases/latest | grep -o '"browser_download_url": *"[^"]*\.zip"' | cut -d'"' -f4)" -o /tmp/MeuralSync.zip \
  && rm -rf /Applications/MeuralSync.app \
  && ditto -x -k /tmp/MeuralSync.zip /Applications/ \
  && rm -f /tmp/MeuralSync.zip \
  && open /Applications/MeuralSync.app
```

Future updates install automatically in-app (**Menu Bar → Updates…** or **Settings → General → Check for Updates…**).

## Build from Source

Requires Xcode / Swift 6.0+.

```bash
# Run unit & Core Graphics integration tests
swift test

# Build release MeuralSync.app bundle
chmod +x scripts/build_app.sh
./scripts/build_app.sh

# Install to /Applications
pkill -x MeuralSync 2>/dev/null || true
rm -rf /Applications/MeuralSync.app
cp -R dist/MeuralSync.app /Applications/
open /Applications/MeuralSync.app
```

You can also open `Package.swift` directly in Xcode.

## First-Time Setup

1. Launch **MeuralSync** (appears in the menu bar).
2. Grant **Photos Library** access when prompted (or in **Settings → General**). If you want People filtering/captions, also grant optional **Full Disk Access**.
3. Open **Settings → Instances** and add an instance (or click **Import config.json…**), enter your Meural email/password (stored in macOS Keychain), and click **Test Connection**.
4. Optionally enable **Launch at Login** and **Scheduled Sync** in **Settings → General**.

### One best shot per moment

**Settings → Instances → Photos → Similar Photos → One Best Shot per Moment** is on by default. When similar-looking photos were taken within two minutes of each other, MeuralSync syncs only one. Favorites win. Otherwise it compares face quality (lighting, sharpness, and how many faces are visible) and overall image quality.

- Comparison runs on your Mac with Apple's Vision framework and never downloads extra photos from iCloud. Photos without a local preview are treated as their own moment.
- Photos of different named people in the same spot stay separate.
- If you exclude the chosen photo, the next best shot of that moment can appear in a later sync.
- If there aren't enough different moments to reach the photo count, the gallery has fewer photos. Turn the setting off to allow every match, with repeats when needed.

### Exclude photos

In **Settings → Instances**, select an instance and open **Photos → Excluded Photos**. Click **Choose Photos to Exclude…** to see all photos matching the current People or Album filters and minimum curation score, oldest first. **Sort** also offers newest first, high or low curation score, favorites first, most named people, and lowest resolution. Sorting affects only the picker and preview order. This list is shown before random sampling and On This Day selection. Click a thumbnail for an uncropped preview, then use the arrow keys to compare photos. Click **Exclude Photo** in the preview or use the circle on a thumbnail. Click **Done** in the picker to save.

Combine search terms such as `Alice Friday morning`, `2025-06-12 14:30`, or `June landscape`. Text search includes available People names and aliases, cached place names, and capture times in the Mac’s time zone. **Album** searches album names. **Filters** narrows results to favorites or a date and time range. **Place** searches Apple Maps for towns, landmarks and addresses as you type. Choose a radius and select a suggestion. MeuralSync compares the location to photo coordinates locally. Photos without GPS data are omitted while this filter is active. Click **Show Excluded** in Photos settings to open the **Excluded** tab directly and allow photos again, even after your filters change.

In **Galleries**, right-click a photo or open its preview and choose **Exclude & Remove from Album**. This removes the item from the current Meural album and skips the original in future syncs for this instance. Other albums and Apple Photos originals stay intact.

For a pair, choose **Exclude Top/Left Photo from Album** or **Exclude Bottom/Right Photo from Album**. MeuralSync adds the other photo as a standalone image before removing the pair. Its position in the album may change. If both photos are excluded, the whole pair is removed. For older uploads without a recognizable filename, use the preview to choose the original to exclude and the photo to keep.

If removal fails, the exclusion stays saved. Retry with **Remove from Album** or **Apply Exclusions to Pair**. Albums outside your Meural account only support future exclusions. Changing exclusions in Settings leaves existing albums unchanged, and allowing a photo again makes it eligible for future syncs without restoring it to an album.

Exclusions use local Apple Photos identifiers. If every match is excluded, the sync stops before changing the gallery.

### Optional `config.json` Aliases

You can customize person and location display names per instance in `~/Library/Application Support/MeuralSync/config.json`:

```json
"caption_person_aliases": {
  "Robert Smith": "Grandpa"
},
"caption_location_aliases": {
  "123 Main St, Anytown": "Home"
}
```

## Publishing Releases with Sparkle 2 Auto-Updates

1. Generate a Sparkle EdDSA keypair once (using Sparkle's `generate_keys` tool):
   - Add the **public** key as GitHub Actions secret `SPARKLE_PUBLIC_ED_KEY`.
   - Add the **private** key as GitHub Actions secret `SPARKLE_PRIVATE_ED_KEY`.
2. *(Recommended)* Configure Apple Developer ID signing & notarization so Photos/Keychain permissions persist across updates and Gatekeeper trusts downloads automatically:
   - `DEVELOPER_ID_CERT_P12_BASE64`: base64-encoded `.p12` export of your **Developer ID Application** certificate
   - `DEVELOPER_ID_CERT_PASSWORD`: password used when exporting the `.p12`
   - `APPLE_NOTARY_KEY_BASE64`: base64-encoded App Store Connect API `.p8` key
   - `APPLE_NOTARY_KEY_ID`: App Store Connect API Key ID
   - `APPLE_NOTARY_ISSUER_ID`: App Store Connect API Issuer ID
3. Push a version tag:
   ```bash
   git tag v1.0.0
   git push origin v1.0.0
   ```
   The [Release workflow](.github/workflows/release.yml) builds `MeuralSync.app`, signs & notarizes it (when secrets are set), generates `appcast.xml`, and publishes both to GitHub Releases.

## License

MIT — see [LICENSE](LICENSE).
