# GTA6ElfLoader

**In-process ELF/PRX loader for GTA VI on PS5 firmware 13.40.**

GTA6ElfLoader injects a payload — a plain **ELF** or a fake-signed **PRX** (SELF) — into the live
GTA VI process (`PPSA38500` 01.002.001) and runs its entry point **on the game thread**. It is a
generic loader: any in-process menu/payload works, not one specific menu.

The core is build-agnostic (parse → unwrap → manual-map → resolve imports → run entry). Only the
**trigger** is build-specific: entry is fired from a per-frame hook on `sceAgcDcbSetFlip` (the
game's real present function), and that GOT slot + the RWX base are for this build. Other GTA VI
versions need those re-measured.

## What it does

- Accepts the **raw `.prx`** (fake-signed SELF, magic `0x1D3D154F`) and unwraps it to a plain ELF
  in-process (`self2elf`) — no external conversion. Also takes a plain `.elf`.
- Finds the running GTA VI process, places `ui_assets.bin` into the game sandbox, manual-maps the
  payload at `0x1F0000000` (RWX), resolves imports by name + NID, and fires `module_start` from the
  per-frame `sceAgcDcbSetFlip` hook.
- Fires a system **toast** at each milestone (`ARMED`, `READY`, `module_start RETURNED/ENTERED/NOT
  FIRED`) and on every abort, with the reason.

## Requirements

- PS5 fw **13.40**, jailbroken (etaHEN / kstuff + elfldr).
- **GTA VI** `PPSA38500` 01.002.001 **in-game — actually playing, not on the loading screen or main
  menu.** The trigger is a per-frame hook on `sceAgcDcbSetFlip`; while the game is still loading it
  does not present frames (measured: 0 submits in 6 s), so the hook never fires and the loader ends
  with `NO FIRE`.
- Your payload files: `menu.prx` (or `.elf`) + `ui_assets.bin` at `/data/GTA6Menu/`. **Not included.**

## Build

Requires **Zig 0.17** and the [ps5-payload-sdk](https://github.com/ps5-payload-dev/ps5-payload-sdk):

```
PS5_PAYLOAD_SDK=/path/to/ps5-payload-sdk zig build
# -> zig-out/bin/GTA6ElfLoader.elf
```

Override the SDK path with `-Dsdk=<path>`. The build is deterministic (`--build-id=sha1`).

## Usage — as an etaHEN payload (no PC)

1. Copy `GTA6ElfLoader.elf` to `/data/etaHEN/payloads/`.
2. Launch GTA VI and get **in-game**.
3. Run the payload from the **etaHEN Toolbox → Payloads**.
4. It waits for the game process (up to ~1 h, so it can also autostart before the game is up), then
   maps the payload. The report goes to `/data/gta6elfloader.txt`; toasts show progress.

Also works from a PC via elfldr: `nc -w 60 <PS5_IP> 9021 < GTA6ElfLoader.elf`.

## Build integrity

Two full clean builds produce byte-identical output. `self2elf` unwraps a fake-signed SELF PRX into
a valid in-process ELF (5 `PT_LOAD` mapped, imports resolved by name + NID).

## Release asset

```
sha256  e29f42528ad7f32725d38ec04fcec0a7c7874f9f33616cec010065b7c322a53f  GTA6ElfLoader.elf
```

## Credits

- Menus tested: **XeMo** — https://github.com/OnlyMoisties — `GTA6Menu.prx` / Américas. Not included.
