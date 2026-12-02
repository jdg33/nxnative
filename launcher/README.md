# NX Launcher

A small Mac app for nxnative: a library of your packed games that you start with a double-click, plus a **Build a Game** button that runs `scripts/build_ipa_from_nsp.py --platform mac-app` with a progress bar instead of Terminal.

Build and install it (to `~/Applications/NX Launcher.app`):

```
launcher/build.sh
```

- Games live in `~/Applications/NX Games` (change it in Settings, ⌘,), so they also show up in Launchpad and Spotlight.
- Drop any nxnative-packed `.app` on the window to add it without moving it.
- Right-click a game for its save folder, last log, Finder or Trash.
- Each game still opens its own settings window (frame rate, render scale, controls) when it starts.
