<p align="center">
  <a href="https://deassert.fredbryant.com/">
    <img src="https://deassert.fredbryant.com/Assets/Deassert-Icon.png" width="96" height="96" alt="Deassert app icon">
  </a>
</p>

<h1 align="center">Deassert</h1>

<p align="center">
  <strong>Have your Mac's display turn off when you expect it to.</strong><br>
  A free, lightweight macOS menu bar app that turns your display off on schedule, even when an app is asking to keep it on.
</p>

<p align="center">
  <a href="https://deassert.fredbryant.com/">Website</a> &middot;
  <a href="https://github.com/frederickbryant/Deassert/releases/latest/download/Deassert.zip">Download for Mac</a> &middot;
  <a href="https://github.com/frederickbryant/Deassert/releases">Releases</a>
</p>

---

## Overview

Apps, games, and background helpers (like browsers, Electron apps, or plugins such as `CEPHtmlEngine`) often hold macOS display sleep assertions indefinitely—leaving your screen unlocked and its backlight running hours after you walk away.

**Deassert** sits quietly in your menu bar and overrides display sleep assertions once you've been idle for the time configured in **System Settings › Lock Screen**, except for the apps you explicitly allow.

Interactive demos of the menu bar item and Preferences window are available on **[deassert.fredbryant.com](https://deassert.fredbryant.com/)**.

## Requirements

- **macOS 14.0 (Sonoma)** or later
- **Universal binary** (Apple silicon & Intel)

## Install

1. Download **[Deassert.zip](https://github.com/frederickbryant/Deassert/releases/latest/download/Deassert.zip)** (or browse [all releases](https://github.com/frederickbryant/Deassert/releases)).
2. Unzip and drag **Deassert.app** into `/Applications`, then open it.
3. Because Deassert is independently distributed without paid Apple notarization, macOS will show an unverified developer warning on first launch. Dismiss the dialog, open **System Settings › Privacy & Security**, scroll down to **Security**, and click **Open Anyway** next to Deassert.

Or clear the quarantine attribute directly in Terminal:

```sh
xattr -dr com.apple.quarantine /Applications/Deassert.app
```

You only need to do this once—future updates install automatically from inside the app via [Sparkle](https://sparkle-project.org) (**Preferences › About › Check for Updates…**).

## How to Use

1. **Open it and let it run** — Deassert lives in your menu bar and makes sure your display turns off on schedule based on **System Settings › Lock Screen**.
2. **Add apps to your allowed list** — Open **Preferences** to add apps like browsers, video players, or call apps ahead of time so they can still keep your screen awake when needed, or click any app directly in the menu while it's running to toggle it.
3. **Check status at a glance** — The menu bar icon shows whether Deassert is actively overriding holds or whether an allowed app is keeping the display on. Click the icon to see every app currently holding a display assertion (**green** = overridden, **red** = allowed), and hover any row to inspect the exact assertion reason—including which background helper inside an app bundle triggered it.

## How It Works

1. **Reads your Lock Screen timer** — Checks your *"Turn display off when inactive"* setting from **System Settings › Lock Screen** (via `pmset -g`). If it is set to *Never*, Deassert does nothing.
2. **Waits until you're idle** — Polls macOS's built-in HID idle timer (`CGEventSource`) every 3 seconds with timer coalescing so it stays light on CPU and battery. Any keyboard, mouse, or trackpad input resets the idle timer.
3. **Checks what's keeping the display on** — Once your Lock Screen timeout has elapsed, queries IOKit (`IOPMCopyAssertionsByProcess`) directly with zero subprocess overhead—the same assertions shown by `pmset -g assertions`—and maps helper processes back to their parent `.app` bundle.
4. **Checks your allowed list** — If any active display assertion belongs to an app on your allowed list, Deassert leaves the display alone. Otherwise, it puts the display to sleep via `pmset displaysleepnow`.

> **Note:** Deassert only turns off your **display**—your Mac itself continues to follow its own system sleep settings. (If you're looking for an app that keeps your Mac asleep once it goes to sleep, check out [Benzo](https://benzo.work).)

## Privacy

Deassert runs entirely locally with no analytics or telemetry. The only network request it ever makes is checking GitHub Releases for app updates via Sparkle, which can be turned off in **Preferences › About**.

## Building from Source

1. Clone the repository:
   ```sh
   git clone https://github.com/frederickbryant/Deassert.git
   cd Deassert
   ```
2. Open `Deassert.xcodeproj` in Xcode (macOS 14+ SDK) and build/run the **Deassert** scheme.

## License

Released under the [MIT License](LICENSE).
