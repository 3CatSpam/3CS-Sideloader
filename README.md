# 3CS Sideloader

Sideload IPAs onto your iPhone from the Mac menu bar, and re-sign them automatically every 1 to 7 days (6 by default). Free Apple ID, no jailbreak.

## Install

Needs macOS 14+, Xcode and an iPhone on iOS 17+.

1. Download `3CS-Sideloader.dmg` from the [latest release](https://github.com/3CatSpam/3CS-Sideloader/releases/latest).
2. Drag the app into Applications and open it.
3. macOS blocks it the first time because it is not notarized. Go to System Settings > Privacy & Security and click **Open Anyway**.

The setup wizard does the rest.

## Use

Click **Sideload IPA...** or double-click an `.ipa` file.

## Good to know

- A free Apple ID allows 3 sideloaded apps at once.
- Watch apps are always removed. Extensions and widgets are removed too, which a free Apple ID needs; turn off "Remove app extensions" to keep them (experimental, usually fails on a free account).
- Automatic re-signing needs the Mac awake and the iPhone reachable.
