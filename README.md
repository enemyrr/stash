# Stash

Stash mounts an S3-compatible bucket as a drive in Finder. Each drive is an FSKit volume in `/Volumes` that you can eject like any other disk. Stash is local-first, so Finder keeps working when the network drops.

Encryption is optional and compatible with rclone crypt, so plain rclone can still read an encrypted bucket. Stash is native Swift, with no FUSE and no kernel extension.

## Requirements

- macOS 27 or later. Stash mounts drives with `FSClient.mountSingleVolume`, which macOS 27 introduced.
- Xcode 27 or later.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen), to generate the Xcode project from `app/project.yml`.
- An Apple Developer team. FSKit modules, app groups, and shared Keychain groups need a signed build.

## Build and install

1. Copy the signing settings:

	```sh
	cp app/local.example.xcconfig app/local.xcconfig
	```

2. In `app/local.xcconfig`, set `DEVELOPMENT_TEAM` to your team ID and `STASH_BUNDLE_ID` to a bundle ID you own, such as `com.yourname.stash`. The FSKit module, the app group, and the Keychain access group derive their identifiers from these two values.
3. Generate the project:

	```sh
	cd app
	xcodegen generate
	```

4. Open `app/StashFS.xcodeproj`, then build and run the `StashFS` scheme. The app is named `Stash`.
5. Open **System Settings > General > Login Items & Extensions > File System Extensions**, then turn on **Stash**.
6. To use **Keep on This Mac**, turn on the Finder extension. System Settings doesn't list it, so run `pluginkit -e use -i <bundle ID>.findersync` with your `STASH_BUNDLE_ID`.

For a Developer ID build, archive the `StashFS` scheme and export it with `app/scripts/export-options.plist`.

To redraw the app icon, run `swift scripts/make-icons.swift` from `app/`.

## Add a drive

Open Stash and click **Add Drive…**. Enter the endpoint URL, the bucket, and the access keys. To encrypt files, turn on **Encrypt files** and enter a password. Stash checks the keys against the bucket, saves them in the Keychain, and mounts the drive in `/Volumes`.

To import an existing rclone crypt remote, run the app binary with `--import-rclone`:

```sh
/Applications/Stash.app/Contents/MacOS/Stash --import-rclone ~/.config/rclone/rclone.conf secret "My Drive"
```

The arguments are the path to `rclone.conf`, the name of the remote, and the name of the drive. The remote must be a crypt remote that points at the root of an S3 bucket. If a drive with that name exists, Stash updates it. The import prints no secrets. Stash mounts the drive the next time it starts.

## Use the menu bar

Stash runs in the menu bar and opens at login. The icon shows a folder with a minus badge when a drive is not mounted. The menu mounts, ejects, and opens each drive. **Settings…** opens the drive list.

Next to each drive's name, the menu shows **Uploading 3 files** while files wait to upload, and **Up to date** when none do. A drive that is not mounted shows **Not mounted · 3 files waiting** until it uploads them. The count includes files only. Moves, deletes, and new folders are not counted.

When a change keeps failing, the menu shows which file and why, such as **Can’t upload “report.pdf”. The server refused access.** Stash keeps trying at least once a minute. Other files keep syncing, except changes to the same file or folder.

If a drive unmounts without an eject, Stash mounts it again after 2 seconds, 10 seconds, 1 minute, and then every 5 minutes. A drive that you eject in Stash, in Finder, or with `diskutil` stays ejected until you click **Mount** or Stash starts again.

## Keep files on this Mac

Stash downloads a file when you open it, and removes downloaded files that you haven't used recently when the cache is full. To keep a file or a folder downloaded, Control-click it in Finder and choose **Keep on This Mac**. Choose it again to let Stash remove the downloaded copy when the cache is full.

Stash downloads everything in a kept folder, including subfolders and files that are added later, while it fits in the drive's cache. Files that wait to upload always get space first, and Stash downloads kept files again once there is room. If a kept item is too big for the cache, Stash shows an error and doesn't keep it.

## How it works

The app stores drive settings in its app group container and the keys in a shared Keychain group. The FSKit module serves each drive from local state and syncs with the bucket in the background:

- `LocalStore` keeps the file tree in SQLite, caches file content in blocks, and queues uploads, moves, and deletes. Eviction skips downloaded kept items, unless new writes need the space.
- `SyncEngine` lists directories, drains the queue, and fetches file content on demand. Finder waits a bounded time for the network, then gets an error or the cached state. Kept folders are listed and downloaded in the background, and again every 5 minutes.
- `S3Client` talks to the bucket with AWS Signature Version 4. Every request has a timeout.
- `RcloneCrypt` is a Swift implementation of the rclone crypt format, for both file content and names.

The Finder extension in `finder-sync/` sets the `se.ribban.stash.keep` extended attribute on the item, and the FSKit module stores it as a flag in `LocalStore`. The menu bar reads the number of waiting uploads from each drive's store, read-only.

When a file changed both locally and in the bucket, the local version keeps its name. The bucket version is saved next to it as `name (conflict YYYY-MM-DD).ext`. The same happens when an upload or a move finds a different file already at its destination.

The Swift package in `core/` holds these four modules. The `app/` folder holds the host app, the FSKit module in `extension/`, the Finder extension in `finder-sync/`, and the shared code in `shared/`.

## Run the tests

```sh
cd core
swift test
```

Integration tests skip unless you set these environment variables:

| Variable | Used by |
| --- | --- |
| `STASH_TEST_S3_ENDPOINT`, `STASH_TEST_S3_BUCKET`, `STASH_TEST_S3_ACCESS_KEY`, `STASH_TEST_S3_SECRET_KEY`, `STASH_TEST_S3_REGION` (default `us-east-1`) | S3 tests against a real bucket. They write only under `_stash-core-test/`. |
| `STASH_TEST_RCLONE` | Path to rclone for the cross-check tests. Without it, the tests use `rclone` from `PATH`. |
| `STASH_TEST_RCLONE_CONFIG`, `STASH_TEST_RCLONE_CRYPT_REMOTE` | A read-only check that decrypts the top-level names of a real crypt remote and compares them with rclone's listing. |

## Limitations

- Some providers ignore conditional headers on `CompleteMultipartUpload` and `CopyObject`. Hetzner Object Storage is one of them. Stash checks large uploads with `HEAD` first, but two writers can still overwrite each other in a short window.
- Finder doesn't refresh when the bucket changes. Stash lists an open directory again when its listing is older than 15 seconds, so remote changes show up after a short delay.
- Files moved to the Trash move to `.Trashes` in the bucket. Empty the Trash to delete them from the bucket.
- After a rebuild, macOS can keep running the old FSKit module. If a mount fails, quit Stash, then turn **Stash** off and on again in **File System Extensions**.

## License

MIT. See [LICENSE](LICENSE).
