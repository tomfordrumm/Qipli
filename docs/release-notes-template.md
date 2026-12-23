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

- Keyboard layout correction now switches the layout even if you keep typing, click, or press Shift right after the text is corrected. Previously the text could change while the layout stayed the same, most often in Chrome and Slack. The switch is also faster when an app reports the caret one position away from where Qipli expects it.
- Backspace no longer makes Qipli forget the word you are typing. Remove a typo or a trailing space and correct the rest of the word as usual.
- The left Option trigger works when you press it before fully releasing the last letter, which is common in fast typing.
- The first word typed after opening Raycast or another panel with Option-Space can now be corrected.
- Layout correction is turned off in terminal apps such as Terminal, iTerm2, Ghostty and Warp, where it could type stray characters into the command line instead of replacing the word. Qipli now shows a message and leaves the command line alone. Terminals embedded in code editors are not detected.
- Opt-in local correction diagnostics now also record why an Option press did not trigger a correction (the kind of event only). Diagnostics remain off by default and local-only, and never record clipboard content, keys, or text.

Existing History, favorites, shortcuts, and preferences are retained. This release does not change the database schema or permission requirements.
