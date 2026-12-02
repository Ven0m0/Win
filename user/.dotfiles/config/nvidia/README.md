# NVIDIA Configuration Files

NVIDIA driver tweaks, telemetry removal, and configuration files.

## Directory Structure

```
nvidia/
├── README.md                          # This file
├── nvidia-performance-tweaks.reg      # Consolidated performance tweaks (see below)
├── nvidia-cleanup.cmd                 # Unified shader-cache + telemetry/bloat cleanup
├── nvidia-settings.ps1                # Imports profiles/*.nip (-Mode Apply|Restore)
├── NVProfileInspectorPerf.txt         # Profile Inspector setting notes
├── profiles/                          # NVIDIA Profile Inspector profiles
│   └── new.nip                        # Main export: Base, Arc Raiders, BO6, Fortnite, Minecraft
├── toggles/                           # Standalone enable/disable .reg pairs (HDCP, MPO, NIS, HW scheduling, P-State lock, DLSS indicator, preemption)
├── optional-tweaks/                   # Standalone opt-in .reg files (TDR delay, Windows Game Mode, isolation/bugcheck off)
└── msi-afterburner/                   # MSI Afterburner skin
```

Every toggle and opt-in file has exactly one owner: nothing in `nvidia-performance-tweaks.reg` duplicates a
value that a file in `toggles/` or `optional-tweaks/` sets. `Scripts/Test-RegistryFile.ps1 -CrossFile`
enforces that (see [Validation](#validation)).

## Quick Start

### 1. Apply Performance Tweaks

What it does:
- Enables maximum GPU performance mode
- Optimizes memory management
- Enables multi-threading optimizations
- Disables unnecessary logging
- Optimizes display presentation (DirectFlip, Independent Flip)

```cmd
:: Run as Administrator
regedit /s nvidia-performance-tweaks.reg

:: Reboot required
shutdown /r /t 0
```

Anything with a documented downside is **not** in the consolidated file. Apply those individually from
`toggles/` or `optional-tweaks/`, and read the header comment first:

| Want | Apply |
| --- | --- |
| P-State 0 lock (max clocks, higher idle temps) | `toggles/enable-p-state-0-lock.reg` |
| NIS / driver sharpening | `toggles/enable-nis-new.reg` |
| HDCP off (breaks DRM playback in browsers) | `toggles/disable-hdcp.reg`, revert with `enable-hdcp.reg` |
| Preemption off (lower latency, TDR risk) | `toggles/disable-preemption.reg` |
| MPO off / on | `toggles/disable-mpo.reg` / `enable-mpo.reg` |
| GPU scheduling off | `toggles/disable-hardware-scheduling.reg` |
| IOMMU isolation + DMA remapping off, bugcheck callback suppression | `optional-tweaks/isolation-and-bugcheck-off.reg` (security trade-off, opt-in) |

### 2. Remove Telemetry

What it does:
- Disables all NVIDIA telemetry via registry
- Disables telemetry scheduled tasks
- Uninstalls telemetry packages
- Renames telemetry DLLs to `.OLD`
- Can debloat driver packages before installation

```cmd
:: Run as Administrator
nvidia-cleanup.cmd telemetry
```

For clean driver installs:
1. Download NVIDIA driver
2. Extract with 7-Zip
3. Copy `nvidia-cleanup.cmd` to extracted folder
4. Run `nvidia-cleanup.cmd telemetry` to remove bloat
5. Install driver with `setup.exe`

## Recommended Setup Procedure

### For New Driver Installation

1. Download driver from [NVIDIA Advanced Driver Search](https://www.nvidia.com/download/find.aspx) — choose Game Ready Driver (not Studio or Security update)

2. Extract driver with 7-Zip

3. Run debloat script:
   ```cmd
   cd path\to\extracted\driver
   copy path\to\nvidia-cleanup.cmd .
   nvidia-cleanup.cmd telemetry
   ```

4. Install driver:
   ```cmd
   setup.exe
   ```

5. Apply performance tweaks:
   ```cmd
   regedit /s nvidia-performance-tweaks.reg
   ```

6. Reboot system

7. Configure NVIDIA Control Panel (see guide below)

8. Apply NVIDIA Profile Inspector profile (optional)

## NVIDIA Control Panel Recommended Settings

### Manage 3D Settings — Global Settings

| Setting | `new.nip` Base Profile | Recommendation |
|---------|-----------------------|----------------|
| Anisotropic filtering mode | Use application setting | Keep. Let games control this. |
| Antialiasing - Gamma correction | not set | Off, reduces latency |
| Low Latency Mode (`FRL Low Latency`) | Off | Ultra for competitive shooters; use On when the game has Reflex |
| Power management mode | Normal | Prefer maximum performance for desktop gaming; Normal is the better choice on battery |
| Shader Cache Size | Unlimited | Keep. Improves load times. |
| Texture filtering - Quality | High performance | Keep for latency, drop to Quality on a 4K/HDR setup |
| Threaded Optimization | On | Off gives better frame pacing unless the CPU is the bottleneck |
| Vertical sync | Force off | Use application setting if a game tears or caps FPS itself |

The Base Profile values are what the tracked `new.nip` actually contains. Where the two columns differ, the
profile is deliberately more conservative; change it in Inspector and re-export rather than hand-editing
the XML.

### Change Resolution

| Setting | Value |
|---------|-------|
| Output dynamic range | Full |
| Resolution | Native resolution |
| Refresh rate | Maximum supported |

### Adjust Video Color Settings

| Setting | Value |
|---------|-------|
| Dynamic range | Full |

## Optional Tweaks & Quick Toggles

`nvidia-performance-tweaks.reg` is the consolidated baseline. Two folders hold standalone files you
apply individually with `regedit /s <file>`:

- `toggles/` - enable/disable pairs, one committed value each: HDCP, MPO, NIS, hardware GPU scheduling,
  P-State 0 lock, DLSS indicator, preemption. Every `enable-*.reg` has a matching `disable-*.reg` that
  removes or reverts the same values.
- `optional-tweaks/` - opt-in extras: TDR delay, Windows Game Mode, and
  `isolation-and-bugcheck-off.reg`.

`optional-tweaks/isolation-and-bugcheck-off.reg` is deliberately not part of any default path: it turns
off GPU client-data validation, microcode encryption, DMA remapping and IOMMU isolation, and suppresses
the bugcheck callback that produces a triage dump when the driver faults. Apply it only on a machine you
are willing to debug without those diagnostics.

## NVIDIA Profile Inspector

### Download

- [Official (Orbmu2k)](https://github.com/Orbmu2k/nvidiaProfileInspector)
- [Revamped (xHybred)](https://github.com/xHybred/NvidiaProfileInspectorRevamped)

### Apply Profiles

1. Launch NVIDIA Profile Inspector
2. Click the import icon
3. Select `profiles/new.nip` (Base profile plus per-game profiles for Arc Raiders, Black Ops 6,
   Fortnite and Minecraft)
4. Click "Apply changes"

### Key Settings to Check

**Global Profile:**
- Disable Ansel — Prevents unwanted injection (set in the profile)
- `Enable DLSS-SR override` and `Enable Streamline override` are enabled in the Base Profile, so
  Inspector controls the DLSS preset globally; turn them off there if you prefer per-game control
- CUDA - Force P2 State is **not** set by the profile; enable it by hand if you see memory downclocking
- Test Resizable BAR settings (rBAR Feature/Options/Size) if your game supports it

## Cleanup & Maintenance

### Remove Old Drivers (before updating)

1. Download [Display Driver Uninstaller (DDU)](https://www.guru3d.com/files-details/display-driver-uninstaller-download.html)
2. Boot into Safe Mode
3. Run DDU → Clean and Restart
4. Install new driver with debloat method above

### Check Telemetry Status

```powershell
# Check scheduled tasks
Get-ScheduledTask | Where-Object { $_.TaskName -like "*NvTm*" }

# Check telemetry services
Get-Service | Where-Object { $_.Name -like "*nvtelemetry*" }
```

## Shader Cache Cleanup

Clear NVIDIA shader caches to fix stuttering, crashes, or visual artifacts:

```cmd
:: Quick NVIDIA-only cleanup
nvidia-cleanup.cmd shader
```

When to use:
- After driver updates
- If games are stuttering or crashing
- If you see visual artifacts/corruption
- To free up disk space

For cleanup including Steam games:
```powershell
cd ~/Scripts
.\system-maintenance.ps1 -Action Shader
```

## PowerShell Scripts

| Script | What It Does |
|--------|--------------|
| `nvidia-settings.ps1` | Imports `profiles/*.nip` via Profile Inspector; `-Mode Restore` imports an empty Base Profile and removes the `EnableGR535` override; `-Unattended` skips the GUI import |
| `Scripts/system-maintenance.ps1 -Action Shader` | Shader cache cleanup including Steam; the NVIDIA-only equivalent is `nvidia-cleanup.cmd shader` |
| `Scripts/system-settings-manager.ps1` | Interactive GPU/display and performance menu |

Use the registry files for quick toggles, automation, or when PowerShell is unavailable.

### Alternative: NVCleanstall

Customize official NVIDIA drivers during install without using modified drivers: [NVCleanstall](https://www.techpowerup.com/nvcleanstall/)

## Notes

### What's Included in Performance Tweaks

The `nvidia-performance-tweaks.reg` file consolidates these previously separate files:
- ~~Full experimental.reg~~ Merged
- ~~NVIDIA TWEAKS (EXPERIMENTAL).reg~~ Merged
- ~~Experimental Tweaks.reg~~ Merged
- Preemption, HDCP, NIS and the P-State lock are **no longer** in the consolidated file - they are
  `toggles/` pairs so each can be reverted independently.

Values that only change undocumented driver internals are kept out of the default path. Device-specific
entries are not tracked: the profile no longer pins `Preferred OpenGL GPU`, so importing it works on any
GPU.

### What's Included in Telemetry Cleanup

The `nvidia-cleanup.cmd telemetry` routine consolidates:
- ~~Remove Telemetry.bat~~ Merged
- ~~NVIDIA.bat~~ Merged
- ~~Debloat.cmd~~ Merged

### GPU Index Note

Registry tweaks target GPU at:
```
HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\0000
```

The `0000` is the first GPU. If you have multiple GPUs, adjust accordingly (`0001` = second GPU, etc.). Check Device Manager → Display adapters → Properties → Details → Driver key to find your GPU index.

## Warnings & Disclaimers

1. **HDCP (opt-in):** if you apply `toggles/disable-hdcp.reg`, DRM content (Netflix, Prime Video, Disney+)
   will not play in browsers and some HDMI capture cards stop working. Revert with
   `toggles/enable-hdcp.reg`. It is not applied by default.
2. **Preemption (opt-in):** `toggles/disable-preemption.reg` may cause rare "driver stopped responding"
   errors; revert with `toggles/enable-preemption.reg`. It is not applied by default.
3. **P-State lock (opt-in):** `toggles/enable-p-state-0-lock.reg` keeps the GPU at maximum clocks, which
   raises idle power draw and temperature. Modern drivers may ignore it entirely.
4. **Undocumented driver values:** the `RM*`, `Rm*` and `RID*` values in `nvidia-performance-tweaks.reg`
   are reverse-engineered internals. A driver update can silently drop them. Re-check after every NVIDIA
   driver install.
5. Always backup registry before applying tweaks
6. Reboot required after applying registry changes
7. Test in your specific games — not all tweaks work for everyone
8. Use at your own risk — tweaks may cause instability

## Validation

`Scripts/Test-RegistryFile.ps1` checks every `.reg` file here for: header, encoding, hive syntax,
`ControlSet00N` paths, hardcoded user-profile paths, value-type validity, dword width, hex continuation,
HTML-escaped characters, unbalanced quotes, empty sections, and (with `-CrossFile`) two files writing the
same value with different data.

```powershell
# from the repository root
$files = Get-ChildItem -Path 'Scripts/reg', 'user/.dotfiles/config/nvidia' -Filter '*.reg' -Recurse
pwsh -File Scripts/Test-RegistryFile.ps1 -Path $files.FullName -CrossFile
```

Warnings only become failures with `-Strict`. Files under a `legacy/` folder are reference material and
are excluded from the cross-file ownership check.

## Resources

- [NVIDIA Advanced Driver Search](https://www.nvidia.com/download/find.aspx)
- [NVIDIA Profile Inspector (Orbmu2k)](https://github.com/Orbmu2k/nvidiaProfileInspector)
- [NVIDIA Profile Inspector Revamped](https://github.com/xHybred/NvidiaProfileInspectorRevamped)
- [Display Driver Uninstaller (DDU)](https://www.guru3d.com/files-details/display-driver-uninstaller-download.html)
- [Gaming PC Setup Research](https://github.com/djdallmann/GamingPCSetup)

---

**Maintainer:** Ven0m0
**Repository:** https://github.com/Ven0m0/Win
