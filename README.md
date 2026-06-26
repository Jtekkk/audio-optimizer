# Windows Audio Latency Optimizer

A small, **fully reversible** PowerShell toolkit that tunes Windows for very low
round-trip audio latency. It targets the real enemy of small ASIO buffer sizes:
**DPC/ISR latency spikes** that cause clicks, pops, and dropouts.

It does three things:

| Action | What it does | Admin? |
|--------|--------------|--------|
| **Audit**  | Read-only. Shows which optimizations are active. Changes nothing. | no |
| **Apply**  | Captures a backup, then applies the tweaks. | yes |
| **Revert** | Restores every changed setting from the backup. | yes |

Designed for a **dedicated audio workstation** using an **ASIO interface**
(Focusrite, RME, MOTU, Behringer, ASIO4ALL, etc.). The defaults are the
"balanced" set: well-established, low-risk, and reversible.

---

## Quick start

### GUI (point and click)

```powershell
.\Optimize-AudioLatency-GUI.ps1
```

Opens a window that lists every tweak with its live **applied** status and a
checkbox. It self-elevates to Administrator. The recommended first run is the
**"Select Safe (Low-risk)"** button, then **Apply Selected**. Hover any tweak to
see why it helps. Buttons: *Refresh, Select Safe/All/None, Apply Selected, Revert
Selected, Revert All*.

### CLI

```powershell
# 1. See where you stand (safe, read-only)
.\Optimize-AudioLatency.ps1

# 2a. Apply only the safe, Low-risk subset (recommended first run)
.\Optimize-AudioLatency.ps1 -Action Apply -Preset Safe

# 2b. Or apply everything (will prompt for Administrator elevation)
.\Optimize-AudioLatency.ps1 -Action Apply

# 3. Changed your mind? Put it all back.
.\Optimize-AudioLatency.ps1 -Action Revert
```

> **`-Preset Safe`** restricts to the Low-risk tweaks only: the power plan,
> the MMCSS scheduler tweaks, and Game Bar / Fast Startup. It skips the
> Medium-risk ones (kernel/boot timer changes, USB/NIC power management, and
> service disabling). `-Preset Full` (the default) applies everything.

If PowerShell blocks the script, allow it for the current process only:

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
```

### Targeted use

```powershell
# Only the power-plan + multimedia scheduler tweaks
.\Optimize-AudioLatency.ps1 -Action Apply -Category Power,Multimedia

# A single tweak by Id (Ids are shown in the audit table)
.\Optimize-AudioLatency.ps1 -Action Apply -Id Power.AudioScheme

