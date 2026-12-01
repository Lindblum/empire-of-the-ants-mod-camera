# Empire of the Ants – Camera Modes & 3D

UE4SS mods for how the game looks and draws: half side-by-side stereo 3D (for 3D TVs, projectors and VR players in SBS mode), a 1st person camera, readable hub marker names, and a frame rate cap while paused.

## Features

- **3D (`SBS3D`):** turn it on and off in **Options → Video → 3D** (the last row) or with **F8**. Each eye gets its own render. The ant sits at screen depth, and the HUD and menus show in both eyes.
- **1st person (`FirstPersonCamera`):** **C** (or clicking the left stick) is the game's *Camera distance* toggle. The mod adds a 1st person step before the closest distance, so the views go from nearest to farthest: 1st person, then the game's three distances.
  - You see from the ant's head, and the view follows the ant onto walls and ceilings, easing into each new tilt. The ant's model is hidden.
  - Upside down, turning and looking up/down are swapped so they match the view.
  - The mod also makes zooming out as fast as zooming in.
  - With 3D on, what's straight ahead (within `FirstPersonConvergence`) sits at screen depth.
- **Pause throttle (`PauseThrottle`):** caps the frame rate at 30 while the game is paused, so the pause menu doesn't run the GPU at full load. It caps the game's own frame limiter as well as `t.MaxFPS`, and puts both back on resume.
- **Hub labels (`HubLabels`):** in hubs, a targeted marker's title names the mission the quest giver starts, or what the NPC talks about, instead of a generic title. The names match the interactive maps. `Scripts\hub_label_data.lua` is generated from the game data by `research/scripts/gen_hub_labels.py` in the mod collection repo.

## Install

1. Extract `EotA-CameraModes3D-<version>-with-UE4SS.zip` into the game folder, the one with `Empire.exe` (Steam → **Manage** → **Browse local files**). This zip includes UE4SS with its sample mods off. If you already have UE4SS, use `EotA-CameraModes3D-<version>.zip` instead.
2. Turn on **Options → Video → 3D** (or press **F8**), then set your display to half SBS.

No launch options are needed. **Uninstall:** delete `Empire\Binaries\Win64\ue4ss\Mods\SBS3D`, `...\Mods\FirstPersonCamera`, `...\Mods\HubLabels` and `...\Mods\PauseThrottle`. The mods don't change any game files.

## Settings

3D settings are in `Empire\Binaries\Win64\ue4ss\Mods\SBS3D\settings.ini`. Changes apply while the game is running.

| Setting | Default | |
|---|---|---|
| `Enabled` | false | Also set in Options → Video and with F8 |
| `ToggleKey` | F8 | Any UE4SS key name, or `None` |
| `Depth` | 0.035 | Eye separation as a fraction of the convergence distance (0.02–0.06) |
| `Convergence` | 0 | Distance in cm shown at screen depth; 0 means the distance to the ant |
| `SwapEyes` | false | Swaps the left and right images |
| `UIDepth` | 0 | HUD depth: 0 puts it at the screen, 0.005–0.02 slightly in front |
| `FirstPersonConvergence` | 150 | Distance in cm shown at screen depth in 1st person; closer surfaces take over |

The 1st person settings are the constants at the top of `FirstPersonCamera\Scripts\main.lua`.

## Status

- 1st person, hub labels and pause throttle: in use since the mod collection. Pause throttle is unchanged here.
- 3D: ported from the Squirrel With A Gun mod (UE 5.2) to this game's UE 5.4. Every byte pattern was checked against the game's executable and matches exactly once, but it hasn't been run in game yet.

## How it works and building

`native/sbs3d.dll` creates UE 5.4's built-in emulated stereo device at runtime (the one `-emulatestereo` would create). It hooks that device's eye offset and projection, and paints the UI once per half. The engine code is found by byte pattern; if a pattern doesn't match, the DLL logs it and does nothing. `mod/SBS3D/Scripts/main.lua` passes the camera's FOV and distance to the DLL, handles the toggle key and settings file, and adds the 3D row to Options → Video. That row is a plain menu button, not a setting row: the game's settings menu applies its setting rows through native setting objects, and a setting row without one crashed the game.

Differences from the 5.2 version: the device constructor takes `(ResX / 2, ResY, 2)`, so it's located from its call in `UEngine::InitializeHMDDevice` and called with the same arguments, read from the same globals. `UEngine::StereoRenderingDevice` is at `+0xE30`.

```
native\build.cmd                    # builds mod\SBS3D\native\sbs3d.dll (needs VS C++ build tools)
powershell -File tools\package.ps1  # builds the dist\ ZIPs and installs the mods (-NoInstall to skip installing)
```

`package.ps1` never closes the game: if it's running, it doesn't install. Logs are in `ue4ss\UE4SS.log` (lines tagged `[SBS3D]`, `[FirstPersonCamera]`, `[HubLabels]` and `[PauseThrottle]`) and `Mods\SBS3D\native\sbs3d.log`. Setting `DEV = true` in `SBS3D\Scripts\main.lua` logs the stereo status every 10 s.
