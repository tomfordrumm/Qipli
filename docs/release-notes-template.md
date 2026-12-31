## Requirements

- macOS 14 or newer
- Accessibility permission for global shortcuts and paste commands

## Install

Download `Qipli.dmg`, open it, drag `Qipli.app` to Applications, eject the disk
image, and launch Qipli. The versioned DMG and matching `.sha256` file are also
available for checksum verification. The DMG and app are signed with Developer ID
and notarized by Apple; the ZIP remains the immutable Sparkle update artifact.

## Using Qipli

Onboarding explains the local clipboard history and can be skipped or reopened
from Settings. Settings contains Accessibility status, configurable Qipli
shortcuts, a shared screen-edge setting for History and Paste Stack, an opt-in
Launch at Login control, manual update checks, and an off-by-default periodic
update check.

## Privacy

Qipli keeps 30 days of clipboard history on the current Mac. Favorites remain until
you remove them. History includes copied
text, standard RTF/HTML formatting, URLs, filenames, file references, and managed
images. It has no account, telemetry, cloud sync, or automatic secret filtering. Copied passwords or API
keys can enter local history. Qipli uses the network only for a manual update
check or periodic update checks after explicit opt-in; update requests do not
include clipboard, URLs, filenames, paths, images, History, search, or preview
values. Optional local diagnostics are off by default; when enabled they record
correction stages and the target application's bundle identifier on this Mac,
never clipboard content, and are never uploaded.

Source code and license: https://github.com/tomfordrumm/Qipli

## Changes

- Drag cards to reorder Paste Stack before the first paste. The arrow buttons and VoiceOver actions follow the direction of the panel on each screen edge.
- Clear All now accounts for copies still being read or saved, so older items stay cleared. Rapid copies are less likely to appear twice.
- History keeps older favorites accessible when a full page expires. Removing a favorite that is already past the 30-day limit hides it immediately.
- History refreshes file details after a paste attempt. Damaged entries can no longer silently paste only part of a mixed image and file selection or use another entry’s formatted text.
- After a Finder move, a new copy or the end of the brief confirmation restores ordinary Command-V. Cutting text in another app while Paste Stack is active no longer triggers a Finder warning.
- Layout correction picks up shortcut changes immediately and handles Backspace after a typing pause. When an editor reports the selected range, Qipli checks that it has stayed in place before replacing the text.
- Fixed keyboard handling in History so a shortcut handled by the panel does not also reach the focused control.

Existing History, favorites, shortcuts, and preferences are retained. The database schema and permission requirements are unchanged. Layout correction remains disabled in standalone terminal apps. Qipli cannot identify terminals embedded in code editors.
