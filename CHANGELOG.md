# Changelog

All notable changes to **MeuralSync** are documented in this file.

## Unreleased

- Added **One Best Shot per Moment** (**Settings → Instances → Photos → Similar Photos**). When several similar photos were taken moments apart, MeuralSync syncs only the best one, preferring favorites, then clear faces and image quality. Photos are compared on your Mac with Apple's Vision framework.
- This setting is on by default. While it’s on, a gallery has fewer photos instead of repeats when there aren’t enough different moments to reach **Photo Count**. Turn it off to restore the previous behavior.

## v1.0.35

- Rebuilt MeuralSync with Xcode 27. This release includes the same photo exclusion, search, and gallery features as v1.0.34 and still supports macOS 14 or later.

## v1.0.34

- Exclude individual photos from future syncs for each instance, including On This Day picks. Open **Settings → Instances → Photos** to browse matching photos or review saved exclusions with **Show Excluded**.
- Preview photos at full size and compare them with the arrow keys. Sort by date, curation score, favorites, named people, or resolution. Search by person, album, date, or time, and use **Place** to find photos near a town or landmark with Apple Maps.
- Exclude photos directly from **Galleries** and remove them from the current account album. For paired photos, MeuralSync keeps the other photo as a standalone image before removing the pair. Apple Photos originals and other albums stay untouched.
- New uploads remember their Apple Photos sources locally. If an older upload can’t be matched, choose its original in the preview.

## v1.0.32

- Added the `com.apple.security.personal-information.photos-library` Hardened Runtime entitlement so signed & notarized releases properly prompt for and retain macOS Photos Library access.
- Added a guided **Permissions Setup** window (with live status auto-refresh, one-click **Reset & Prompt Again** for stale Photos permissions, and a draggable `MeuralSync.app` card + **Reveal App in Finder** helper for Full Disk Access).
- Consolidated and fixed text truncation on menu bar permission banners.

## v1.0.31

- Releases are now signed with an Apple **Developer ID Application** certificate (Hardened Runtime + secure timestamp) and **notarized & stapled** by Apple, eliminating Gatekeeper quarantine warnings on fresh installs and allowing macOS Photos & Keychain permissions to persist across future updates.

## v1.0.30

- Removed the requirement to pick a Meural frame before syncing — instances with **Target Meural Frame** set to **None (Gallery Only)** now sync directly to your Meural gallery without blocking, and a target frame is only required when pushing/showing a gallery on a frame.

## v1.0.29

- Upgraded **Sync Logs** with colorized severity icons, soft row tints & leading accent bars for errors/warnings/successes (adaptive in both macOS Light & Dark Mode), and color-coded per-instance capsules.
- Added a native window toolbar with live search, **All / Warnings & Errors / Errors** severity filter, **Instance** dropdown, **Export ▾** menu (Copy Selected/Visible/All & Export `.log`), and **Clear** confirmation.
- Persisted up to 2,000 log entries across restarts (`logs.ndjson`), grouped into **Today / Yesterday / Date** sections, with per-row context menus (**Show Only Instance**, **Show This Sync Run**) and smart **Follow** auto-pause with a **↓ N new** resume pill.

## v1.0.28

- Changed the per-instance sync button in the menu bar to a Play (`▶`) button, and replaced it with a compact split **Retry ▾** button (with **Run Full Sync** and **Dismiss Failed Push** in the menu) whenever a frame push fails, keeping every card a clean 2 lines.
- Added a header **Update Available** pill (`↓ vX.Y.Z`) in the menu bar popover powered by Sparkle gentle update reminders whenever a newer release is detected.

## v1.0.27

- Automatically recovers from `"Your Canvas is out of space"` errors during sync, menu bar **Retry**, and **Send to Frame** by removing older MeuralSync-owned galleries from the Canvas (preserving user-created galleries) and retrying the push.
- Added a **Remove from Frame** button in **Meural Galleries** (toolbar & sidebar context menu) so you can free space on a Canvas without deleting the album from your Meural account.

## v1.0.26

- Redesigned **Instance Settings** with a pinned header (name, enabled toggle, next-sync summary, and clickable validation strip) plus three focused sub-tabs: **Frame & Gallery**, **Photos**, and **Schedule**.
- Collapsed saved **Meural Account** credentials into a single status row with an **Edit…** sheet, and tucked **Min Curation Score** and **On This Day** into a collapsible **Fine-Tuning** row with live summary values.
- Replaced comma-separated **Include / Exclude People** text fields with removable **People chips**, a searchable **+ Add** popover, conflict prevention between Include and Exclude, warning styling for unrecognized names, and an inline Full Disk Access hint when needed.

## v1.0.25

- Unified **Daily** and **Once a Day (Retry Until Synced)** into a single **Daily** schedule frequency with a 3-way **Timing** control (**Anytime** | **At Time** | **Window**), inline **Allowed Hours** range with an automatic `next day` badge for overnight windows, and automatic smart retries (`5 min → 15 min → hourly`) until a sync succeeds or the window closes.
- Seamlessly migrates any previously saved `once_per_day` schedules on load.

## v1.0.24

- Redesigned the menu bar popover with per-instance status cards showing live sync progress, last-synced time & photo count, per-frame **Sync / Cancel** buttons, inline **Retry** for failed frame pushes, and **Fix** buttons that jump straight to incomplete settings.
- Made instances run independently and concurrently (only guarding against two instances simultaneously updating the exact same Meural gallery).
- Moved sync schedules to be **per-instance** in the Instances tab (automatically migrating any existing global schedule) with independent per-instance retry backoff and persisted sync history.
- Added unified instance validation across the sidebar, editor banner, menu bar, and menu bar icon badge; new instances start disabled until configured.

