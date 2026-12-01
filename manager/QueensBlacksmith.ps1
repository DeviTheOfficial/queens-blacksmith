# Queen's Domain Blacksmith - Mod Manager.
# Browse the mods, install, update, switch on and off, remove, back up your saves and start the game.
# The list of mods is not built into this file: it is read from the catalogue in the GitHub repo every time the app
# starts, so new mods and new sections show up by themselves.
param([string]$Catalog = "", [string]$GameDir = "", [string]$SelfTest = "", [string[]]$Ids = @(), [string]$Snapshot = "",
      [string]$SavesDir = "", [string]$BackupDir = "", [string]$Auto = "", [string]$Zip = "", [switch]$Test)
$ErrorActionPreference = "Stop"
$script:CanAutoBackup = (-not $Test) -or $PSBoundParameters.ContainsKey("SavesDir")      # test runs never touch the real saves
$ProgressPreference = "SilentlyContinue"      # the built-in download bar makes web requests many times slower
$AppVersion = "3.0.0"
$Repo = "DeviTheOfficial/queens-blacksmith"
$Branch = "main"
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$Raw = "https://raw.githubusercontent.com/$Repo/$Branch/"
if (-not $Catalog) { $Catalog = $Raw + "catalog.json" }
$Online = $Catalog -match '^https?://'
$exeRel = "QueensDomain\Binaries\Win64\QueensDomain-Win64-Shipping.exe"
if (-not $SavesDir) { $SavesDir = Join-Path $env:LOCALAPPDATA "QueensDomain\Saved\SaveGames" }
if (-not $BackupDir) { $BackupDir = Join-Path ([Environment]::GetFolderPath("MyDocuments")) "Queens Domain Save Backups" }
$SettingsFile = Join-Path $env:APPDATA "QueensBlacksmith\settings.json"
$CacheFile = Join-Path $env:APPDATA "QueensBlacksmith\catalog-cache.json"
$LogFile = Join-Path $env:APPDATA "QueensBlacksmith\manager.log"
if ($Test) { $LogFile = Join-Path ([IO.Path]::GetTempPath()) "QueensBlacksmith-test.log" }      # test runs keep out of the player's log
$script:Offline = $false
$StockMods = @("ActorDumperMod", "BPML_GenericFunctions", "BPModLoaderMod", "CheatManagerEnablerMod", "ConsoleCommandsMod", "ConsoleEnablerMod", "Keybinds", "LineTraceMod", "SplitScreenMod", "jsbLuaProfilerMod", "shared")
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
$script:Pump = { }                       # the window replaces this, so long jobs keep the window alive
$script:Progress = { param($fraction, $text) }

