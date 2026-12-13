# Changelog

## 0.17.0 — 2026-12-13

Build 70.

### Added

- Files larger than 4 GB, on devices with Android's extended MTP operations.
- A free-space check before each upload.
- The Bin adds a `.nomedia` file so binned photos and videos stay out of Android
  galleries.
- Click the Name, Date or Size column header to sort the file list; click again
  to reverse it. Folders stay first.

### Changed

- Connecting no longer creates a Piko Bin. It is created by the first deletion,
  and uploads and moves no longer depend on it. Its item count appears shortly
  after connecting.
- Clicking a storage in the sidebar always goes to its top folder.
- Error and transfer messages are shorter and plainer, with a title saying what
  happened.
- Much less device traffic when connecting, deleting, and uploading to big folders.
- A renamed or updated device keeps its existing Bin.
- When a folder can't be uploaded or copied because its name is already in use,
  it counts as one skipped item instead of one per file inside it.
- The Bin's "already exists" message names the item in the way.

### Fixed

- Downloads keep the date reported by the device and get ordinary permissions.
- The Bin's item count no longer stays blank after a quick deletion, or on a
  second storage such as an SD card.
- Items with duplicate or invalid names no longer drop the connection.
- Unfinished files left by Quit Now or a crash are removed at the next launch.
- Thumbnails no longer disappear in large windows.
- "View error" shows the connection error.
- Empty files download without asking the device for zero bytes, which some
  phones mishandle.
- Faster menus for large selections, faster upload preparation on APFS, and
  folder upload errors that name the unsupported item.

## 0.16.0 — 2026-10-19

Build 69. Includes the GUI improvements prepared in 0.15.5 (build 68).

### Added

- Developer ID signing and Apple notarization support for distribution builds.

- Click the drive icon beside the folder path to return to the storage root.

### Changed

- The sidebar shows overall transfer progress weighted by file size, a processed
  file count, and cancellation controls. The main pane shows a compact current-file
  status instead of a second progress bar.
- Connection problems appear beside the Connect button with a Try Again action.
- Read-only storage uses a small lock icon to the left of the drive and path,
  with clearer unavailable-action tooltips and no unnecessary Bin warning.
- The browser background matches the file list in light and dark mode.
- Missing thumbnail previews retain their file icons without an extra pop-up.

For earlier releases, see the [published release history](https://github.com/morishuz/piko/releases).
