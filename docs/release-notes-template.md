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

- Keyboard layout correction now switches the layout only after the app shows the corrected text. Previously some apps (for example Codex and Claude) could ignore the paste while the layout still switched, leaving the word unchanged. If an app does not accept the corrected text, Qipli now leaves the text and layout unchanged and shows an error. The paste is sent like a regular keystroke.
- Layout correction works in panels that take keyboard focus without becoming the active app, such as Raycast and Spotlight.
- Correcting the last typed word is more reliable in editors such as Notion that select text slowly or report selection positions differently: Qipli now waits for the whole word to be selected and checks the copied text before replacing it.
- A selection that mixes both layouts, such as `hello руддщ`, is now converted word by word to the opposite layout instead of being refused. Pressing the trigger again restores the original text. This applies when exactly two keyboard layouts are enabled.
- Opt-in local correction diagnostics now also record whether the paste was confirmed and how the selection changed (positions and counts only). Diagnostics remain off by default and local-only, and never record clipboard content, keys, or text.

Existing History, favorites, shortcuts, and preferences are retained. This release does not change the database schema or permission requirements.