## v1.0.23

- Required an explicit **Frame Orientation** (**Portrait** or **Landscape**) when no Meural frame is selected for an instance, hiding **Auto (from Meural)** in Settings and validating before sync.

## v1.0.22

- Added a **Once a Day (Retry Until Synced)** schedule frequency, ported from the osxphotos2meural launchd job: syncs at the first chance each day and retries every hour until a sync succeeds, with no retry cap. Any successful sync (manual or scheduled) counts toward the day.
- Added **Allowed From / Allowed Until** times for this frequency to limit when syncing may run. Equal times allow the whole day, and an end earlier than the start wraps past midnight (for example, 22:00–06:00).
- Added **Gallery Mode** per instance: choose between **Create & Delete Gallery** (rolling galleries) or **Update Existing Gallery** (replaces photos in a chosen Meural gallery without deleting it).
- Added **Photo Selection Mode** per instance: choose between **People** filtering or syncing directly from an Apple Photos **Album**.
- Made saved Keychain passwords unmistakable in Settings with a green **Saved** badge and clear prompt, and right-aligned all instance setting values.

## v1.0.21

- Hid the **On Frame / All** filter and skipped frame-specific badges (`Showing`, detected orientation) in **Meural Galleries** when the selected instance has no Meural frame linked, showing all account albums directly.

## v1.0.20

- Added `CHANGELOG.md` and embedded Sparkle release notes so the macOS Software Update dialog displays what changed whenever an update is available.
- GitHub Releases now use the matching `CHANGELOG.md` section (with automatic git-commit fallback if an entry is omitted).

## v1.0.19

- Prevented toolbar button labels in **Meural Galleries** (`Send to Frame`, `Delete Album`, `Clean Up Unused`, `Refresh`) from truncating by adding `.fixedSize()` and an adaptive two-row fallback layout when the window is narrower.
- Widened the default **Meural Galleries** window size to `1020×640`.

## v1.0.18

- Disabled **Send to Frame** in the Galleries toolbar and sidebar context menu when no target Meural frame is selected for that instance.
- Clarified the Target Meural Frame picker in Settings with an explicit unselected option (`None (Select a Frame)`), reminder text, and automatic single-frame selection.

## v1.0.17

- Added a **Target Meural Frame** picker per instance in Settings (shown when **Push & Switch Devices** is enabled) so multi-frame accounts can target a specific frame.
- Scoped orientation auto-detection, sync pushes, retry pushes, and **Send to Frame** to the selected frame.

## v1.0.16

- Displayed the live unassigned photo count and total file size directly on the **Clean Up Unused** button (e.g., `Clean Up Unused (14 · 31.2 MB)`) and in its confirmation dialog.

## v1.0.15

- Added a **Clean Up Unused** button in the Galleries window to delete photos on the logged-in Meural account that do not belong to any album.

## v1.0.14

- Highlighted the album currently playing on the Meural frame with a green **Showing** badge and sorted it to the top of the sidebar.
- Added a **Delete Album & All Photos** option alongside **Delete Album (Keep Shared Photos)** in the delete confirmation dialog.

## v1.0.13

- Silently re-verified PhotoKit authorization on launch for previously authorized installs so Sparkle updates no longer flash a false "Grant Photos Access" banner.

## v1.0.12

- Hardened multi-instance sync so one failing instance does not abort remaining instances.
- Guarded orphan photo cleanup when any gallery omits `itemIds` metadata.
- Fixed EXIF `.leftMirrored` / `.rightMirrored` rotation clipping on non-square photos.

## v1.0.11

- Protected fallback galleries when a frame push fails and recorded uploaded item IDs immediately after creation.
- Made Keychain vault updates atomic and fail-closed on corrupt JSON.
- Serialized frame push retries against sync and gallery mutations.

## v1.0.10

- Fixed Swift 6.0/6.1 CI compatibility for the shared `CIContext`.

## v1.0.9

- Upgraded photo captions to a frosted Gaussian-blur glass pill with left-aligned two-row layout, park/ride icons, and configurable date format.

## v1.0.8

- Filtered the **Meural Galleries** sidebar to albums loaded on the frame by default (`On Frame` / `All` toggle).
- Added Portrait (`1080×1920`) and Landscape (`1920×1080`) frame orientation support with auto-detection and symmetric 2-up photo pairing.

## v1.0.7

- Persisted failed frame pushes across launches and added a one-click **Retry** banner in the menu bar popover.

## v1.0.6

- Added a **Follow** toggle to the Logs window and restricted the Dock icon to show only while an app window is open.

## v1.0.5

- Consolidated Keychain credentials across all instances into a single cached item with prompt-free existence checks and automatic legacy migration.

## v1.0.4

- Fixed a release `.app` bundle crash when locating SwiftPM resource bundles (`Captions.resourceBundle`).

## v1.0.3

- Updated the menu bar icon to match the custom portrait-frame app icon.

## v1.0.2

- Added custom macOS `AppIcon.icns` and vector source.

## v1.0.1

- Fixed code signing for the data-only SwiftPM resource bundle on macOS 15 CI runners.

## v1.0.0

- Initial public release of MeuralSync with PhotoKit sync, Meural Galleries browser, custom captions & icons, and Sparkle 2 auto-updates.