# Preview without changing anything
.\Optimize-AudioLatency.ps1 -Action Apply -WhatIf
```

---

## What gets changed (and why)

Every tweak is reversible. The engine writes a JSON backup to
`%LOCALAPPDATA%\AudioOptimizer\backup.json` **before** the first time it touches
a setting, and `-Action Revert` replays it.

### Power (`Power`)
- **`Power.AudioScheme`** — Creates a dedicated power plan named *"Audio Low
  Latency"* (duplicated from Ultimate/High Performance so your own plans are
  never modified) and activates it with:
  - **Core parking disabled** (minimum cores = 100%)
  - **CPU minimum state = 100%** — no down-clocking
  - **USB selective suspend off** — keeps a USB interface awake
  - **PCI Express ASPM off** — no link-state power transitions
  - **Disk never spins down**

  Core parking and frequency scaling are the **#1 cause** of audio glitches at
  small buffers. Revert reactivates your original plan and deletes this one.

### Multimedia / scheduler (`Multimedia`)
- **`Mmcss.SystemResponsiveness`** — `SystemResponsiveness = 0`. Windows
  normally reserves 20% of CPU for background work; this hands it to real-time
  audio.
- **`Mmcss.NetworkThrottling`** — `NetworkThrottlingIndex = 0xFFFFFFFF`. Removes
  a recurring timer-driven interrupt source.
- **`Mmcss.ProAudioTask`** — Raises the **Pro Audio** MMCSS task (used by ASIO
  drivers) to the highest scheduling and I/O priority.

### Kernel / boot timer (`Kernel`) — *takes effect after reboot*
- **`Kernel.DisableDynamicTick`** — `bcdedit disabledynamictick yes`. Produces a
  steadier timer interrupt for more deterministic audio timing.
- **`Kernel.NoForcedPlatformClock`** — Removes any forced `useplatformclock`
  (forcing the HPET is a myth that usually *raises* DPC latency on modern CPUs).

### System (`System`)
- **`System.DisableGameBar`** — Turns off Xbox Game Bar / Game DVR background
  capture and its scheduler hooks.
- **`System.DisableFastStartup`** — Disables hybrid boot so a cold boot leaves
  drivers (and these tweaks) in a deterministic state.

### Devices (`Devices`)
- **`Devices.UsbPowerManagement`** — Unticks *"Allow the computer to turn off
  this device to save power"* on USB controllers/hubs.
- **`Devices.NicPowerManagement`** — Same for network adapters (a top DPC-latency
  offender).

### Services (`Services`)
- **`Services.SysMain`** — Stops/disables SysMain (Superfetch) background
  prefetching.
- **`Services.WSearch`** — Stops/disables the Windows Search indexer.

  Both record their original startup type and running state for revert.

---

## Measuring your results

This toolkit reduces latency *sources*; to **measure** them use the right tools:

1. **[LatencyMon](https://www.resplendence.com/latencymon)** — run it while your
   interface streams audio. Watch *highest measured DPC/ISR* and the worst
   driver. Anything consistently under ~200&nbsp;µs is good; under ~100&nbsp;µs
   is excellent.
2. **Your ASIO control panel** — after applying these tweaks, step the **buffer
   size** down (e.g. 256 → 128 → 64 → 32 samples) until you hear dropouts under
   load, then back off one notch. That buffer size *is* your round-trip latency
   floor.
3. **Round-trip test** — DAWs like REAPER, or RTL Utility, can measure true
   input-to-output latency with a physical loopback cable.

---

## Manual steps this tool deliberately does **not** automate

These need judgement or BIOS access and can break a system if done blindly:

- **BIOS/UEFI**: disable deep C-States / C1E if LatencyMon still shows spikes,
  disable on-board devices you don't use, keep SpeedStep on but C-States shallow.
- **ASIO driver**: set its own buffer/safe-offset; prefer the vendor ASIO driver
  over ASIO4ALL when available.
- **Wi-Fi / Bluetooth**: for the lowest latency, disable Wi-Fi while tracking —
  wireless radios are common DPC offenders. (This tool only stops the OS from
  *power-cycling* the adapter; it does not disable it.)
- **GPU drivers**: keep them current; some integrated-GPU power features cause
  DPC latency.

---

## Safety & reversibility

- Nothing is changed until you run `-Action Apply`.
- A JSON backup is captured **before** the first change to each setting.
- `-Action Revert` restores everything; a reboot fully restores kernel/boot
  settings.
- The power tweak creates a **new** plan and never edits your existing ones.
- Use `-WhatIf` to preview, `-Category`/`-Id` to scope changes.

> These tweaks favour performance over power saving — ideal for a desktop
> studio machine, less so for a laptop you want long battery life from. Revert
> before going mobile.

---

## Project layout

```
Optimize-AudioLatency.ps1       # CLI front end (audit / apply / revert, self-elevates)
Optimize-AudioLatency-GUI.ps1   # WPF GUI front end (checklist + one-click apply/revert)
src/AudioOptimizer.psm1          # engine + data-driven tweak registry (shared by both)
```

## Requirements

- Windows 10 / 11
- Windows PowerShell 5.1 or PowerShell 7+
- Administrator rights for Apply/Revert (the script self-elevates)
