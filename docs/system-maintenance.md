# system-maintenance.ps1

Maintenance hub selected with `-Action`: volume optimization plus MSI Afterburner cleanup,
a disk cleanup GUI, shader/log cache purge, deeper component maintenance, and driver store
cleanup. Requires elevation except under `-DryRun`.

## Usage

Default action (`All`: every cleanup except shader caches, then defrag last; no restore point):

```powershell
.\Scripts\system-maintenance.ps1
```

Defrag every volume:

```powershell
.\Scripts\system-maintenance.ps1 -Action Defrag -AllVolumes
```

Preview the Extra action, or run it with a restore point:

```powershell
.\Scripts\system-maintenance.ps1 -Action Extra -DryRun
.\Scripts\system-maintenance.ps1 -Action Extra -RestorePoint
```

Clear shader caches, or open the cleanup GUI:

```powershell
.\Scripts\system-maintenance.ps1 -Action Shader -Verbose
.\Scripts\system-maintenance.ps1 -Action Disk
```

## Parameters

| Parameter | Default | Notes |
| --- | --- | --- |
| `-Action` | `All` | `Defrag`, `Disk`, `Shader`, `Extra`, `DriverCleanup`, `Installer`, `All` |
| `-Volume` | `C:` | Defrag target; ignored with `-AllVolumes` |
| `-AllVolumes` | off | Defrag all volumes |
| `-NoDefrag` | off | Skip the defrag step (Defrag and All) |
| `-NoMsi` | off | Skip MSI Afterburner cleanup (Defrag and All) |
| `-MsiDir` | `${env:ProgramFiles(x86)}\MSI Afterburner` | Afterburner install folder |
| `-RestorePoint` | off | Extra and All: create a restore point first |
| `-IncludeSteamDownloads` | off | Shader only: also delete `steamapps\downloading` (partial game downloads) |
| `-DryRun` | off | Preview; skips elevation |

`-WhatIf` implies `-DryRun`, so it previews every action. `-Confirm` is only honored by MSI cleanup,
driver cleanup and the WaasMedic ownership step.

## Actions

| Action | What it does |
| --- | --- |
| `Defrag` | `defrag.exe /O` then `/L` (retrim) on the volume; with `-AllVolumes` runs `/C /O` then `/C /L`. Then MSI cleanup if `-MsiDir` exists |
| `Disk` | WinForms checklist of `cleanmgr` categories plus Event Viewer logs, Windows logs, TEMP |
| `Shader` | Stops Steam, clears Steam/Epic caches and NVIDIA/AMD/Intel/D3D shader caches |
| `Extra` | Restore point only with `-RestorePoint`, DISM `/Cleanup-Mountpoints` (repairs and component cleanup: `fix-system.ps1`), then cache and junk cleanup |
| `DriverCleanup` | `rundll32 pnpclean.dll,RunDLL_PnpClean /DRIVERS /MAXCLEAN` |
| `Installer` | Moves orphaned `.msi`/`.msp` files out of `C:\Windows\Installer` into `-InstallerBackupPath` |
| `All` | Default. Extra, Installer, DriverCleanup, MSI cleanup, then Defrag. Does not include Shader or Disk |

## How it works

- **MSI cleanup.** Copies `MSIMystic.usf`, `MSIWin11Dark.usf` and `defaultX.uxf` out of
  `Skins`, deletes `Skins`, `Localization`, `Doc` and `SDK\Doc`, recreates `Skins`, moves the
  three skins back, and removes the SDK and ReadMe Start Menu shortcuts.
- **Extra repairs.** DISM RestoreHealth, component cleanup and `sfc /scannow` live in
  `fix-system.ps1` (`-Action System`). The DISM `/Cleanup-Mountpoints` step has a 300 s timeout.
- **Extra cleanup list.** `cleanmgr`, Windows Update download cache (with `wuauserv` stopped),
  temp folders, dev-tool caches (uv, bun, npm, mise, sccache, cargo, gradle; cargo-sweep trims stale `target\` artifacts under
  `-CargoProjectRoot` older than `-CargoSweepDays` when installed), junk (crash dumps, WER
  queues, Delivery Optimization cache, INetCache, CBS leftovers), Recycle Bin.
- **Log.** Extra writes `maintenance-log-<timestamp>.txt` to `$env:TEMP` (not under `-DryRun`).
- **Shader.** Reads the Steam path from `HKCU:\SOFTWARE\Valve\Steam`, parses
  `libraryfolders.vdf`, and stops Steam gracefully. The only app targeted is Counter-Strike 2
  (app id 730).
- **Disk GUI.** Always clears Prefetch, Windows Temp, user Temp and INetCache after OK. Ticked
  categories are set as `StateFlags0069` under `VolumeCaches`, then `cleanmgr /sagerun:69`.

## Limitations

- `-DryRun` does nothing for `Shader`, `DriverCleanup` and `Disk` (each prints a notice and
  returns).
- Deleting caches cannot be undone. A restore point is made only with `-RestorePoint`.
- MSI cleanup removes MSI Afterburner skins other than the three kept and its docs.
- On error the script writes the message and exits with code 1.
