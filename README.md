# AoE2Pad — Native AoE2:DE for iPad Pro M4

Run Feral Interactive's native Apple Silicon macOS build of **Age of Empires II: Definitive Edition** directly on an **iPad Pro M4** at full ARM64 native speed — zero emulation, zero streaming, zero instruction patching, and **zero iOS Simulator required to build**.

## Architecture Highlights

- **Byte-identical game code:** Pure-Python header-only Mach-O retargeting (`tools/macho.py`) rewrites only `LC_BUILD_VERSION` and framework load paths while verifying every `__TEXT`/`__DATA` section is SHA-256 identical. `feral.metallib` runs completely unmodified.
- **Zero-Simulator build pipeline:** `tools/sdk_survey.py` statically diffs Feral's binary and Valve's `steamclient.dylib` against Xcode's `iPhoneOS.sdk` `.tbd` stubs — builds on your MacBook Neo in seconds and adapts automatically to new AoE2:DE Steam updates.
- **Tuned for iPad Pro M4 (8 GB) at 120 Hz ProMotion:**
  - Defaults to **1.5x Retina** (`2064×1548` on 13" M4 / `1815×1251` on 11" M4 — 2.25× sharper than 1.0x while keeping comfortable headroom under 8 GB Jetsam), with a `1.0x / 1.5x / 2.0x` selector in **iPad Settings → AoE2Pad**.
  - Requests `com.apple.developer.kernel.increased-memory-limit` (and `extended-virtual-addressing` if granted).
  - Fixes both hardware iPadOS memory leaks (`BTAudioHALPlugin` 20k/s string leak via local `AudioObject*` HAL bypass + `CFCalendar` 40 MB/min autoreleasepool leak) and the `std::locale("en_US.UTF-8")` crash.
  - In-memory read-only `DataTreeIndex` solves case-sensitive APFS and cuts ~2.2M startup `stat()` calls to ~55k.
- **Dual First-Class Controls (Mouse + Keyboard AND Touch + Apple Pencil):**
  - **Mouse / Trackpad / Keyboard:** Zero-latency click/drag/right-click/scroll-zoom (`UITouchTypeIndirectPointer` + `GCMouse` middle-click + `GCKeyboard` full hotkeys), no artificial 100 ms click hold. The cursor exists only while a mouse or trackpad is in use; the thumb rails hide then. The keyboard works alongside touch.
  - **Touch:** Tap to select or order: the game itself decides what a tap means. Drag to move the map (it stays under your finger, with momentum), pinch to zoom continuously, hold and drag to draw a box, double-tap for all units of a kind, tap with two fingers to cancel or deselect. New buildings follow the finger and are placed on lift; walls are drawn.
  - **Apple Pencil:** Tap like a finger, drag to draw a box, double-tap to cancel or deselect, squeeze for a palette of orders.
  - **Thumb rails** show only what fits the selection (attack, patrol, garrison, stop, turn, queue, cancel) next to idle villager, town center and army. Control groups are the game's own row above its panel, sized for fingers. The iPad keyboard opens for the game's text fields.
  - **Menus and texts in the shape of an iPad:** the game reads some of its layout and text files as changed copies (`MenuLayouts.h`, `GamePages.h`, `TouchTexts.h`): screens fill the display, buttons and rows are as large as a finger needs, and the English texts say *tap*. Panels that a mod brings for a match stay out (`ModPanels.h`), because they are made for a mouse. The files themselves are never touched.
  - **How touch reaches the game:** not as a mouse. Fingers and Pencil are read in `InputGestures.m`, and `GameBridge*` calls the game's own functions on its own thread: select, order, box, place, attack move, control groups, the camera, the panels and the menus. There are no mouse events, no pointer and no cursor, and lists scroll with the finger, also on the game's older screens, which only know whole rows (`GameBridgePages.h`). Entries of the game's method tables are replaced in memory, nothing on disk. The addresses belong to one game build, checked by its `LC_UUID`; with any other build, after two failed starts, with *Direct control* off, and in the scenario editor, `TouchFallback.m` imitates a mouse instead, still without a cursor.
- **Hardened Dual-Mode Steam Online Multiplayer:**
  - **Standalone Mode (Default, online & offline):** Runs Valve's genuine `steamclient.dylib` in-process with a native 50-line Mach `com.valvesoftware.steam.ipctool` responder (no retargeted `ipcserver` binary, no hardcoded offsets), neutral configurable device name (`"MacBook"`), and Breakpad/crashhandler telemetry silenced so iPad crash dumps are never uploaded to Valve.
  - **Stock MacBook Neo Relay Mode (Optional, lowest ban risk at home/Tailscale):** Toggle **Use Stock MacBook Neo Relay** in iPad Settings and run `scripts/aoe2pad.sh relay` on your MacBook Neo — Valve only ever talks to 100% unmodified macOS Steam.

## Quickstart on Your MacBook Neo

### One-Time Prerequisites
1. Install **Xcode** (with iOS platform) and open it once.
2. Install **Steam for Mac** and install your owned **Age of Empires II: Definitive Edition**.
3. Enable **Developer Mode** on your M4 iPad Pro (`Settings → Privacy & Security → Developer Mode`) and connect it via USB-C.
4. In Xcode, register your bundle ID (e.g. `com.yourname.aoe2pad`) with a paid Apple Developer Team and add the **Increased Memory Limit** capability (and optionally **Extended Virtual Addressing**), then let Xcode download the provisioning profile once.

### Build, Install & Sync
```zsh
export AOE2PAD_BUNDLE_ID=com.yourname.aoe2pad

# 1. Verify Xcode, Mac AoE2:DE, Steam, iPad USB, and signing profile
scripts/aoe2pad.sh check

# 2. Build, sign, and install onto your iPad Pro M4 (in-place; preserves saves & data)
scripts/aoe2pad.sh build

# 3. Copy the ~20 GB game data tree once (or drag AgeOfEmpires2Data in Finder -> iPad -> Files -> AoE2Pad)
scripts/aoe2pad.sh sync
```

### Optional: Lowest-Risk Stock MacBook Neo Steam Relay
```zsh
# Pair once over USB-C (writes LAN + Tailscale addresses & 256-bit token to iPad):
scripts/aoe2pad.sh pair

# Start relay whenever Steam is open on your MacBook Neo:
scripts/aoe2pad.sh relay
```
Then toggle **Use Stock MacBook Neo Relay** on in **iPad Settings → AoE2Pad**.

## Tests
```sh
python3 -m unittest discover -s tests -v
```

`tests/touch_bridge_test.c` and `tests/touch_pages_test.c` check what reaches the game from each gesture and how its lists move; they run with the unit tests where a C compiler exists. On a Mac with Xcode, `bash tests/simulator/run.sh` drives the real touch code in an iPad simulator against the same stand-in game and leaves a report and screenshots in `build/touch-harness`.
