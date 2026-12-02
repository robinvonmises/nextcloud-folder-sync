# Nextcloud Folder Sync

A tiny macOS menu bar app that keeps **selected local folders** in two-way sync with folders in your **Nextcloud** – fully local copies, near real-time, side by side with the official Nextcloud client's File Provider ("Locations" in Finder).

**Why?** Since the Nextcloud desktop client switched to the macOS File Provider, you can no longer use classic sync folders at the same time. If you want on-demand files for most of your cloud *and* e.g. your Desktop always mirrored as a real folder, this app fills that gap.

> The user interface is German.

## Features

- Pick any number of folder pairs: local folder ↔ folder in Nextcloud
- Local changes are uploaded a few seconds after they happen (FSEvents)
- Server changes are picked up within ~1 minute (cheap ETag check per folder, full run every 15 min as a safety net)
- Conflicts: the newer file wins, the other one is kept as `name.conflict1.ext` – nothing is lost
- Safety stop if an unusually large share of files would be deleted
- App password stored in the macOS keychain
- Starts at login, lives in the menu bar
- [rclone](https://rclone.org) (`bisync`) is bundled – no Homebrew, no Terminal

## Install

1. Download `NextcloudFolderSync.dmg` from the [latest release](../../releases/tag/latest).
2. Open it and drag **Nextcloud Folder Sync** to **Applications**.
3. The app is not notarized by Apple. On first launch macOS will block it:
   open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
4. Enter your server URL, user name and an **app password**
   (Nextcloud web → Personal settings → Security → *Create new app password*).
5. Add folders. The first run merges both sides without deleting anything.

macOS will ask once for access to Desktop/Documents/Downloads if you pick folders there.

## Notes

- Don't pick a folder inside `~/Library/CloudStorage` (the File Provider area) or a symlink – the app refuses both.
- Logs: `~/Library/Logs/NextcloudFolderSync/` (button in settings).
- Removing a folder pair only stops syncing; files stay on both sides.
- Each new build has a new ad-hoc signature, so macOS may ask again for folder and keychain access after an update.

## Build

Requires macOS 13+ and Xcode command line tools:

```bash
scripts/build.sh
open dist/NextcloudFolderSync.dmg
```

Every push to `main` is built by GitHub Actions and published as the `latest` release.

## License

MIT for this app. The bundled rclone binary is MIT-licensed as well ([rclone/rclone](https://github.com/rclone/rclone)).
