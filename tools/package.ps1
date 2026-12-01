# Build the DLL and the release ZIPs in dist\, then install the release into the game.
#   powershell -File package.ps1 [-NoInstall]
# ZIP layout is relative to the game folder (the one with Empire.exe).
# Installing never closes the game: if Empire of the Ants is running, it stops and says so.
param([switch]$NoInstall)
$root = Split-Path $PSScriptRoot -Parent
$version = "1.0.0"
$name = "EotA-CameraModes3D"
$game = "C:\Program Files (x86)\Steam\steamapps\common\Empire of the Ants"
$win64 = "Empire\Binaries\Win64"
$mods = @("SBS3D", "FirstPersonCamera", "HubLabels", "PauseThrottle")

cmd /c "`"$root\native\build.cmd`"" 2>&1 | Where-Object { $_ -notmatch 'vswhere|operable program' }
if ($LASTEXITCODE -ne 0) { throw "build failed" }
$ErrorActionPreference = "Stop"

$stage = Join-Path $env:TEMP "eota-camera-stage"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue

# Mods only
foreach ($m in $mods) {
    $dst = "$stage\mod\$win64\ue4ss\Mods\$m"
    New-Item -ItemType Directory -Force "$dst\Scripts" | Out-Null
    Copy-Item "$root\mod\$m\Scripts\*.lua" "$dst\Scripts\"
    if (Test-Path "$root\mod\$m\native") {
        New-Item -ItemType Directory -Force "$dst\native" | Out-Null
        Copy-Item "$root\mod\$m\native\*.dll" "$dst\native\"
    }
    [IO.File]::WriteAllText("$dst\enabled.txt", "")
}

# With UE4SS: the unmodified release, with its sample mods that change the game (console,
# cheat manager, ...) switched off.
$full = "$stage\full"
New-Item -ItemType Directory -Force "$full\$win64" | Out-Null
Copy-Item "$root\third_party\UE4SS\dwmapi.dll" "$full\$win64\"
Copy-Item "$root\third_party\UE4SS\ue4ss" "$full\$win64\" -Recurse
$mt = "$full\$win64\ue4ss\Mods\mods.txt"
$lines = Get-Content $mt | ForEach-Object { if ($_ -match '^\s*(\w+)\s*:\s*\d' -and $Matches[1] -ne 'Keybinds') { "$($Matches[1]) : 0" } else { $_ } }
[IO.File]::WriteAllLines($mt, $lines)
Copy-Item "$stage\mod\*" $full -Recurse -Force

$dist = "$root\dist"
New-Item -ItemType Directory -Force $dist | Out-Null
$z1 = "$dist\$name-$version.zip"; $z2 = "$dist\$name-$version-with-UE4SS.zip"
Remove-Item $z1, $z2 -ErrorAction SilentlyContinue
Compress-Archive "$stage\mod\Empire" $z1
Compress-Archive "$full\Empire" $z2
"built $z1"
"built $z2"

if (-not $NoInstall) {
    if (Get-Process Empire-Win64-Shipping, Empire -ErrorAction SilentlyContinue) {
        "Empire of the Ants is running: not installed. Close the game and run this again."
        exit 1
    }
    # The game already has UE4SS: install the mods only, keeping its other mods and settings.
    foreach ($m in $mods) {
        $dst = "$game\$win64\ue4ss\Mods\$m"
        Remove-Item "$dst\Scripts", "$dst\native" -Recurse -Force -ErrorAction SilentlyContinue
    }
    Expand-Archive $z1 $game -Force
    "installed into $game"
}