# ---------------------------------------------------------------------------------------------------- core (no window)
function Write-Log([string]$t) {                           # everything the app does, kept for bug reports
    try {
        $dir = Split-Path -Parent $LogFile
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force $dir | Out-Null }
        if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 512KB) { Move-Item -LiteralPath $LogFile -Destination "$LogFile.old" -Force }
        Add-Content -Path $LogFile -Value ((Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "  " + $t) -Encoding UTF8
    } catch {}
}
function Get-FriendlyError([string]$m) {                   # what went wrong, in words a player can act on
    if ($m -match "remote name could not be resolved|Unable to connect|timed out|No such host|connection was closed|SSL|TLS") { return "No internet connection, or GitHub cannot be reached right now. Check your connection and try again." }
    if ($m -match "\(404\)|Not Found") { return "The file is not on GitHub (yet). Press Refresh and try again in a minute." }
    if ($m -match "denied|UnauthorizedAccess|being used by another process") { return "Windows would not let the Mod Manager change a file in the game folder. Close the game and anything that has game files open, then try again." }
    if ($m -match "not enough space|disk is full") { return "The disk is full." }
    return $m
}
function Get-WebText([string]$url, [int]$timeoutSec = 20) {        # downloads text without freezing the window
    $wc = New-Object System.Net.WebClient
    $wc.Encoding = [Text.Encoding]::UTF8
    try {
        $task = $wc.DownloadStringTaskAsync($url); $t0 = Get-Date
        while (-not $task.IsCompleted) {
            if (((Get-Date) - $t0).TotalSeconds -gt $timeoutSec) { $wc.CancelAsync(); throw "The request timed out." }
            Start-Sleep -Milliseconds 30; & $script:Pump
        }
        if ($task.IsFaulted) { throw $task.Exception.InnerException }
        if ($task.IsCanceled) { throw "The request timed out." }
        return $task.Result
    } finally { $wc.Dispose() }
}
function Get-WebFile([string]$url, [string]$file, [int]$timeoutSec = 60) {
    $wc = New-Object System.Net.WebClient
    try {
        $task = $wc.DownloadFileTaskAsync($url, $file); $t0 = Get-Date
        while (-not $task.IsCompleted) {
            if (((Get-Date) - $t0).TotalSeconds -gt $timeoutSec) { $wc.CancelAsync(); throw "The request timed out." }
            Start-Sleep -Milliseconds 30; & $script:Pump
        }
        if ($task.IsFaulted) { throw $task.Exception.InnerException }
        if ($task.IsCanceled) { throw "The request timed out." }
    } finally { $wc.Dispose() }
}
function Find-Game {
    $roots = @()
    foreach ($k in "HKCU:\Software\Valve\Steam", "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam", "HKLM:\SOFTWARE\Valve\Steam") {
        try {
            $p = Get-ItemProperty $k -ErrorAction Stop
            foreach ($n in "SteamPath", "InstallPath") { if ($p.$n) { $roots += ($p.$n -replace "/", "\") } }
        } catch {}
    }
    $libs = @()
    foreach ($r in ($roots | Select-Object -Unique)) {
        $libs += $r
        $vdf = Join-Path $r "steamapps\libraryfolders.vdf"
        if (Test-Path $vdf) {
            foreach ($m in [regex]::Matches((Get-Content $vdf -Raw), '"path"\s+"([^"]+)"')) { $libs += ($m.Groups[1].Value -replace "\\\\", "\") }
        }
    }
    foreach ($l in ($libs | Select-Object -Unique)) {
        $g = Join-Path $l "steamapps\common\QueensDomain"
        if (Test-Path (Join-Path $g $exeRel)) { return $g }
    }
    return ""
}
function Test-Game([string]$g) { return [bool]($g -and (Test-Path (Join-Path $g $exeRel))) }
function Compare-Ver([string]$a, [string]$b) {             # -1 / 0 / 1; anything that is not a version number counts as oldest
    $va = $null; $vb = $null
    $okA = [version]::TryParse($a, [ref]$va); $okB = [version]::TryParse($b, [ref]$vb)
    if ($okA -and $okB) { return $va.CompareTo($vb) }
    if ($okA) { return 1 }; if ($okB) { return -1 }
    return 0
}
function Get-StateDir([string]$g) { return (Join-Path $g "QueensDomain\Binaries\Win64\QueensBlacksmith") }
function Read-Settings {
    $d = [pscustomobject]@{ gameDir = ""; autoBackup = $true; tipSeen = $false; window = $null }
    if (Test-Path $SettingsFile) {
        try { $j = Get-Content $SettingsFile -Raw | ConvertFrom-Json; foreach ($n in $j.PSObject.Properties.Name) { $d | Add-Member -NotePropertyName $n -NotePropertyValue $j.$n -Force } } catch {}
    }
    return $d
}
$script:Settings = Read-Settings
function Set-Setting([string]$name, $value) {
    $script:Settings | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
    if ($Test -or $Snapshot) { return }                    # test runs never write the player's settings
    try { New-Item -ItemType Directory -Force (Split-Path -Parent $SettingsFile) | Out-Null; $script:Settings | ConvertTo-Json | Set-Content -Path $SettingsFile -Encoding ascii } catch {}
}
function Read-Catalog {
    $script:Offline = $false
    if ($Online) {
        try {
            # the time in the address stops GitHub handing back an old copy of the list
            $text = Get-WebText ($Catalog + "?t=" + [DateTime]::UtcNow.Ticks)
            try { New-Item -ItemType Directory -Force (Split-Path -Parent $CacheFile) | Out-Null; Set-Content -Path $CacheFile -Value $text -Encoding UTF8 } catch {}
        } catch {
            if (-not (Test-Path $CacheFile)) { throw }
            $text = Get-Content -LiteralPath $CacheFile -Raw -Encoding UTF8      # no internet: use the list from last time
            $script:Offline = $true
        }
    } else { $text = Get-Content -LiteralPath $Catalog -Raw -Encoding UTF8 }
    $c = $text | ConvertFrom-Json
    if (-not $c.mods) { throw "The catalogue has no mods in it." }
    return $c
}
function Get-Asset([string]$rel, [string]$stamp = "") {     # a picture in the repo -> a local file ("" when it cannot be had)
    if (-not $rel) { return "" }
    if (-not $Online) { $p = Join-Path (Split-Path -Parent $Catalog) $rel; if (Test-Path $p) { return $p } else { return "" } }
    $dir = Join-Path (Split-Path -Parent $SettingsFile) "cache"
    $sha = New-Object System.Security.Cryptography.SHA1Managed
    $name = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$rel|$stamp"))) -replace "-", "").Substring(0, 16) + [IO.Path]::GetExtension($rel)
    $file = Join-Path $dir $name
    if (Test-Path $file) { return $file }
    try {
        New-Item -ItemType Directory -Force $dir | Out-Null
        Get-WebFile ($Raw + $rel) "$file.part" 30
        Move-Item -LiteralPath "$file.part" -Destination $file -Force
        return $file
    } catch { Remove-Item -LiteralPath "$file.part" -Force -Confirm:$false -ErrorAction SilentlyContinue; return "" }
}
function Get-Installed([string]$g, [string]$id) {          # the installed version of a mod, or $null
    if (-not (Test-Game $g)) { return $null }
    $f = Join-Path (Get-StateDir $g) "$id.json"
    if (Test-Path $f) { try { return (Get-Content $f -Raw | ConvertFrom-Json) } catch {} }
    if ($id -eq "whale-grinder") {                         # installed by one of its older installers
        $w = Join-Path $g "QueensDomain\Binaries\Win64"
        if ((Test-Path (Join-Path $w "WhaleGrinderMod_manifest.json")) -or (Test-Path (Join-Path $w "WhaleGrinderMod_build.txt"))) { return [pscustomobject]@{ version = "pre-1.0"; build = "" } }
    }
    return $null
}
function Get-Status($entry, [string]$g) {
    $i = Get-Installed $g $entry.id
    if (-not $i) { return @{ state = "none"; text = "Not installed" } }
    $cmp = Compare-Ver "$($entry.version)" "$($i.version)"
    if ($cmp -gt 0 -or ($cmp -eq 0 -and "$($i.build)" -and "$($i.build)" -lt "$($entry.build)")) { return @{ state = "update"; text = "Update available: $($i.version) -> $($entry.version)" } }
    if (($i.PSObject.Properties.Name -contains "enabled") -and ($i.enabled -eq $false)) { return @{ state = "off"; text = "Installed $($i.version) - switched off" } }
    return @{ state = "ok"; text = "Installed $($i.version)" }
}
function Get-LoaderInfo([string]$g) {                      # what the game folder holds besides our mods
    if (-not (Test-Game $g)) { return "" }
    $w = Join-Path $g "QueensDomain\Binaries\Win64"
    $has = (Test-Path (Join-Path $w "UE4SS.dll")) -or (Test-Path (Join-Path $w "ue4ss\UE4SS.dll"))
    if (-not $has) { return "Script loader (UE4SS): not installed. It is added when a mod needs it." }
    if (Test-Path (Join-Path (Get-StateDir $g) "ue4ss_installed_by_blacksmith.txt")) { return "Script loader (UE4SS): installed by the Blacksmith." }
    return "Script loader (UE4SS): your own. It is left untouched."
}
function Get-Package($entry, [scriptblock]$say) {          # downloads and unpacks a mod zip; returns the folder holding install.ps1
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("QueensBlacksmith\" + $entry.id + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Force $tmp | Out-Null
    $zip = Join-Path $tmp "mod.zip"
    if ($Online) {
        & $say ("downloading " + $entry.name + " (" + [math]::Round($entry.size / 1MB, 1) + " MB)...")
        $wc = New-Object System.Net.WebClient
        try {
            $task = $wc.DownloadFileTaskAsync(($entry.url + "?v=" + $entry.sha256), $zip); $lastGot = -1; $lastMove = Get-Date        # the checksum in the address makes GitHub serve this exact build, not an older cached one
            while (-not $task.IsCompleted) {
                Start-Sleep -Milliseconds 40
                $got = if (Test-Path $zip) { (Get-Item $zip).Length } else { 0 }
                if ($got -ne $lastGot) { $lastGot = $got; $lastMove = Get-Date }
                elseif (((Get-Date) - $lastMove).TotalSeconds -gt 45) { $wc.CancelAsync(); throw "The request timed out." }      # a stalled download must not hang the app
                & $script:Progress ([math]::Min(1, $got / [math]::Max(1, $entry.size))) ("Downloading " + $entry.name + "...")
                & $script:Pump
            }
            if ($task.IsFaulted) { throw $task.Exception.InnerException }
        } finally { $wc.Dispose() }
    } else {
        Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $Catalog) $entry.file) -Destination $zip
    }
    $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
    if ($entry.sha256 -and $hash -ne "$($entry.sha256)".ToUpper()) { throw "The download of $($entry.name) is damaged (checksum does not match). Try again." }
    Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $tmp "x") -Force
    $ps1 = Get-ChildItem (Join-Path $tmp "x") -Recurse -Filter "install.ps1" | Select-Object -First 1
    if (-not $ps1) { throw "The $($entry.name) package has no installer in it." }
    return @{ dir = $ps1.DirectoryName; tmp = $tmp }
}
function Invoke-ModScript([string]$ps1, [string]$mode, [string]$g, [scriptblock]$say) {
    $outFile = Join-Path ([IO.Path]::GetTempPath()) ("QueensBlacksmith\out-" + [Guid]::NewGuid().ToString("N").Substring(0, 8) + ".txt")
    New-Item -ItemType Directory -Force (Split-Path -Parent $outFile) | Out-Null
    $a = '-NoProfile -ExecutionPolicy Bypass -File "{0}" {1} -GameDir "{2}"' -f $ps1, $mode, $g
    if ($Test) { $a += " -Test" }
    $p = Start-Process powershell.exe -ArgumentList $a -WindowStyle Hidden -PassThru -RedirectStandardOutput $outFile
    $null = $p.Handle                                   # without this, Windows PowerShell forgets the exit code
    while (-not $p.HasExited) { Start-Sleep -Milliseconds 40; & $script:Pump }
    $p.WaitForExit()
    $code = $p.ExitCode
    foreach ($line in @(Get-Content $outFile -ErrorAction SilentlyContinue)) { $t = "$line".TrimEnd(); if ($t) { & $say ("   " + $t) } }
    Remove-Item -LiteralPath $outFile -Force -Confirm:$false -ErrorAction SilentlyContinue
    return ($code -eq 0)
}
function Install-Mod($entry, [string]$g, [scriptblock]$say) {
    $pkg = $null
    try {
        $pkg = Get-Package $entry $say
        & $script:Progress 1 ("Installing " + $entry.name + "...")
        return (Invoke-ModScript (Join-Path $pkg.dir "install.ps1") "install" $g $say)
    } catch { & $say ("   FAILED: " + (Get-FriendlyError $_.Exception.Message)); return $false }
    finally { if ($pkg -and (Test-Path $pkg.tmp)) { Remove-Item -LiteralPath $pkg.tmp -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue } }
}
function Invoke-KeptInstaller($entry, [string]$mode, [string]$g, [scriptblock]$say) {
    $pkg = $null
    try {
        $kept = Join-Path (Join-Path (Get-StateDir $g) $entry.id) "install.ps1"          # the copy the mod left behind when it was installed
        if (Test-Path $kept) {
            # run a copy, because the uninstall deletes the folder the kept script sits in
            $tmp = Join-Path ([IO.Path]::GetTempPath()) ("QueensBlacksmith\run-" + $entry.id + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
            New-Item -ItemType Directory -Force $tmp | Out-Null
            Copy-Item -Path (Join-Path (Split-Path -Parent $kept) "*") -Destination $tmp -Force
            $pkg = @{ dir = $tmp; tmp = $tmp }
        } else { $pkg = Get-Package $entry $say }
        return (Invoke-ModScript (Join-Path $pkg.dir "install.ps1") $mode $g $say)
    } catch { & $say ("   FAILED: " + (Get-FriendlyError $_.Exception.Message)); return $false }
    finally { if ($pkg -and (Test-Path $pkg.tmp)) { Remove-Item -LiteralPath $pkg.tmp -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue } }
}
function Uninstall-Mod($entry, [string]$g, [scriptblock]$say) { return (Invoke-KeptInstaller $entry "uninstall" $g $say) }
function Install-ModFile([string]$zip, [string]$g, [scriptblock]$say) {      # a Blacksmith mod zip from disk, no internet needed
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("QueensBlacksmith\file-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    try {
        Expand-Archive -LiteralPath $zip -DestinationPath $tmp -Force
        $ps1 = Get-ChildItem $tmp -Recurse -Filter "install.ps1" | Select-Object -First 1
        if (-not $ps1 -or -not (Test-Path (Join-Path $ps1.DirectoryName "mod.json"))) { & $say "   That zip is not a Queen's Domain Blacksmith mod (no install.ps1 and mod.json in it)."; return $false }
        $m = Get-Content (Join-Path $ps1.DirectoryName "mod.json") -Raw | ConvertFrom-Json
        & $say ("== Installing " + $m.name + " " + $m.version + " from a file")
        return (Invoke-ModScript $ps1.FullName "install" $g $say)
    } catch { & $say ("   FAILED: " + (Get-FriendlyError $_.Exception.Message)); return $false }
    finally { if (Test-Path $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue } }
}
function Get-OtherMods([string]$g) {                       # mods in the game folder that the Blacksmith did not put there
    $found = @()
    if (-not (Test-Game $g)) { return $found }
    $ourPaks = @(); $ourLua = @()
    $st = Get-StateDir $g
    if (Test-Path $st) {
        foreach ($f in Get-ChildItem $st -Recurse -Filter "mod.json" -ErrorAction SilentlyContinue) {
            try { $m = Get-Content $f.FullName -Raw | ConvertFrom-Json; $ourPaks += @($m.paks); $ourLua += @($m.ue4ssMods) } catch {}
        }
    }
    $paks = Join-Path $g "QueensDomain\Content\Paks"
    if (Test-Path $paks) {
        foreach ($f in Get-ChildItem $paks -Recurse -File | Where-Object { $_.Name -match '\.pak(\.disabled)?$' }) {
            $n = $f.Name -replace '\.disabled$', ''
            if ($n -match '^QueensDomain-' -or $ourPaks -contains $n) { continue }
            if ($n -eq "zz_QDCustomWeapons_P.pak") { continue }          # the Whale Grinder from an older installer
            $found += ("pak:  " + $f.FullName.Substring($paks.Length + 1))
        }
    }
    $w = Join-Path $g "QueensDomain\Binaries\Win64"
    foreach ($mods in (Join-Path $w "Mods"), (Join-Path $w "ue4ss\Mods")) {
        if (-not (Test-Path $mods)) { continue }
        $list = Join-Path $mods "mods.txt"
        $lines = if (Test-Path $list) { @(Get-Content $list) } else { @() }
        foreach ($d in Get-ChildItem $mods -Directory) {
            if ($StockMods -contains $d.Name -or $ourLua -contains $d.Name -or $d.Name -eq "WhaleGrinderCycle") { continue }
            $on = (Test-Path (Join-Path $d.FullName "enabled.txt")) -or [bool]($lines | Where-Object { $_ -match ('^\s*' + [regex]::Escape($d.Name) + '\s*:\s*1') })
            $found += ("script:  " + $d.Name + $(if ($on) { "" } else { "  (switched off)" }))
        }
    }
    return $found
}
function Update-Manager([scriptblock]$say) {              # replaces this app's own files with the newest ones from the repo
    $c = Read-Catalog
    if (-not $c.manager) { & $say "The catalogue does not list a Mod Manager download."; return $false }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("QueensBlacksmith\self-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Force $tmp | Out-Null
    try {
        $zip = Join-Path $tmp "manager.zip"
        if ($Online) { Invoke-WebRequest -Uri ($c.manager.url + "?v=" + $c.manager.sha256) -OutFile $zip -UseBasicParsing -TimeoutSec 120 }
        else { Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $Catalog) $c.manager.file) -Destination $zip }
        if ($c.manager.sha256 -and (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ne "$($c.manager.sha256)".ToUpper()) { throw "The Mod Manager download is damaged (checksum does not match)." }
        Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $tmp "x") -Force
        $new = Get-ChildItem (Join-Path $tmp "x") -Recurse -Filter "QueensBlacksmith.ps1" | Select-Object -First 1
        if (-not $new) { throw "The Mod Manager download has no app in it." }
        Copy-Item -Path (Join-Path $new.DirectoryName "*") -Destination $here -Recurse -Force
        & $say ("Mod Manager updated to " + $c.manager.version + ".")
        return $true
    } catch { & $say ("Mod Manager update failed: " + $_.Exception.Message); return $false }
    finally { Remove-Item -LiteralPath $tmp -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue }
}
function Get-SupportInfo($catalog, [string]$g) {           # a block of text to paste into a bug report
    $t = @()
    $t += ("Queen's Domain Blacksmith Mod Manager " + $AppVersion)
    $t += ("Windows " + [Environment]::OSVersion.Version + ", PowerShell " + $PSVersionTable.PSVersion)
    $t += ("Game folder found: " + (Test-Game $g))
    $t += (Get-LoaderInfo $g)
    $t += ""
    $t += "Blacksmith mods:"
    foreach ($e in @($catalog.mods)) { $t += ("  " + $e.name + " " + $e.version + " - " + (Get-Status $e $g).text) }
    $o = @(Get-OtherMods $g)
    $t += ""; $t += ("Other mods found: " + $o.Count)
    foreach ($x in $o) { $t += ("  " + $x) }
    if (Test-Path $LogFile) { $t += ""; $t += "Recent log:"; foreach ($x in @(Get-Content $LogFile -Tail 40 -ErrorAction SilentlyContinue)) { $t += ("  " + $x) } }
    return ($t -join "`r`n")
}
function Switch-Mod($entry, [bool]$on, [string]$g, [scriptblock]$say) { return (Invoke-KeptInstaller $entry $(if ($on) { "enable" } else { "disable" }) $g $say) }
function Backup-Saves([scriptblock]$say, [bool]$auto = $false) {      # zips the whole save folder; never changes it
    if (-not (Test-Path $SavesDir) -or -not (Get-ChildItem $SavesDir -Recurse -File -ErrorAction SilentlyContinue)) { & $say "No save files found to back up."; return "" }
    New-Item -ItemType Directory -Force $BackupDir | Out-Null
    $zip = Join-Path $BackupDir ($(if ($auto) { "auto-saves-" } else { "saves-" }) + (Get-Date -Format "yyyy-MM-dd_HH-mm-ss") + ".zip")
    Compress-Archive -Path (Join-Path $SavesDir "*") -DestinationPath $zip -CompressionLevel Optimal
    & $say ("Saves backed up to " + $zip)
    if ($auto) {                                           # keep the newest 10 automatic backups; backups you made yourself are never deleted
        Get-ChildItem $BackupDir -Filter "auto-saves-*.zip" | Sort-Object Name -Descending | Select-Object -Skip 10 | ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -Confirm:$false }
    }
    return $zip
}

# ------------------------------------------------------------------------------------------- headless mode (for tests)
if ($SelfTest) {
    $say = { param($t) Write-Host $t }
    if ($SelfTest -eq "backup") { if (Backup-Saves $say) { exit 0 } else { exit 1 } }
    if ($SelfTest -eq "selfupdate") { if (Update-Manager $say) { exit 0 } else { exit 1 } }
    if ($SelfTest -eq "installzip") { if (Install-ModFile $Zip $GameDir $say) { exit 0 } else { exit 1 } }
    if ($SelfTest -eq "othermods") { foreach ($x in @(Get-OtherMods $GameDir)) { Write-Host $x }; exit 0 }
    if ($SelfTest -eq "compare") { Write-Host ((Compare-Ver "1.10.0" "1.9.0"), (Compare-Ver "1.0.0" "pre-1.0"), (Compare-Ver "1.0.0" "1.0.0"), (Compare-Ver "0.9" "1.0")); exit 0 }
    $c = Read-Catalog
    $ok = $true
    foreach ($e in @($c.mods | Where-Object { $Ids.Count -eq 0 -or $Ids -contains $_.id })) {
        if ($SelfTest -eq "status") { Write-Host ($e.id + ": " + (Get-Status $e $GameDir).text) }
        elseif ($SelfTest -eq "install") { $ok = (Install-Mod $e $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "uninstall") { $ok = (Uninstall-Mod $e $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "disable") { $ok = (Switch-Mod $e $false $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "enable") { $ok = (Switch-Mod $e $true $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "update-all") { if ((Get-Status $e $GameDir).state -eq "update") { $ok = (Install-Mod $e $GameDir $say) -and $ok } }
    }
    if ($SelfTest -eq "loader") { Write-Host (Get-LoaderInfo $GameDir) }
    if ($SelfTest -eq "support") { Write-Host (Get-SupportInfo $c $GameDir) }
    if ($ok) { exit 0 } else { exit 1 }
}

# -------------------------------------------------------------------------------------------------------------- window
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml
Add-Type -AssemblyName System.Windows.Forms            # only for the folder picker

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Queen's Domain Blacksmith - Mod Manager" Width="1180" Height="840" MinWidth="980" MinHeight="640"
        WindowStartupLocation="CenterScreen" Background="#081615" Foreground="#E9E2D0" FontFamily="Segoe UI" FontSize="13"
        UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
  <Window.Resources>
    <SolidColorBrush x:Key="Gold" Color="#D9B25F"/>
    <SolidColorBrush x:Key="GoldDim" Color="#8C6B2C"/>
    <SolidColorBrush x:Key="Teal" Color="#5FB5A9"/>
    <SolidColorBrush x:Key="Dim" Color="#93A8A2"/>
    <SolidColorBrush x:Key="Panel" Color="#0D2221"/>
    <LinearGradientBrush x:Key="GoldFill" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#FFE7A6" Offset="0"/><GradientStop Color="#D9B25F" Offset="0.5"/><GradientStop Color="#A47B2E" Offset="1"/>
    </LinearGradientBrush>
    <LinearGradientBrush x:Key="TealFill" StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#1F4F4B" Offset="0"/><GradientStop Color="#143836" Offset="1"/>
    </LinearGradientBrush>
    <Style x:Key="Btn" TargetType="Button">
      <Setter Property="Foreground" Value="#E9E2D0"/><Setter Property="Background" Value="{StaticResource TealFill}"/>
      <Setter Property="BorderBrush" Value="{StaticResource GoldDim}"/><Setter Property="Padding" Value="14,7"/>
      <Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="2" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="#FFE7A6"/><Setter TargetName="b" Property="Opacity" Value="0.92"/></Trigger>
              <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="b" Property="BorderBrush" Value="#FFE7A6"/></Trigger>
              <Trigger Property="IsPressed" Value="True"><Setter TargetName="b" Property="Opacity" Value="0.75"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Opacity" Value="0.4"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="BtnGold" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="{StaticResource GoldFill}"/><Setter Property="Foreground" Value="#1B1405"/><Setter Property="BorderBrush" Value="#5C4312"/>
    </Style>
    <Style x:Key="BtnPlay" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#2E7D5B"/><Setter Property="Foreground" Value="#F1FFF6"/><Setter Property="BorderBrush" Value="#7FD6A8"/><Setter Property="FontSize" Value="15"/>
    </Style>
    <Style x:Key="BtnQuiet" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="Transparent"/><Setter Property="BorderBrush" Value="#2C5753"/><Setter Property="FontWeight" Value="Normal"/><Setter Property="Padding" Value="10,5"/>
    </Style>
    <Style x:Key="Nav" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#C9D6D1"/><Setter Property="Cursor" Value="Hand"/><Setter Property="Margin" Value="0,1"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RadioButton">
            <Border x:Name="b" Background="Transparent" BorderBrush="Transparent" BorderThickness="3,0,0,0" Padding="13,6,12,6">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#123230"/></Trigger>
              <Trigger Property="IsChecked" Value="True"><Setter TargetName="b" Property="Background" Value="#184240"/><Setter TargetName="b" Property="BorderBrush" Value="#D9B25F"/><Setter Property="Foreground" Value="#FFE7A6"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- a tick box in the app's colours -->
    <Style x:Key="Tick" TargetType="CheckBox">
      <Setter Property="Foreground" Value="#C9D6D1"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="CheckBox">
            <StackPanel Orientation="Horizontal" Background="Transparent">
              <Border x:Name="box" Width="18" Height="18" CornerRadius="2" Background="#0D2221" BorderBrush="#8C6B2C" BorderThickness="1" VerticalAlignment="Center">
                <Path x:Name="mark" Data="M3,8 L7,12 L13,3" Stroke="#FFE7A6" StrokeThickness="2.2" Visibility="Collapsed"/>
              </Border>
              <ContentPresenter Margin="8,0,0,0" VerticalAlignment="Center"/>
            </StackPanel>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True"><Setter TargetName="mark" Property="Visibility" Value="Visible"/><Setter TargetName="box" Property="BorderBrush" Value="#FFE7A6"/></Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="box" Property="BorderBrush" Value="#FFE7A6"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- an on / off switch -->
    <Style x:Key="Switch" TargetType="ToggleButton">
      <Setter Property="Cursor" Value="Hand"/><Setter Property="Width" Value="46"/><Setter Property="Height" Value="24"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Border x:Name="bg" CornerRadius="12" Background="#0D2221" BorderBrush="#2C5753" BorderThickness="1">
              <Ellipse x:Name="knob" Width="16" Height="16" Fill="#93A8A2" HorizontalAlignment="Left" Margin="3,0,3,0"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="bg" Property="Background" Value="#2E7D5B"/><Setter TargetName="bg" Property="BorderBrush" Value="#7FD6A8"/>
                <Setter TargetName="knob" Property="HorizontalAlignment" Value="Right"/><Setter TargetName="knob" Property="Fill" Value="#F1FFF6"/>
              </Trigger>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="bg" Property="BorderBrush" Value="#FFE7A6"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <!-- slim dark scroll bars everywhere -->
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="10"/><Setter Property="MinWidth" Value="10"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.DecreaseRepeatButton><RepeatButton Command="ScrollBar.PageUpCommand" Opacity="0" Focusable="False"/></Track.DecreaseRepeatButton>
                <Track.IncreaseRepeatButton><RepeatButton Command="ScrollBar.PageDownCommand" Opacity="0" Focusable="False"/></Track.IncreaseRepeatButton>
                <Track.Thumb>
                  <Thumb><Thumb.Template><ControlTemplate TargetType="Thumb"><Border Background="#2C5753" CornerRadius="4" Margin="2,0"/></ControlTemplate></Thumb.Template></Thumb>
                </Track.Thumb>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ToolTip">
      <Setter Property="Background" Value="#0D2221"/><Setter Property="Foreground" Value="#E9E2D0"/><Setter Property="BorderBrush" Value="#8C6B2C"/><Setter Property="Padding" Value="8,5"/>
    </Style>
  </Window.Resources>
  <Grid Background="#081615">
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

    <!-- header -->
    <Border Grid.Row="0" Background="#061211" BorderBrush="{StaticResource Gold}" BorderThickness="0,0,0,2">
      <Grid Height="104">
        <Image x:Name="HeaderImage" Stretch="Uniform" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        <TextBlock x:Name="HeaderText" Text="QUEEN'S DOMAIN BLACKSMITH" FontFamily="Georgia" FontSize="30" FontWeight="Bold" Foreground="{StaticResource Gold}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        <TextBlock x:Name="VersionText" Foreground="#7FA39C" FontSize="11" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,12,6"/>
        <Button x:Name="BtnSelfUpdate" Style="{StaticResource BtnGold}" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,10,12,0" Padding="12,5" Visibility="Collapsed" ToolTip="Download the newest Mod Manager and restart it"/>
      </Grid>
    </Border>

    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions><ColumnDefinition Width="214"/><ColumnDefinition Width="*"/><ColumnDefinition Width="340"/></Grid.ColumnDefinitions>

      <!-- sidebar -->
      <Border Grid.Column="0" Background="{StaticResource Panel}" BorderBrush="#1D403D" BorderThickness="0,0,1,0">
        <DockPanel LastChildFill="True">
          <StackPanel DockPanel.Dock="Bottom" Margin="12,8,12,12">
            <TextBlock Text="SAVES" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="4,0,0,4"/>
            <Button x:Name="BtnBackup" Style="{StaticResource BtnQuiet}" Content="Back up my saves now" Margin="0,2" ToolTip="Zips your save folder into Documents\Queens Domain Save Backups. Your saves are not changed."/>
            <CheckBox x:Name="ChkAutoBackup" Style="{StaticResource Tick}" Content="Back up before changes" Margin="2,6,0,2" FontSize="12" ToolTip="Makes a backup of your saves by itself before a mod is installed, updated or removed. The newest 10 are kept."/>
            <Border Height="1" Background="#1D403D" Margin="0,9,0,7"/>
            <Button x:Name="BtnFromFile" Style="{StaticResource BtnQuiet}" Content="Install a mod from a file..." Margin="0,2" ToolTip="Install a Blacksmith mod zip you already have, without internet"/>
            <Button x:Name="BtnSupport" Style="{StaticResource BtnQuiet}" Content="Copy info for a bug report" Margin="0,2" ToolTip="Copies your versions, mod list and recent log to the clipboard"/>
            <UniformGrid Columns="4" Margin="0,4,0,0">
              <Button x:Name="BtnFolder" Style="{StaticResource BtnQuiet}" Content="Game" Margin="0,2,2,2" Padding="0,4" FontSize="11" ToolTip="Open the game folder"/>
              <Button x:Name="BtnSaves" Style="{StaticResource BtnQuiet}" Content="Saves" Margin="1,2" Padding="0,4" FontSize="11" ToolTip="Open the save folder"/>
              <Button x:Name="BtnShots" Style="{StaticResource BtnQuiet}" Content="Shots" Margin="1,2" Padding="0,4" FontSize="11" ToolTip="Open the screenshots folder"/>
              <Button x:Name="BtnGameLog" Style="{StaticResource BtnQuiet}" Content="Log" Margin="2,2,0,2" Padding="0,4" FontSize="11" ToolTip="Open the game's mod log"/>
            </UniformGrid>
            <Button x:Name="BtnBrowse" Style="{StaticResource BtnQuiet}" Content="Change game folder..." Margin="0,2"/>
            <TextBlock x:Name="GameText" Foreground="{StaticResource Dim}" FontSize="11" TextWrapping="Wrap" TextTrimming="CharacterEllipsis" MaxHeight="30" Margin="2,8,0,0"/>
            <TextBlock x:Name="LoaderText" Foreground="{StaticResource Dim}" FontSize="11" TextWrapping="Wrap" Margin="2,6,0,0"/>
            <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
              <Image x:Name="Avatar" Width="34" Height="34" RenderOptions.BitmapScalingMode="HighQuality"/>
              <TextBlock Margin="8,0,0,0" VerticalAlignment="Center" FontSize="11" Foreground="{StaticResource Gold}"><Run Text="Mods by the"/><LineBreak/><Run Text="Queen's Blacksmith" FontWeight="Bold"/></TextBlock>
            </StackPanel>
          </StackPanel>
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel Margin="0,6,0,0">
              <TextBlock Text="LIBRARY" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="16,4,0,4"/>
              <StackPanel x:Name="NavLibrary"/>
              <TextBlock Text="THE FORGE" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="16,10,0,4"/>
              <StackPanel x:Name="NavCategories"/>
            </StackPanel>
          </ScrollViewer>
        </DockPanel>
      </Border>

      <!-- mod list -->
      <DockPanel Grid.Column="1" Margin="16,12,10,0">
        <Grid DockPanel.Dock="Top" Margin="0,0,6,8">
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <TextBlock x:Name="ListTitle" Text="All mods" FontFamily="Georgia" FontSize="20" FontWeight="Bold" Foreground="#FFE7A6" VerticalAlignment="Center"/>
          <Border Grid.Column="1" Background="#0D2221" BorderBrush="#2C5753" BorderThickness="1" CornerRadius="2" Width="230" Height="30">
            <Grid>
              <TextBlock x:Name="SearchHint" Text="Search mods...   (Ctrl+F)" Foreground="#5E7772" Margin="9,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
              <TextBox x:Name="SearchBox" Background="Transparent" BorderThickness="0" Foreground="#E9E2D0" CaretBrush="#E9E2D0" Padding="6,0" VerticalContentAlignment="Center"/>
            </Grid>
          </Border>
        </Grid>
        <Border x:Name="NoGame" DockPanel.Dock="Top" Background="#3A1F12" BorderBrush="#C4703A" BorderThickness="1" CornerRadius="2" Padding="12,8" Margin="0,0,6,8" Visibility="Collapsed">
          <DockPanel>
            <Button x:Name="BtnBrowse2" DockPanel.Dock="Right" Style="{StaticResource BtnGold}" Content="Choose folder..."/>
            <TextBlock Text="Queen's Domain was not found. Choose the game folder (inside steamapps\common) to manage mods." TextWrapping="Wrap" VerticalAlignment="Center" Foreground="#FFD9B8"/>
          </DockPanel>
        </Border>
        <Border x:Name="Notice" DockPanel.Dock="Top" CornerRadius="2" Padding="12,8" Margin="0,0,6,8" BorderThickness="1" Visibility="Collapsed">
          <DockPanel>
            <Button x:Name="NoticeClose" DockPanel.Dock="Right" Style="{StaticResource BtnQuiet}" Content="&#x2715;" Padding="7,2" Margin="8,0,0,0" VerticalAlignment="Center" ToolTip="Hide this message"/>
            <Button x:Name="NoticeAction" DockPanel.Dock="Right" Style="{StaticResource BtnGold}" Padding="12,4" Margin="10,0,0,0" VerticalAlignment="Center" Visibility="Collapsed"/>
            <TextBlock x:Name="NoticeText" TextWrapping="Wrap" VerticalAlignment="Center" LineHeight="19"/>
          </DockPanel>
        </Border>
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel>
            <StackPanel x:Name="Loading" Margin="4,40,10,0" Visibility="Collapsed">
              <TextBlock Text="Reading the mod list..." Foreground="{StaticResource Dim}" FontSize="14" HorizontalAlignment="Center"/>
              <ProgressBar IsIndeterminate="True" Height="4" Width="260" Margin="0,12,0,0" Background="#0D2221" Foreground="#D9B25F" BorderThickness="0"/>
            </StackPanel>
            <StackPanel x:Name="Cards"/>
            <TextBlock x:Name="OtherText" Foreground="#C9D6D1" Margin="4,6,10,0" TextWrapping="Wrap" LineHeight="20" FontFamily="Consolas" FontSize="12.5" Visibility="Collapsed"/>
            <TextBlock x:Name="EmptyText" Foreground="{StaticResource Dim}" Margin="4,30,0,0" FontSize="14" TextWrapping="Wrap" Visibility="Collapsed"/>
          </StackPanel>
        </ScrollViewer>
      </DockPanel>

      <!-- details -->
      <Border Grid.Column="2" Background="{StaticResource Panel}" BorderBrush="#1D403D" BorderThickness="1,0,0,0">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel x:Name="Details" Margin="16,14,16,14" Visibility="Hidden">
            <Border BorderBrush="{StaticResource GoldDim}" BorderThickness="1" Background="#061211">
              <Grid Height="172" ClipToBounds="True">
                <Image x:Name="DImage" Stretch="UniformToFill"/>
                <Button x:Name="GPrev" Style="{StaticResource BtnQuiet}" Content="&#x2039;" Background="#C0061211" HorizontalAlignment="Left" VerticalAlignment="Center" Margin="6,0" Padding="10,2" FontSize="20" ToolTip="Previous picture"/>
                <Button x:Name="GNext" Style="{StaticResource BtnQuiet}" Content="&#x203A;" Background="#C0061211" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="6,0" Padding="10,2" FontSize="20" ToolTip="Next picture"/>
                <Border x:Name="GCountBox" HorizontalAlignment="Right" VerticalAlignment="Bottom" Background="#C0061211" CornerRadius="2" Padding="7,1" Margin="6">
                  <TextBlock x:Name="GCount" FontSize="11" Foreground="#C9D6D1"/>
                </Border>
              </Grid>
            </Border>
            <TextBlock x:Name="DName" FontFamily="Georgia" FontSize="22" FontWeight="Bold" Foreground="#FFE7A6" Margin="0,12,0,0" TextWrapping="Wrap"/>
            <TextBlock x:Name="DMeta" Foreground="{StaticResource Teal}" FontSize="12" Margin="0,2,0,0"/>
            <TextBlock x:Name="DStatus" FontWeight="SemiBold" Margin="0,8,0,0" TextWrapping="Wrap"/>
            <WrapPanel Margin="0,12,0,0">
              <Button x:Name="DMain" Style="{StaticResource BtnGold}" Margin="0,0,8,6" Padding="18,7"/>
              <Button x:Name="DToggle" Style="{StaticResource Btn}" Content="Switch off" Margin="0,0,8,6" ToolTip="Turn this mod off without removing it"/>
              <Button x:Name="DRepair" Style="{StaticResource BtnQuiet}" Content="Repair" Margin="0,0,8,6" ToolTip="Download and install this mod again, if something seems broken"/>
              <Button x:Name="DRemove" Style="{StaticResource BtnQuiet}" Content="Uninstall" Margin="0,0,8,6" ToolTip="Remove this mod and everything it added"/>
            </WrapPanel>
            <TextBlock x:Name="DTag" Foreground="{StaticResource Gold}" FontStyle="Italic" Margin="0,8,0,0" TextWrapping="Wrap"/>
            <TextBlock x:Name="DDesc" Foreground="#C9D6D1" Margin="0,8,0,0" TextWrapping="Wrap" LineHeight="19"/>
            <TextBlock x:Name="DGuideTitle" Text="HOW TO GET IT IN GAME" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="0,14,0,2"/>
            <TextBlock x:Name="DGuide" Foreground="#C9D6D1" TextWrapping="Wrap" LineHeight="19"/>
            <TextBlock x:Name="DKeysTitle" Text="KEYS" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="0,14,0,2"/>
            <Grid x:Name="DKeys"><Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions></Grid>
            <TextBlock x:Name="DNewTitle" Text="WHAT'S NEW" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="0,14,0,2"/>
            <TextBlock x:Name="DNew" Foreground="#C9D6D1" TextWrapping="Wrap" LineHeight="19"/>
            <Button x:Name="DPage" Style="{StaticResource BtnQuiet}" Content="More about this mod on GitHub" HorizontalAlignment="Left" Margin="0,14,0,0"/>
          </StackPanel>
        </ScrollViewer>
      </Border>
    </Grid>

    <!-- footer -->
    <Border Grid.Row="2" Background="#061211" BorderBrush="{StaticResource GoldDim}" BorderThickness="0,1,0,0">
      <StackPanel>
        <Grid Margin="14,10,14,10">
          <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <StackPanel Orientation="Horizontal">
            <Button x:Name="BtnSelected" Style="{StaticResource BtnGold}" Margin="0,0,8,0" Visibility="Collapsed"/>
            <Button x:Name="BtnUpdateAll" Style="{StaticResource BtnGold}" Content="Update all" Margin="0,0,8,0" Visibility="Collapsed"/>
            <Button x:Name="BtnAll" Style="{StaticResource BtnQuiet}" Content="Switch all off" Margin="0,0,8,0" ToolTip="Switch every Blacksmith mod off (to play without them) or back on. Nothing is uninstalled."/>
            <Button x:Name="BtnRefresh" Style="{StaticResource BtnQuiet}" Content="Refresh" Margin="0,0,8,0" ToolTip="Read the mod list again (F5)"/>
            <Button x:Name="BtnLog" Style="{StaticResource BtnQuiet}" Content="Show log" ToolTip="Show what the Mod Manager did, step by step"/>
          </StackPanel>
          <StackPanel Grid.Column="1" Margin="18,0,18,0" VerticalAlignment="Center">
            <TextBlock x:Name="StatusText" Foreground="{StaticResource Dim}" TextTrimming="CharacterEllipsis"/>
            <ProgressBar x:Name="Bar" Height="5" Margin="0,5,0,0" Minimum="0" Maximum="1" Background="#0D2221" Foreground="#D9B25F" BorderThickness="0" Visibility="Hidden"/>
          </StackPanel>
          <Button x:Name="BtnPlay" Grid.Column="2" Style="{StaticResource BtnPlay}" Content="&#9654;  Play Queen's Domain" Padding="22,9"/>
        </Grid>
        <TextBox x:Name="LogBox" Height="150" Margin="14,0,14,12" Background="#040D0C" Foreground="#9DB5AF" BorderBrush="#1D403D" FontFamily="Consolas" FontSize="12"
                 IsReadOnly="True" VerticalScrollBarVisibility="Auto" TextWrapping="Wrap" Visibility="Collapsed"/>
      </StackPanel>
    </Border>
  </Grid>
</Window>
'@

$cardXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        x:Name="Root" Background="#123230" BorderBrush="#1F4F4B" BorderThickness="1" CornerRadius="2" Margin="0,0,6,8" Cursor="Hand">
  <Grid>
    <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
    <CheckBox x:Name="Chk" Style="{DynamicResource Tick}" VerticalAlignment="Center" Margin="12,0,4,0" ToolTip="Tick several mods to install or update them in one go"/>
    <Border Grid.Column="1" Width="150" Height="84" Margin="0,10,0,10" BorderBrush="#8C6B2C" BorderThickness="1" Background="#061211">
      <Image x:Name="Thumb" Stretch="UniformToFill"/>
    </Border>
    <StackPanel Grid.Column="2" Margin="14,10,10,10" VerticalAlignment="Center">
      <StackPanel Orientation="Horizontal">
        <TextBlock x:Name="NameT" FontFamily="Georgia" FontSize="18" FontWeight="Bold" Foreground="#FFE7A6"/>
        <TextBlock x:Name="VerT" Foreground="#7FA39C" Margin="10,0,0,2" VerticalAlignment="Bottom"/>
      </StackPanel>
      <TextBlock x:Name="TagT" Foreground="#C9D6D1" Margin="0,4,0,0" TextWrapping="Wrap"/>
      <Border x:Name="Pill" CornerRadius="9" Padding="9,2" Margin="0,8,0,0" HorizontalAlignment="Left" Background="#0D2221">
        <TextBlock x:Name="PillT" FontSize="11.5" FontWeight="SemiBold"/>
      </Border>
    </StackPanel>
    <StackPanel Grid.Column="3" Margin="0,0,14,0" VerticalAlignment="Center" Width="118">
      <Button x:Name="BtnMain" Style="{DynamicResource BtnGold}" Margin="0,2"/>
      <StackPanel x:Name="SwitchRow" Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,6,0,2">
        <TextBlock x:Name="SwitchT" Foreground="#93A8A2" VerticalAlignment="Center" Margin="0,0,8,0" FontSize="12"/>
        <ToggleButton x:Name="Switch" Style="{DynamicResource Switch}" ToolTip="Switch this mod on or off. It stays installed."/>
      </StackPanel>
    </StackPanel>
  </Grid>
</Border>
'@

trap {
    $msg = "The Mod Manager hit a problem and has to close:`n`n" + $_.Exception.Message + "`n`n" + $_.InvocationInfo.PositionMessage
    try { Write-Log ("CRASH: " + $msg) } catch {}
    if ($Snapshot -or $Test) { Write-Host $msg; exit 1 }           # a test run must never wait on a message box
    try { [System.Windows.MessageBox]::Show($msg, "Queen's Domain Blacksmith", "OK", "Error") | Out-Null } catch {}
    exit 1
}
$win = [Windows.Markup.XamlReader]::Parse($xaml)
$ui = @{}
foreach ($n in "HeaderImage", "HeaderText", "VersionText", "BtnSelfUpdate", "BtnBackup", "ChkAutoBackup", "BtnFromFile", "BtnSupport", "BtnFolder", "BtnSaves", "BtnShots",
               "BtnGameLog", "BtnBrowse", "BtnBrowse2", "GameText", "LoaderText", "Avatar", "NavLibrary", "NavCategories", "ListTitle", "SearchHint", "SearchBox", "NoGame",
               "Notice", "NoticeText", "NoticeAction", "NoticeClose", "Loading", "Cards", "OtherText", "EmptyText", "Details", "DImage", "GPrev", "GNext", "GCount", "GCountBox",
               "DName", "DMeta", "DStatus", "DMain", "DToggle", "DRepair", "DRemove", "DTag", "DDesc", "DGuideTitle", "DGuide", "DKeysTitle", "DKeys", "DNewTitle", "DNew", "DPage",
               "BtnSelected", "BtnUpdateAll", "BtnAll", "BtnRefresh", "BtnLog", "StatusText", "Bar", "BtnPlay", "LogBox") {
    $ui[$n] = $win.FindName($n)
    if (-not $ui[$n]) { throw "The window is missing a part: $n" }
}

$state = @{ game = ""; data = $null; rows = @(); filter = "all"; selected = $null; busy = $false; other = @(); images = @{}; gallery = @(); gIndex = 0
            noticeAction = $null; backedUp = $false; gameRunning = $false; launchedAt = $null }
$conv = New-Object System.Windows.Media.BrushConverter
function Brush([string]$hex) { return $conv.ConvertFromString($hex) }
function Load-Image([string]$file) {                 # a local picture file -> something an Image can show (the file is not kept open)
    if (-not $file -or -not (Test-Path $file)) { return $null }
    if ($state.images.ContainsKey($file)) { return $state.images[$file] }
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit(); $bmp.CacheOption = "OnLoad"; $bmp.UriSource = [Uri]$file; $bmp.EndInit(); $bmp.Freeze()
        $state.images[$file] = $bmp
        return $bmp
    } catch { return $null }
}
$script:Pump = { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action] { }, [System.Windows.Threading.DispatcherPriority]::Background) }
$script:Progress = {
    param($fraction, $text)
    $ui.Bar.Visibility = "Visible"; $ui.Bar.Value = [double]$fraction
    if ($text) { $ui.StatusText.Text = $text }
}
function Say([string]$t) { Write-Log $t; $ui.LogBox.AppendText($t + "`r`n"); $ui.LogBox.ScrollToEnd(); & $script:Pump }
function Set-Status([string]$t) { $ui.StatusText.Text = $t }
function Show-Log { $ui.LogBox.Visibility = "Visible"; $ui.BtnLog.Content = "Hide log" }
function Show-Notice([string]$kind, [string]$text, [string]$actionText = "", [scriptblock]$action = $null) {      # the message strip above the list
    $c = switch ($kind) {
        "success" { @("#143A28", "#3E9A6A", "#CFF5DC") }
        "warn" { @("#3A2A12", "#C4903A", "#FFE3B0") }
        default { @("#123230", "#2C5753", "#E9E2D0") }
    }
    $ui.Notice.Background = Brush $c[0]; $ui.Notice.BorderBrush = Brush $c[1]; $ui.NoticeText.Foreground = Brush $c[2]
    $ui.NoticeText.Text = $text
    $state.noticeAction = $action
    $ui.NoticeAction.Content = $actionText
    $ui.NoticeAction.Visibility = $(if ($actionText -and $action) { "Visible" } else { "Collapsed" })
    $ui.Notice.Visibility = "Visible"
}
function Hide-Notice { $ui.Notice.Visibility = "Collapsed"; $state.noticeAction = $null }
function Launch-Game {
    if (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue) { Set-Status "Queen's Domain is already running."; return }
    Set-Status "Starting Queen's Domain through Steam..."
    $state.launchedAt = Get-Date
    $ui.BtnPlay.Content = "Starting..."; $ui.BtnPlay.IsEnabled = $false
    Start-Process "steam://rungameid/1799840"
}

function Get-Pill([string]$st) {
    switch ($st) {
        "ok" { return @{ text = "Installed"; fore = "#8FE3A6"; back = "#143A28" } }
        "update" { return @{ text = "Update available"; fore = "#FFE7A6"; back = "#4A3A12" } }
        "off" { return @{ text = "Switched off"; fore = "#E0B98A"; back = "#3A2A18" } }
        default { return @{ text = "Not installed"; fore = "#93A8A2"; back = "#0D2221" } }
    }
}
function Update-Batch {                                 # the "ticked" button only exists while something is ticked
    $n = @($state.rows | Where-Object { $_.chk.IsChecked }).Count
    $ui.BtnSelected.Visibility = $(if ($n -gt 0) { "Visible" } else { "Collapsed" })
    $ui.BtnSelected.Content = "Install / update $n ticked"
}
function Show-GalleryImage {
    $n = $state.gallery.Count
    $ui.GPrev.Visibility = $(if ($n -gt 1) { "Visible" } else { "Collapsed" }); $ui.GNext.Visibility = $ui.GPrev.Visibility; $ui.GCountBox.Visibility = $ui.GPrev.Visibility
    if ($n -eq 0) { $ui.DImage.Source = $null; return }
    $state.gIndex = (($state.gIndex % $n) + $n) % $n
    $ui.GCount.Text = ("{0} / {1}" -f ($state.gIndex + 1), $n)
    $r = $state.selected
    $img = Load-Image (Get-Asset $state.gallery[$state.gIndex] "$($r.entry.build)")
    if ($img) { $ui.DImage.Source = $img } elseif ($r.image) { $ui.DImage.Source = $r.image }
}
function Show-Details($r) {
    $changed = $state.selected -ne $r
    $state.selected = $r
    foreach ($x in $state.rows) { $x.root.BorderBrush = Brush $(if ($x -eq $r) { "#D9B25F" } else { "#1F4F4B" }) }
    if (-not $r) { $ui.Details.Visibility = "Hidden"; return }
    $ui.Details.Visibility = "Visible"
    $e = $r.entry
    if ($changed) {
        $state.gallery = @($e.gallery | Where-Object { $_ }); if ($state.gallery.Count -eq 0 -and $e.image) { $state.gallery = @($e.image) }
        $state.gIndex = 0
        Show-GalleryImage
    }
    $ui.DName.Text = $e.name
    $cat = @($state.data.categories | Where-Object { $_.id -eq $e.category })[0]
    $ui.DMeta.Text = ("{0}   -   v{1}   -   {2:N1} MB" -f $(if ($cat) { $cat.title } else { $e.category }), $e.version, ($e.size / 1MB))
    $p = Get-Pill $r.state
    $ui.DStatus.Text = $r.statusText; $ui.DStatus.Foreground = Brush $p.fore
    $ui.DTag.Text = $e.tagline; $ui.DDesc.Text = $e.description
    # buttons: one gold button for the thing you most likely want, quiet ones for the rest
    $main = switch ($r.state) { "none" { "Install" } "update" { "Update to " + $e.version } "off" { "Switch on" } default { "" } }
    $ui.DMain.Content = $main; $ui.DMain.Visibility = $(if ($main) { "Visible" } else { "Collapsed" })
    $ui.DToggle.Visibility = $(if ($r.state -eq "ok" -or $r.state -eq "update") { "Visible" } else { "Collapsed" })
    $ui.DRepair.Visibility = $(if ($r.state -eq "ok" -or $r.state -eq "off") { "Visible" } else { "Collapsed" })
    $ui.DRemove.Visibility = $(if ($r.state -eq "none") { "Collapsed" } else { "Visible" })
    # how to get it, keys, what's new
    $bullet = [string][char]0x2022 + " "
    $guide = @($e.guide | Where-Object { $_ })
    $ui.DGuide.Text = ($guide | ForEach-Object { $bullet + $_ }) -join "`n"
    $ui.DGuideTitle.Visibility = $(if ($guide.Count) { "Visible" } else { "Collapsed" }); $ui.DGuide.Visibility = $ui.DGuideTitle.Visibility
    $ui.DKeys.Children.Clear(); $ui.DKeys.RowDefinitions.Clear()
    $keys = @($e.keys | Where-Object { $_ }); $i = 0
    foreach ($k in $keys) {
        [void]$ui.DKeys.RowDefinitions.Add((New-Object System.Windows.Controls.RowDefinition))
        $a = New-Object System.Windows.Controls.TextBlock; $a.Text = $k.key; $a.FontWeight = "SemiBold"; $a.Foreground = Brush "#FFE7A6"; $a.Margin = "0,2,12,2"
        $b = New-Object System.Windows.Controls.TextBlock; $b.Text = $k.does; $b.TextWrapping = "Wrap"; $b.Foreground = Brush "#C9D6D1"; $b.Margin = "0,2,0,2"
        [System.Windows.Controls.Grid]::SetRow($a, $i); [System.Windows.Controls.Grid]::SetRow($b, $i); [System.Windows.Controls.Grid]::SetColumn($b, 1)
        [void]$ui.DKeys.Children.Add($a); [void]$ui.DKeys.Children.Add($b); $i++
    }
    $ui.DKeysTitle.Visibility = $(if ($keys.Count) { "Visible" } else { "Collapsed" }); $ui.DKeys.Visibility = $ui.DKeysTitle.Visibility
    $news = @($e.changes | Where-Object { $_ })
    $ui.DNew.Text = ($news | ForEach-Object { $bullet + $_ }) -join "`n"
    $ui.DNewTitle.Visibility = $(if ($news.Count) { "Visible" } else { "Collapsed" }); $ui.DNew.Visibility = $ui.DNewTitle.Visibility
}
function Refresh-Rows {                            # re-read what is installed and repaint every card
    foreach ($r in $state.rows) {
        $s = Get-Status $r.entry $state.game
        $r.state = $s.state; $r.statusText = $s.text
        $p = Get-Pill $s.state
        $r.pillT.Text = $p.text; $r.pillT.Foreground = Brush $p.fore; $r.pill.Background = Brush $p.back
        $main = switch ($s.state) { "none" { "Install" } "update" { "Update" } default { "" } }
        $r.main.Content = $main; $r.main.Visibility = $(if ($main) { "Visible" } else { "Collapsed" })
        $r.switchRow.Visibility = $(if ($s.state -eq "none") { "Collapsed" } else { "Visible" })
        $r.switch.IsChecked = ($s.state -ne "off")
        $r.switchT.Text = $(if ($s.state -eq "off") { "Off" } else { "On" })
        $r.root.Opacity = $(if ($s.state -eq "off") { 0.75 } else { 1 })
    }
}
function Apply-Filter {
    $q = $ui.SearchBox.Text.Trim().ToLower()
    $shown = 0
    $isOther = $state.filter -eq "other"
    $ui.OtherText.Visibility = $(if ($isOther) { "Visible" } else { "Collapsed" })
    if ($isOther) {
        foreach ($r in $state.rows) { $r.root.Visibility = "Collapsed" }
        $ui.EmptyText.Visibility = "Collapsed"
        $ui.OtherText.Text = if ($state.other.Count) {
            "These mods are in your game folder but were not installed by the Blacksmith. They are shown so you know what else is loaded; the Mod Manager never changes them.`n`n" + ($state.other -join "`n")
        } else { "No other mods found in your game folder." }
        return
    }
    foreach ($r in $state.rows) {
        $e = $r.entry
        $in = switch ($state.filter) {
            "all" { $true }
            "installed" { $r.state -ne "none" }
            "updates" { $r.state -eq "update" }
            default { $e.category -eq $state.filter }
        }
        if ($in -and $q) { $in = ("$($e.name) $($e.tagline) $($e.description)".ToLower().Contains($q)) }
        $r.root.Visibility = $(if ($in) { "Visible" } else { "Collapsed" })
        if ($in) { $shown++ }
    }
    $ui.EmptyText.Visibility = $(if ($shown -eq 0 -and $state.data) { "Visible" } else { "Collapsed" })
    $ui.EmptyText.Text = switch ($state.filter) {
        "installed" { "No mods installed yet. Pick one under All mods and press Install." }
        "updates" { "Everything you have installed is up to date." }
        default { if ($q) { "Nothing matches your search." } else { "Nothing on this shelf yet. New mods show up here by themselves." } }
    }
}
function New-Nav([string]$key, [string]$title, [int]$count, $panel, [bool]$strong = $false) {
    $rb = New-Object System.Windows.Controls.RadioButton
    $rb.Style = $win.FindResource("Nav"); $rb.GroupName = "nav"; $rb.Tag = @{ key = $key; title = $title }
    $g = New-Object System.Windows.Controls.DockPanel
    $c = New-Object System.Windows.Controls.TextBlock; $c.Text = "$count"; $c.FontSize = 11.5; $c.VerticalAlignment = "Center"
    $c.Foreground = Brush $(if ($strong -and $count -gt 0) { "#FFE7A6" } else { "#7FA39C" }); if ($strong -and $count -gt 0) { $c.FontWeight = "Bold" }
    [System.Windows.Controls.DockPanel]::SetDock($c, "Right")
    $t = New-Object System.Windows.Controls.TextBlock; $t.Text = $title
    [void]$g.Children.Add($c); [void]$g.Children.Add($t)
    $rb.Content = $g
    if ($state.filter -eq $key) { $rb.IsChecked = $true }
    $rb.Add_Checked({ param($s, $e) $state.filter = $s.Tag.key; $ui.ListTitle.Text = $s.Tag.title; Apply-Filter })
    [void]$panel.Children.Add($rb)
}
function Build-Nav {
    $ui.NavLibrary.Children.Clear(); $ui.NavCategories.Children.Clear()
    $rows = $state.rows
    New-Nav "all" "All mods" $rows.Count $ui.NavLibrary
    New-Nav "installed" "Installed" @($rows | Where-Object { $_.state -ne "none" }).Count $ui.NavLibrary
    New-Nav "updates" "Updates" @($rows | Where-Object { $_.state -eq "update" }).Count $ui.NavLibrary $true
    New-Nav "other" "Other mods found" $state.other.Count $ui.NavLibrary
    foreach ($cat in @($state.data.categories)) { New-Nav $cat.id $cat.title @($rows | Where-Object { $_.entry.category -eq $cat.id }).Count $ui.NavCategories }
}
function Refresh-All {
    $valid = Test-Game $state.game
    $ui.NoGame.Visibility = $(if ($valid) { "Collapsed" } else { "Visible" })
    $ui.GameText.Text = $(if ($valid) { "Game: " + $state.game } else { "Game folder not set." })
    $ui.GameText.ToolTip = $(if ($valid) { $state.game } else { $null })
    $ui.LoaderText.Text = Get-LoaderInfo $state.game
    Refresh-Rows
    $state.other = @(Get-OtherMods $state.game)
    if ($state.data) { Build-Nav }
    Apply-Filter
    $n = @($state.rows | Where-Object { $_.state -eq "update" }).Count
    $ui.BtnUpdateAll.Content = "Update all ($n)"
    $ui.BtnUpdateAll.Visibility = $(if ($n -gt 0) { "Visible" } else { "Collapsed" })
    $onRows = @($state.rows | Where-Object { $_.state -eq "ok" -or $_.state -eq "update" }); $offRows = @($state.rows | Where-Object { $_.state -eq "off" })
    $ui.BtnAll.Content = $(if ($onRows.Count -eq 0 -and $offRows.Count -gt 0) { "Switch all on" } else { "Switch all off" })
    $ui.BtnAll.Visibility = $(if (($onRows.Count + $offRows.Count) -gt 0) { "Visible" } else { "Collapsed" })
    Update-Batch
    Show-Details $state.selected
}
function Build-Cards {
    $ui.Cards.Children.Clear(); $state.rows = @()
    $order = @{}; $i = 0
    foreach ($c in @($state.data.categories)) { $order[$c.id] = $i; $i++ }
    foreach ($e in @($state.data.mods | Sort-Object { if ($order.ContainsKey($_.category)) { $order[$_.category] } else { 99 } }, name)) {
        $card = [Windows.Markup.XamlReader]::Parse($cardXaml)
        $r = @{ entry = $e; root = $card; chk = $card.FindName("Chk"); pill = $card.FindName("Pill"); pillT = $card.FindName("PillT"); thumb = $card.FindName("Thumb")
                main = $card.FindName("BtnMain"); switch = $card.FindName("Switch"); switchRow = $card.FindName("SwitchRow"); switchT = $card.FindName("SwitchT")
                state = "none"; statusText = ""; image = $null }
        $card.FindName("NameT").Text = $e.name
        $card.FindName("VerT").Text = "v" + $e.version
        $card.FindName("TagT").Text = $e.tagline
        $card.Tag = $r; $r.main.Tag = $r; $r.switch.Tag = $r
        $card.Add_MouseLeftButtonUp({ param($s, $a) Show-Details $s.Tag })
        $card.Add_MouseEnter({ param($s, $a) $s.Background = Brush "#184240" })
        $card.Add_MouseLeave({ param($s, $a) $s.Background = Brush "#123230" })
        $r.main.Add_Click({ param($s, $a) $a.Handled = $true; Show-Details $s.Tag; Run-Job @($s.Tag) "install" })
        $r.switch.Add_Click({ param($s, $a) $a.Handled = $true; Show-Details $s.Tag; Run-Job @($s.Tag) $(if ($s.IsChecked) { "enable" } else { "disable" }); Refresh-Rows })
        $r.chk.Add_Checked({ Update-Batch }); $r.chk.Add_Unchecked({ Update-Batch })
        [void]$ui.Cards.Children.Add($card)
        $state.rows += $r
    }
}
function Fill-Thumbs {                              # after the list is on screen, so slow pictures never hold it up
    foreach ($r in $state.rows) {
        $rel = if ($r.entry.thumb) { $r.entry.thumb } else { $r.entry.image }
        $r.image = Load-Image (Get-Asset $rel "$($r.entry.build)")
        $r.thumb.Source = $r.image
    }
}
function Load-Catalog {
    if ($state.busy) { return }
    $state.busy = $true
    $first = -not $state.data
    if ($first) { $ui.Loading.Visibility = "Visible" }
    Set-Status "Reading the mod list..."; & $script:Pump
    try {
        $state.data = Read-Catalog
        $keep = if ($state.selected) { $state.selected.entry.id } else { "" }
        $state.selected = $null
        Build-Cards
        $ui.Loading.Visibility = "Collapsed"
        Refresh-All
        & $script:Pump
        Fill-Thumbs
        $pick = @($state.rows | Where-Object { $_.entry.id -eq $keep })[0]
        if (-not $pick -and $state.rows.Count -gt 0) { $pick = $state.rows[0] }
        Show-Details $pick
        Set-Status ("{0} mod(s) on the shelves." -f $state.rows.Count)
        Say ("Catalogue loaded: " + $state.rows.Count + " mod(s)." + $(if ($script:Offline) { " (offline copy)" } else { "" }))
        if ($script:Offline) { Show-Notice "warn" "No internet, so this is the mod list from last time. Mods you already have can still be switched on, off or removed." "Try again" { Load-Catalog } }
        elseif ($ui.NoticeText.Text -like "No internet*") { Hide-Notice }
        $newer = $state.data.manager -and (Compare-Ver "$($state.data.manager.version)" $AppVersion) -gt 0
        $ui.BtnSelfUpdate.Visibility = $(if ($newer) { "Visible" } else { "Collapsed" })
        if ($newer) {
            $ui.BtnSelfUpdate.Content = "Update Mod Manager to " + $state.data.manager.version
            Say ("A newer Mod Manager is out (" + $state.data.manager.version + ", you have " + $AppVersion + ").")
        }
        if (-not $script:Offline -and -not $script:Settings.tipSeen -and @($state.rows | Where-Object { $_.state -ne "none" }).Count -eq 0 -and (Test-Game $state.game)) {
            Show-Notice "info" "Welcome. Press Install on a mod, then Play Queen's Domain. Your saves are backed up by themselves before anything is changed." "Got it" { Set-Setting "tipSeen" $true; Hide-Notice }
        }
    } catch {
        $ui.Loading.Visibility = "Collapsed"
        $why = Get-FriendlyError $_.Exception.Message
        Say ("Could not load the mod list: " + $why)
        Set-Status "Could not load the mod list."
        Show-Notice "warn" ("Could not load the mod list. " + $why) "Try again" { Load-Catalog }
    } finally { $state.busy = $false }
}
function Choose-Game {
    if ($state.busy) { return }
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = "Pick the QueensDomain folder (inside steamapps\common)"
    if ($d.ShowDialog() -eq "OK") {
        $pick = $d.SelectedPath.TrimEnd("\")
        # people often pick the folder one level too deep or too shallow: accept those too
        foreach ($try in $pick, (Split-Path -Parent $pick), (Join-Path $pick "QueensDomain"), (Join-Path $pick "steamapps\common\QueensDomain")) {
            if ($try -and (Test-Game $try)) { $state.game = $try; Set-Setting "gameDir" $try; Refresh-All; Set-Status "Game folder set."; return }
        }
        Set-Status "That folder is not Queen's Domain (the game program is not in it)."
    }
}
function Run-Job($rows, [string]$mode) {          # install / repair / enable / disable / uninstall for a list of rows
    if ($state.busy) { Set-Status "One thing at a time: wait for the current job to finish."; return }
    $rows = @($rows)
    if ($rows.Count -eq 0 -or -not $mode) { return }
    if (-not (Test-Game $state.game)) { Set-Status "Choose the Queen's Domain game folder first."; return }
    if (-not $Test -and (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue)) {
        Show-Notice "warn" "Queen's Domain is running. Close the game, then try again: mods cannot be changed while it is open."
        return
    }
    if ($mode -eq "uninstall") {
        $names = ($rows | ForEach-Object { $_.entry.name }) -join ", "
        if (-not $Snapshot -and [System.Windows.MessageBox]::Show($win, "Uninstall $names ?`n`nA save that still holds an item from this mod may not load correctly without it.", "Uninstall", "OKCancel", "Warning") -ne "OK") { return }
    }
    $state.busy = $true; $win.Cursor = [System.Windows.Input.Cursors]::Wait
    Hide-Notice
    $done = @(); $failed = @(); $before = @{}
    try {
        if ($script:CanAutoBackup -and $script:Settings.autoBackup -and -not $state.backedUp -and ($mode -eq "install" -or $mode -eq "uninstall")) {
            & $script:Progress 0 "Backing up your saves first..."
            try { if (Backup-Saves ${function:Say} $true) { $state.backedUp = $true } } catch { Say ("The automatic save backup did not work: " + $_.Exception.Message) }
        }
        foreach ($r in $rows) {
            $e = $r.entry; $before[$e.id] = $r.state
            $verb = switch ($mode) { "uninstall" { "Removing" } "enable" { "Switching on" } "disable" { "Switching off" } default { if ($r.state -eq "update") { "Updating" } elseif ($r.state -eq "none") { "Installing" } else { "Repairing" } } }
            $r.pillT.Text = "$verb..."; $r.pillT.Foreground = Brush "#FFE7A6"; $r.pill.Background = Brush "#4A3A12"
            & $script:Progress 0 "$verb $($e.name)..."
            Say ""; Say "== $verb $($e.name)"
            $ok = switch ($mode) {
                "uninstall" { Uninstall-Mod $e $state.game ${function:Say} }
                "enable" { Switch-Mod $e $true $state.game ${function:Say} }
                "disable" { Switch-Mod $e $false $state.game ${function:Say} }
                default { Install-Mod $e $state.game ${function:Say} }
            }
            if ($ok) { $done += $r; $r.chk.IsChecked = $false } else { $failed += $r; Say "== NOT done, see above" }
        }
    } finally {
        $state.busy = $false; $win.Cursor = $null; $ui.Bar.Visibility = "Hidden"
        Refresh-All
    }
    if ($failed.Count -gt 0) {
        Set-Status "Not everything worked."
        Show-Notice "warn" (($failed | ForEach-Object { $_.entry.name }) -join ", " + " could not be finished. The log at the bottom says why; nothing was left half-done.")
        Show-Log
        return
    }
    Set-Status ""
    if ($done.Count -eq 1) {
        $e = $done[0].entry; $was = $before[$e.id]
        $hint = @($e.guide | Where-Object { $_ })[0]
        switch ($mode) {
            "uninstall" { Show-Notice "success" "$($e.name) was removed." }
            "enable" { Show-Notice "success" "$($e.name) is switched on." "Play" { Launch-Game } }
            "disable" { Show-Notice "success" "$($e.name) is switched off. It stays installed, so you can switch it on again any time." }
            default {
                $what = if ($was -eq "none") { "is installed." } elseif ($was -eq "update") { "is updated to $($e.version)." } else { "was repaired." }
                Show-Notice "success" ("$($e.name) $what" + $(if ($hint -and $was -eq "none") { "  " + $hint } else { "" })) "Play" { Launch-Game }
            }
        }
    } else {
        Show-Notice "success" ("Done: " + (($done | ForEach-Object { $_.entry.name }) -join ", ") + ".")
    }
}

# ---- wiring ----------------------------------------------------------------------------------------------------------
$ui.VersionText.Text = "Mod Manager " + $AppVersion
$hdr = Join-Path $here "header.png"
if (Test-Path $hdr) { $ui.HeaderImage.Source = Load-Image $hdr; $ui.HeaderText.Visibility = "Collapsed" }
$ico = Join-Path $here "icon.png"                      # the Blacksmith's face: window icon and signature
if (Test-Path $ico) { $face = Load-Image $ico; $win.Icon = $face; $ui.Avatar.Source = $face }
try {                                                  # a dark title bar to match (Windows 10 2004 and later; ignored elsewhere)
    Add-Type -Namespace QB -Name Dwm -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int value, int size);'
    $win.Add_SourceInitialized({ try { $h = (New-Object System.Windows.Interop.WindowInteropHelper $win).Handle; $v = 1; [void][QB.Dwm]::DwmSetWindowAttribute($h, 20, [ref]$v, 4) } catch {} })
} catch {}

$ui.NoticeClose.Add_Click({ if ($ui.NoticeText.Text -like "Welcome*") { Set-Setting "tipSeen" $true }; Hide-Notice })
$ui.NoticeAction.Add_Click({ $a = $state.noticeAction; if ($a) { & $a } })
$ui.SearchBox.Add_TextChanged({ $ui.SearchHint.Visibility = $(if ($ui.SearchBox.Text) { "Collapsed" } else { "Visible" }); Apply-Filter })
$ui.BtnBrowse.Add_Click({ Choose-Game }); $ui.BtnBrowse2.Add_Click({ Choose-Game })
$ui.BtnFolder.Add_Click({ if (Test-Game $state.game) { Start-Process explorer.exe $state.game } else { Set-Status "Choose the game folder first." } })
$ui.BtnSaves.Add_Click({ if (Test-Path $SavesDir) { Start-Process explorer.exe $SavesDir } else { Set-Status "No save folder yet. Play the game once first." } })
$ui.BtnShots.Add_Click({
    $d = Join-Path $env:LOCALAPPDATA "QueensDomain\Saved\Screenshots\WindowsNoEditor"
    if (Test-Path $d) { Start-Process explorer.exe $d } else { Set-Status "No screenshots folder yet." }
})
$ui.BtnGameLog.Add_Click({
    $logs = @((Join-Path $state.game "QueensDomain\Binaries\Win64\UE4SS.log"), (Join-Path $state.game "QueensDomain\Binaries\Win64\ue4ss\UE4SS.log")) | Where-Object { Test-Path $_ }
    if ($logs) { Start-Process notepad.exe ('"' + @($logs)[0] + '"') } else { Set-Status "No game log yet. It is written when the game runs with a script mod." }
})
$ui.BtnBackup.Add_Click({
    if ($state.busy) { return }
    Set-Status "Backing up your saves..."; & $script:Pump
    try {
        $z = Backup-Saves ${function:Say}
        if ($z) { Set-Status ""; $open = { Start-Process explorer.exe ('/select,"' + $z + '"') }.GetNewClosure(); Show-Notice "success" ("Your saves are backed up to " + $z) "Show the file" $open }
        else { Set-Status "No save files found to back up." }
    } catch { Say ("Backup failed: " + $_.Exception.Message); Set-Status "The backup did not work."; Show-Log }
})
$ui.ChkAutoBackup.IsChecked = [bool]$script:Settings.autoBackup
$ui.ChkAutoBackup.Add_Click({ Set-Setting "autoBackup" ([bool]$ui.ChkAutoBackup.IsChecked) })
$ui.BtnSupport.Add_Click({
    if (-not $state.data) { Set-Status "The mod list has not loaded yet."; return }
    try { [System.Windows.Clipboard]::SetText((Get-SupportInfo $state.data $state.game)); Set-Status "Copied. Paste it into your bug report." } catch { Set-Status "Could not reach the clipboard." }
})
$ui.BtnFromFile.Add_Click({
    if ($state.busy) { return }
    if (-not (Test-Game $state.game)) { Set-Status "Choose the Queen's Domain game folder first."; return }
    $d = New-Object Microsoft.Win32.OpenFileDialog
    $d.Filter = "Blacksmith mod zip (*.zip)|*.zip"; $d.Title = "Pick a Queen's Domain Blacksmith mod zip"
    if (-not $d.ShowDialog($win)) { return }
    if ([System.Windows.MessageBox]::Show($win, "Install this file?`n`n" + $d.FileName + "`n`nOnly install mod zips you got from the Blacksmith's own GitHub page. A mod zip runs an installer on your PC.", "Install from a file", "OKCancel", "Warning") -ne "OK") { return }
    if (-not $Test -and (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue)) { Show-Notice "warn" "Queen's Domain is running. Close the game, then try again."; return }
    $state.busy = $true; $win.Cursor = [System.Windows.Input.Cursors]::Wait
    try { $ok = Install-ModFile $d.FileName $state.game ${function:Say} } finally { $state.busy = $false; $win.Cursor = $null }
    Refresh-All
    if ($ok) { Show-Notice "success" "Installed from the file." "Play" { Launch-Game } } else { Show-Notice "warn" "That file could not be installed. The log at the bottom says why."; Show-Log }
})
$ui.BtnRefresh.Add_Click({ Load-Catalog })
$ui.BtnLog.Add_Click({
    $show = $ui.LogBox.Visibility -ne "Visible"
    $ui.LogBox.Visibility = $(if ($show) { "Visible" } else { "Collapsed" }); $ui.BtnLog.Content = $(if ($show) { "Hide log" } else { "Show log" })
})
$ui.BtnSelected.Add_Click({ Run-Job @($state.rows | Where-Object { $_.chk.IsChecked }) "install" })
$ui.BtnUpdateAll.Add_Click({ Run-Job @($state.rows | Where-Object { $_.state -eq "update" }) "install" })
$ui.BtnAll.Add_Click({
    $onRows = @($state.rows | Where-Object { $_.state -eq "ok" -or $_.state -eq "update" })
    if ($onRows.Count -gt 0) { Run-Job $onRows "disable" } else { Run-Job @($state.rows | Where-Object { $_.state -eq "off" }) "enable" }
})
$ui.DMain.Add_Click({ $r = $state.selected; if ($r) { Run-Job @($r) $(if ($r.state -eq "off") { "enable" } else { "install" }) } })
$ui.DToggle.Add_Click({ if ($state.selected) { Run-Job @($state.selected) "disable" } })
$ui.DRepair.Add_Click({ if ($state.selected) { Run-Job @($state.selected) "install" } })
$ui.DRemove.Add_Click({ if ($state.selected) { Run-Job @($state.selected) "uninstall" } })
$ui.DPage.Add_Click({ if ($state.selected) { Start-Process ("https://github.com/$Repo/blob/$Branch/" + $state.selected.entry.page) } })
$ui.GPrev.Add_Click({ $state.gIndex--; Show-GalleryImage }); $ui.GNext.Add_Click({ $state.gIndex++; Show-GalleryImage })
$ui.BtnPlay.Add_Click({ Launch-Game })
$ui.BtnSelfUpdate.Add_Click({
    if ($state.busy) { return }
    Set-Status "Updating the Mod Manager..."; & $script:Pump
    if (Update-Manager ${function:Say}) {
        Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $here "QueensBlacksmith.ps1") + '"') -WindowStyle Hidden
        $win.Close()
    } else { Show-Notice "warn" "The Mod Manager could not update itself. The log at the bottom says why."; Show-Log }
})
$win.Add_KeyDown({
    param($s, $e)
    if ($e.Key -eq "F5") { Load-Catalog; $e.Handled = $true }
    elseif ($e.Key -eq "F" -and [System.Windows.Input.Keyboard]::Modifiers -eq "Control") { [void]$ui.SearchBox.Focus(); $ui.SearchBox.SelectAll(); $e.Handled = $true }
    elseif ($e.Key -eq "Escape" -and $ui.SearchBox.Text) { $ui.SearchBox.Text = ""; $e.Handled = $true }
})

# the Play button knows whether the game is running
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromSeconds(2)
$timer.Add_Tick({
    $running = [bool](Get-Process "QueensDomain*" -ErrorAction SilentlyContinue)
    $starting = $state.launchedAt -and -not $running -and ((Get-Date) - $state.launchedAt).TotalSeconds -lt 25
    if ($running) { $state.launchedAt = $null }
    $ui.BtnPlay.IsEnabled = -not ($running -or $starting)
    $ui.BtnPlay.Content = $(if ($running) { "Queen's Domain is running" } elseif ($starting) { "Starting..." } else { [string][char]0x25B6 + "  Play Queen's Domain" })
    if ($running -ne $state.gameRunning) { $state.gameRunning = $running; if ($running) { Set-Status "The game is running. Mods can be changed again after you close it." } elseif ($ui.StatusText.Text -like "The game is running*" -or $ui.StatusText.Text -like "Starting Queen*") { Set-Status "" } }
})
$timer.Start()

# remember the window's size and place
$w = $script:Settings.window
if ($w -and -not $Snapshot -and -not $Test) {
    try {
        $vl = [System.Windows.SystemParameters]::VirtualScreenLeft; $vt = [System.Windows.SystemParameters]::VirtualScreenTop
        $vw = [System.Windows.SystemParameters]::VirtualScreenWidth; $vh = [System.Windows.SystemParameters]::VirtualScreenHeight
        if ($w.width -ge $win.MinWidth -and $w.height -ge $win.MinHeight -and $w.left -ge $vl -and $w.top -ge $vt -and ($w.left + 200) -le ($vl + $vw) -and ($w.top + 100) -le ($vt + $vh)) {
            $win.WindowStartupLocation = "Manual"; $win.Left = $w.left; $win.Top = $w.top; $win.Width = $w.width; $win.Height = $w.height
        }
        if ($w.maximized) { $win.WindowState = "Maximized" }
    } catch {}
}
$win.Add_Closing({
    param($s, $e)
    if ($state.busy) { $e.Cancel = $true; Set-Status "Wait a moment: a job is still running."; return }
    if (-not $Snapshot -and -not $Test) {
        $b = $win.RestoreBounds
        Set-Setting "window" ([pscustomobject]@{ left = [int]$b.Left; top = [int]$b.Top; width = [int]$b.Width; height = [int]$b.Height; maximized = ($win.WindowState -eq "Maximized") })
    }
})

# old leftovers from earlier runs (a crash can leave a download behind)
try { $tmpRoot = Join-Path ([IO.Path]::GetTempPath()) "QueensBlacksmith"; if (Test-Path $tmpRoot) { Get-ChildItem $tmpRoot | Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-1) } | Remove-Item -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue } } catch {}

$state.game = if ($GameDir) { $GameDir.TrimEnd("\") } else { $saved = "$($script:Settings.gameDir)"; if (Test-Game $saved) { $saved } else { Find-Game } }
if (-not $GameDir -and (Test-Game $state.game) -and "$($script:Settings.gameDir)" -ne $state.game) { Set-Setting "gameDir" $state.game }
Write-Log ("---- Mod Manager " + $AppVersion + " started")
$win.Add_ContentRendered({
    Load-Catalog
    if (-not (Test-Game $state.game)) { Set-Status "Choose the Queen's Domain game folder to begin." }
    if ($Auto -and $state.rows.Count -gt 0) { Run-Job @($state.rows[0]) $Auto }          # test hook: press a button by itself
    if ($Snapshot) {
        & $script:Pump; Start-Sleep -Milliseconds 300; & $script:Pump
        $root = $win.Content
        $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap([int]$root.ActualWidth, [int]$root.ActualHeight, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
        $rtb.Render($root)
        $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
        $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
        $fs = [IO.File]::Create($Snapshot); $enc.Save($fs); $fs.Close()
        $win.Close()
    }
})
[void]$win.ShowDialog()
$timer.Stop()
