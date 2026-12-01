# Queen's Domain Blacksmith - Mod Manager.
# Browse the mods, install, update, switch on and off, remove, back up your saves and start the game.
# The list of mods is not built into this file: it is read from the catalogue in the GitHub repo every time the app
# starts, so new mods and new sections show up by themselves.
param([string]$Catalog = "", [string]$GameDir = "", [string]$SelfTest = "", [string[]]$Ids = @(), [string]$Snapshot = "",
      [string]$SavesDir = "", [string]$BackupDir = "", [string]$Auto = "", [string]$Zip = "", [switch]$Test)
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"      # the built-in download bar makes web requests many times slower
$AppVersion = "2.2.0"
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
$script:Offline = $false
$StockMods = @("ActorDumperMod", "BPML_GenericFunctions", "BPModLoaderMod", "CheatManagerEnablerMod", "ConsoleCommandsMod", "ConsoleEnablerMod", "Keybinds", "LineTraceMod", "SplitScreenMod", "jsbLuaProfilerMod", "shared")
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}
$script:Pump = { }                       # the window replaces this, so long jobs keep the window alive
$script:Progress = { param($fraction, $text) }

# ---------------------------------------------------------------------------------------------------- core (no window)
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
function Read-Settings { if (Test-Path $SettingsFile) { try { return (Get-Content $SettingsFile -Raw | ConvertFrom-Json) } catch {} }; return [pscustomobject]@{ gameDir = "" } }
function Save-Settings([string]$g) {
    try { New-Item -ItemType Directory -Force (Split-Path -Parent $SettingsFile) | Out-Null; [pscustomobject]@{ gameDir = $g } | ConvertTo-Json | Set-Content -Path $SettingsFile -Encoding ascii } catch {}
}
function Read-Catalog {
    $script:Offline = $false
    if ($Online) {
        try {
            # the time in the address stops GitHub handing back an old copy of the list
            $text = (Invoke-WebRequest -Uri ($Catalog + "?t=" + [DateTime]::UtcNow.Ticks) -UseBasicParsing -TimeoutSec 20).Content
            if ($text -is [byte[]]) { $text = [Text.Encoding]::UTF8.GetString($text) }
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
function Resolve-Asset([string]$rel) {                      # a path in the repo -> something an image control can load
    if (-not $rel) { return "" }
    if ($Online) { return $Raw + $rel }
    return (Join-Path (Split-Path -Parent $Catalog) $rel)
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
            $task = $wc.DownloadFileTaskAsync(($entry.url + "?v=" + $entry.sha256), $zip)        # the checksum in the address makes GitHub serve this exact build, not an older cached one
            while (-not $task.IsCompleted) {
                Start-Sleep -Milliseconds 40
                $got = if (Test-Path $zip) { (Get-Item $zip).Length } else { 0 }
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
    } catch { & $say ("   FAILED: " + $_.Exception.Message); return $false }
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
    } catch { & $say ("   FAILED: " + $_.Exception.Message); return $false }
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
    } catch { & $say ("   FAILED: " + $_.Exception.Message); return $false }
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
    return ($t -join "`r`n")
}
function Switch-Mod($entry, [bool]$on, [string]$g, [scriptblock]$say) { return (Invoke-KeptInstaller $entry $(if ($on) { "enable" } else { "disable" }) $g $say) }
function Backup-Saves([scriptblock]$say) {                 # zips the whole save folder; never changes it
    if (-not (Test-Path $SavesDir) -or -not (Get-ChildItem $SavesDir -Recurse -File -ErrorAction SilentlyContinue)) { & $say "No save files found to back up."; return "" }
    New-Item -ItemType Directory -Force $BackupDir | Out-Null
    $zip = Join-Path $BackupDir ("saves-" + (Get-Date -Format "yyyy-MM-dd_HH-mm-ss") + ".zip")
    Compress-Archive -Path (Join-Path $SavesDir "*") -DestinationPath $zip -CompressionLevel Optimal
    & $say ("Saves backed up to " + $zip)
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
  </Window.Resources>
  <Grid Background="#081615">
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>

    <!-- header -->
    <Border Grid.Row="0" Background="#061211" BorderBrush="{StaticResource Gold}" BorderThickness="0,0,0,2">
      <Grid Height="104">
        <Image x:Name="HeaderImage" Stretch="Uniform" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        <TextBlock x:Name="HeaderText" Text="QUEEN'S DOMAIN BLACKSMITH" FontFamily="Georgia" FontSize="30" FontWeight="Bold" Foreground="{StaticResource Gold}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        <TextBlock x:Name="VersionText" Foreground="#7FA39C" FontSize="11" HorizontalAlignment="Right" VerticalAlignment="Bottom" Margin="0,0,12,6"/>
        <Button x:Name="BtnSelfUpdate" Style="{StaticResource BtnGold}" HorizontalAlignment="Right" VerticalAlignment="Top" Margin="0,10,12,0" Padding="12,5" Visibility="Collapsed"/>
      </Grid>
    </Border>

    <Grid Grid.Row="1">
      <Grid.ColumnDefinitions><ColumnDefinition Width="214"/><ColumnDefinition Width="*"/><ColumnDefinition Width="330"/></Grid.ColumnDefinitions>

      <!-- sidebar -->
      <Border Grid.Column="0" Background="{StaticResource Panel}" BorderBrush="#1D403D" BorderThickness="0,0,1,0">
        <DockPanel LastChildFill="True">
          <StackPanel DockPanel.Dock="Bottom" Margin="12,8,12,12">
            <TextBlock Text="TOOLS" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="4,0,0,4"/>
            <Button x:Name="BtnBackup" Style="{StaticResource BtnQuiet}" Content="Back up my saves" Margin="0,2"/>
            <Button x:Name="BtnFromFile" Style="{StaticResource BtnQuiet}" Content="Install a mod from a file..." Margin="0,2"/>
            <Button x:Name="BtnSupport" Style="{StaticResource BtnQuiet}" Content="Copy info for a bug report" Margin="0,2"/>
            <UniformGrid Columns="4" Margin="0,4,0,0">
              <Button x:Name="BtnFolder" Style="{StaticResource BtnQuiet}" Content="Game" Margin="0,2,2,2" Padding="0,4" FontSize="11" ToolTip="Open the game folder"/>
              <Button x:Name="BtnSaves" Style="{StaticResource BtnQuiet}" Content="Saves" Margin="1,2" Padding="0,4" FontSize="11" ToolTip="Open the save folder"/>
              <Button x:Name="BtnShots" Style="{StaticResource BtnQuiet}" Content="Shots" Margin="1,2" Padding="0,4" FontSize="11" ToolTip="Open the screenshots folder"/>
              <Button x:Name="BtnGameLog" Style="{StaticResource BtnQuiet}" Content="Log" Margin="2,2,0,2" Padding="0,4" FontSize="11" ToolTip="Open the game's mod log"/>
            </UniformGrid>
            <Button x:Name="BtnBrowse" Style="{StaticResource BtnQuiet}" Content="Change game folder..." Margin="0,2"/>
            <TextBlock x:Name="GameText" Foreground="{StaticResource Dim}" FontSize="11" TextWrapping="Wrap" Margin="2,8,0,0"/>
            <TextBlock x:Name="LoaderText" Foreground="{StaticResource Dim}" FontSize="11" TextWrapping="Wrap" Margin="2,6,0,0"/>
            <StackPanel Orientation="Horizontal" Margin="0,10,0,0">
              <Image x:Name="Avatar" Width="34" Height="34" RenderOptions.BitmapScalingMode="HighQuality"/>
              <TextBlock Margin="8,0,0,0" VerticalAlignment="Center" FontSize="11" Foreground="{StaticResource Gold}"><Run Text="Mods by the"/><LineBreak/><Run Text="Queen's Blacksmith" FontWeight="Bold"/></TextBlock>
            </StackPanel>
          </StackPanel>
          <ScrollViewer VerticalScrollBarVisibility="Hidden">
            <StackPanel Margin="0,10,0,0">
              <TextBlock Text="LIBRARY" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="16,4,0,4"/>
              <StackPanel x:Name="NavLibrary"/>
              <TextBlock Text="THE FORGE" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="16,16,0,4"/>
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
              <TextBlock x:Name="SearchHint" Text="Search mods..." Foreground="#5E7772" Margin="9,0,0,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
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
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel>
            <StackPanel x:Name="Cards"/>
            <TextBlock x:Name="OtherText" Foreground="#C9D6D1" Margin="4,6,10,0" TextWrapping="Wrap" LineHeight="20" FontFamily="Consolas" FontSize="12.5" Visibility="Collapsed"/>
            <TextBlock x:Name="EmptyText" Foreground="{StaticResource Dim}" Margin="4,30,0,0" FontSize="14" TextWrapping="Wrap" Visibility="Collapsed"/>
          </StackPanel>
        </ScrollViewer>
      </DockPanel>

      <!-- details -->
      <Border Grid.Column="2" Background="{StaticResource Panel}" BorderBrush="#1D403D" BorderThickness="1,0,0,0">
        <ScrollViewer VerticalScrollBarVisibility="Auto">
          <StackPanel x:Name="Details" Margin="16,14,16,14">
            <Border BorderBrush="{StaticResource GoldDim}" BorderThickness="1" Background="#061211">
              <Image x:Name="DImage" Stretch="UniformToFill" Height="168"/>
            </Border>
            <TextBlock x:Name="DName" FontFamily="Georgia" FontSize="22" FontWeight="Bold" Foreground="#FFE7A6" Margin="0,12,0,0" TextWrapping="Wrap"/>
            <TextBlock x:Name="DMeta" Foreground="{StaticResource Teal}" FontSize="12" Margin="0,2,0,0"/>
            <TextBlock x:Name="DStatus" FontWeight="SemiBold" Margin="0,8,0,0" TextWrapping="Wrap"/>
            <TextBlock x:Name="DTag" Foreground="{StaticResource Gold}" FontStyle="Italic" Margin="0,10,0,0" TextWrapping="Wrap"/>
            <TextBlock x:Name="DDesc" Foreground="#C9D6D1" Margin="0,8,0,0" TextWrapping="Wrap" LineHeight="19"/>
            <TextBlock x:Name="DNewTitle" Text="WHAT'S NEW" Foreground="{StaticResource GoldDim}" FontSize="11" FontWeight="Bold" Margin="0,14,0,2"/>
            <TextBlock x:Name="DNew" Foreground="#C9D6D1" TextWrapping="Wrap" LineHeight="19"/>
            <WrapPanel Margin="0,14,0,0">
              <Button x:Name="DMain" Style="{StaticResource BtnGold}" Margin="0,0,8,6"/>
              <Button x:Name="DToggle" Style="{StaticResource Btn}" Margin="0,0,8,6"/>
              <Button x:Name="DRemove" Style="{StaticResource BtnQuiet}" Content="Uninstall" Margin="0,0,8,6"/>
            </WrapPanel>
            <Button x:Name="DPage" Style="{StaticResource BtnQuiet}" Content="Screenshots and details on GitHub" HorizontalAlignment="Left" Margin="0,4,0,0"/>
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
            <Button x:Name="BtnSelected" Style="{StaticResource BtnGold}" Content="Install / update ticked" Margin="0,0,8,0"/>
            <Button x:Name="BtnUpdateAll" Style="{StaticResource Btn}" Content="Update all" Margin="0,0,8,0"/>
            <Button x:Name="BtnAll" Style="{StaticResource BtnQuiet}" Content="Switch all off" Margin="0,0,8,0" ToolTip="Switch every Blacksmith mod off (to play without them) or back on. Nothing is uninstalled."/>
            <Button x:Name="BtnRefresh" Style="{StaticResource BtnQuiet}" Content="Refresh" Margin="0,0,8,0"/>
            <Button x:Name="BtnLog" Style="{StaticResource BtnQuiet}" Content="Show log"/>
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
    <CheckBox x:Name="Chk" VerticalAlignment="Center" Margin="12,0,10,0" ToolTip="Tick to install or update several mods at once"/>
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
    <StackPanel Grid.Column="3" Margin="0,0,12,0" VerticalAlignment="Center" Width="128">
      <Button x:Name="BtnMain" Style="{DynamicResource BtnGold}" Margin="0,2"/>
      <Button x:Name="BtnToggle" Style="{DynamicResource Btn}" Margin="0,2" Padding="10,4"/>
    </StackPanel>
  </Grid>
</Border>
'@

trap {
    try { [System.Windows.MessageBox]::Show("The Mod Manager hit a problem and has to close:`n`n" + $_.Exception.Message + "`n`n" + $_.InvocationInfo.PositionMessage, "Queen's Domain Blacksmith", "OK", "Error") | Out-Null } catch {}
    exit 1
}
$win = [Windows.Markup.XamlReader]::Parse($xaml)
$ui = @{}
foreach ($n in "HeaderImage", "HeaderText", "VersionText", "BtnBackup", "BtnFolder", "BtnBrowse", "BtnBrowse2", "GameText", "LoaderText", "NavLibrary", "NavCategories",
               "ListTitle", "SearchHint", "SearchBox", "NoGame", "Cards", "EmptyText", "Details", "DImage", "DName", "DMeta", "DStatus", "DTag", "DDesc", "DMain", "DToggle",
               "DRemove", "DPage", "BtnSelected", "BtnUpdateAll", "BtnRefresh", "BtnLog", "StatusText", "Bar", "BtnPlay", "LogBox",
               "Avatar", "BtnSelfUpdate", "BtnFromFile", "BtnSupport", "BtnSaves", "BtnShots", "BtnGameLog", "OtherText", "DNewTitle", "DNew", "BtnAll") { $ui[$n] = $win.FindName($n) }

$state = @{ game = ""; data = $null; rows = @(); filter = "all"; selected = $null; busy = $false; other = @() }
function Brush([string]$hex) { return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex) }
function Load-Image([string]$src) {
    if (-not $src) { return $null }
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit(); $bmp.CacheOption = "OnLoad"; $bmp.UriSource = [Uri]$src; $bmp.EndInit()
        return $bmp
    } catch { return $null }
}
$script:Pump = { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.Invoke([Action] { }, [System.Windows.Threading.DispatcherPriority]::Background) }
$script:Progress = {
    param($fraction, $text)
    $ui.Bar.Visibility = "Visible"; $ui.Bar.Value = [double]$fraction
    if ($text) { $ui.StatusText.Text = $text }
}
function Say([string]$t) { $ui.LogBox.AppendText($t + "`r`n"); $ui.LogBox.ScrollToEnd(); & $script:Pump }
function Set-Status([string]$t) { $ui.StatusText.Text = $t }

function Get-Pill([string]$st, [string]$text) {
    switch ($st) {
        "ok" { return @{ text = $text; fore = "#8FE3A6"; back = "#143A28" } }
        "update" { return @{ text = $text; fore = "#FFE7A6"; back = "#4A3A12" } }
        "off" { return @{ text = $text; fore = "#E0B98A"; back = "#3A2A18" } }
        default { return @{ text = $text; fore = "#93A8A2"; back = "#0D2221" } }
    }
}
function Get-Actions([string]$st) {              # what the two buttons do in each state
    switch ($st) {
        "none" { return @{ main = "Install"; mainDo = "install"; toggle = ""; toggleDo = "" } }
        "update" { return @{ main = "Update"; mainDo = "install"; toggle = "Switch off"; toggleDo = "disable" } }
        "off" { return @{ main = "Switch on"; mainDo = "enable"; toggle = ""; toggleDo = "" } }
        default { return @{ main = "Reinstall"; mainDo = "install"; toggle = "Switch off"; toggleDo = "disable" } }
    }
}
function Run-Job($rows, [string]$mode) {          # install / enable / disable / uninstall for a list of rows
    if ($state.busy) { return }
    $rows = @($rows)
    if ($rows.Count -eq 0 -or -not $mode) { Set-Status "Nothing to do."; return }
    if (-not (Test-Game $state.game)) { Set-Status "Choose the Queen's Domain game folder first."; return }
    if (-not $Test -and (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue)) { Set-Status "Queen's Domain is running. Close the game first."; return }
    if ($mode -eq "uninstall") {
        $names = ($rows | ForEach-Object { $_.entry.name }) -join ", "
        if (-not $Snapshot -and [System.Windows.MessageBox]::Show($win, "Uninstall $names ?`n`nA save that still holds an item from this mod may not load correctly without it.", "Uninstall", "OKCancel", "Warning") -ne "OK") { return }
    }
    $state.busy = $true; $win.Cursor = [System.Windows.Input.Cursors]::Wait
    $done = 0; $failed = 0
    try {
        foreach ($r in $rows) {
            $e = $r.entry
            $verb = switch ($mode) { "uninstall" { "Removing" } "enable" { "Switching on" } "disable" { "Switching off" } default { "Installing" } }
            & $script:Progress 0 "$verb $($e.name)..."
            Say ""; Say "== $verb $($e.name)"
            $ok = switch ($mode) {
                "uninstall" { Uninstall-Mod $e $state.game ${function:Say} }
                "enable" { Switch-Mod $e $true $state.game ${function:Say} }
                "disable" { Switch-Mod $e $false $state.game ${function:Say} }
                default { Install-Mod $e $state.game ${function:Say} }
            }
            if ($ok) { $done++; $r.chk.IsChecked = $false } else { $failed++; Say "== NOT done, see above" }
        }
    } finally {
        $state.busy = $false; $win.Cursor = $null; $ui.Bar.Visibility = "Hidden"
        Refresh-All
        if ($failed -gt 0) { Set-Status "$failed job(s) failed. The log below says why."; $ui.LogBox.Visibility = "Visible"; $ui.BtnLog.Content = "Hide log" }
        else { Set-Status "Done: $done mod(s)." }
    }
}
function Show-Details($r) {
    $state.selected = $r
    foreach ($x in $state.rows) { $x.root.BorderBrush = Brush $(if ($x -eq $r) { "#D9B25F" } else { "#1F4F4B" }) }
    if (-not $r) { $ui.Details.Visibility = "Hidden"; return }
    $ui.Details.Visibility = "Visible"
    $e = $r.entry
    $ui.DImage.Source = $r.image
    $ui.DName.Text = $e.name
    $cat = @($state.data.categories | Where-Object { $_.id -eq $e.category })[0]
    $ui.DMeta.Text = ("{0}   -   v{1}   -   {2:N1} MB" -f $(if ($cat) { $cat.title } else { $e.category }), $e.version, ($e.size / 1MB))
    $p = Get-Pill $r.state $r.statusText
    $ui.DStatus.Text = $p.text; $ui.DStatus.Foreground = Brush $p.fore
    $ui.DTag.Text = $e.tagline; $ui.DDesc.Text = $e.description
    $news = @($e.changes | Where-Object { $_ })
    $ui.DNew.Text = ($news | ForEach-Object { [string][char]0x2022 + " " + $_ }) -join "`n"
    $ui.DNewTitle.Visibility = $(if ($news.Count) { "Visible" } else { "Collapsed" }); $ui.DNew.Visibility = $ui.DNewTitle.Visibility
    $a = Get-Actions $r.state
    $ui.DMain.Content = $a.main
    $ui.DToggle.Content = $a.toggle; $ui.DToggle.Visibility = $(if ($a.toggle) { "Visible" } else { "Collapsed" })
    $ui.DRemove.Visibility = $(if ($r.state -eq "none") { "Collapsed" } else { "Visible" })
}
function Refresh-Rows {                            # re-read what is installed and repaint every card
    foreach ($r in $state.rows) {
        $s = Get-Status $r.entry $state.game
        $r.state = $s.state; $r.statusText = $s.text
        $p = Get-Pill $s.state $s.text
        $r.pillT.Text = $p.text; $r.pillT.Foreground = Brush $p.fore; $r.pill.Background = Brush $p.back
        $a = Get-Actions $s.state
        $r.main.Content = $a.main
        $r.toggle.Content = $a.toggle; $r.toggle.Visibility = $(if ($a.toggle) { "Visible" } else { "Collapsed" })
        $r.root.Opacity = $(if ($s.state -eq "off") { 0.72 } else { 1 })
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
    $ui.EmptyText.Visibility = $(if ($shown -eq 0) { "Visible" } else { "Collapsed" })
    $ui.EmptyText.Text = switch ($state.filter) {
        "installed" { "No mods installed yet. Pick one from the forge and press Install." }
        "updates" { "Everything installed is up to date." }
        default { if ($q) { "Nothing matches your search." } else { "Nothing on this anvil yet. New mods show up here by themselves." } }
    }
}
function New-Nav([string]$key, [string]$title, [int]$count, $panel) {
    $rb = New-Object System.Windows.Controls.RadioButton
    $rb.Style = $win.FindResource("Nav"); $rb.GroupName = "nav"; $rb.Tag = @{ key = $key; title = $title }
    $g = New-Object System.Windows.Controls.DockPanel
    $c = New-Object System.Windows.Controls.TextBlock; $c.Text = "$count"; $c.Foreground = Brush "#7FA39C"; $c.FontSize = 11.5; $c.VerticalAlignment = "Center"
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
    New-Nav "updates" "Updates" @($rows | Where-Object { $_.state -eq "update" }).Count $ui.NavLibrary
    New-Nav "other" "Other mods found" $state.other.Count $ui.NavLibrary
    foreach ($cat in @($state.data.categories)) { New-Nav $cat.id $cat.title @($rows | Where-Object { $_.entry.category -eq $cat.id }).Count $ui.NavCategories }
}
function Refresh-All {
    $valid = Test-Game $state.game
    $ui.NoGame.Visibility = $(if ($valid) { "Collapsed" } else { "Visible" })
    $ui.GameText.Text = $(if ($valid) { "Game: " + $state.game } else { "Game folder not set." })
    $ui.LoaderText.Text = Get-LoaderInfo $state.game
    Refresh-Rows
    $state.other = @(Get-OtherMods $state.game)
    if ($state.data) { Build-Nav }
    Apply-Filter
    $n = @($state.rows | Where-Object { $_.state -eq "update" }).Count
    $ui.BtnUpdateAll.Content = $(if ($n -gt 0) { "Update all ($n)" } else { "Update all" })
    $ui.BtnUpdateAll.IsEnabled = ($n -gt 0)
    $onRows = @($state.rows | Where-Object { $_.state -eq "ok" -or $_.state -eq "update" }); $offRows = @($state.rows | Where-Object { $_.state -eq "off" })
    $ui.BtnAll.Content = $(if ($onRows.Count -eq 0 -and $offRows.Count -gt 0) { "Switch all on" } else { "Switch all off" })
    $ui.BtnAll.IsEnabled = (($onRows.Count + $offRows.Count) -gt 0)
    Show-Details $state.selected
}
function Build-Cards {
    $ui.Cards.Children.Clear(); $state.rows = @()
    $order = @{}; $i = 0
    foreach ($c in @($state.data.categories)) { $order[$c.id] = $i; $i++ }
    foreach ($e in @($state.data.mods | Sort-Object { if ($order.ContainsKey($_.category)) { $order[$_.category] } else { 99 } }, name)) {
        $card = [Windows.Markup.XamlReader]::Parse($cardXaml)
        $r = @{ entry = $e; root = $card; chk = $card.FindName("Chk"); pill = $card.FindName("Pill"); pillT = $card.FindName("PillT")
                main = $card.FindName("BtnMain"); toggle = $card.FindName("BtnToggle"); state = "none"; statusText = ""; image = $null }
        $card.FindName("NameT").Text = $e.name
        $card.FindName("VerT").Text = "v" + $e.version
        $card.FindName("TagT").Text = $e.tagline
        $r.image = Load-Image (Resolve-Asset $e.image)
        $card.FindName("Thumb").Source = $r.image
        $card.Tag = $r; $r.main.Tag = $r; $r.toggle.Tag = $r
        $card.Add_MouseLeftButtonUp({ param($s, $a) Show-Details $s.Tag })
        $card.Add_MouseEnter({ param($s, $a) $s.Background = Brush "#184240" })
        $card.Add_MouseLeave({ param($s, $a) $s.Background = Brush "#123230" })
        $r.main.Add_Click({ param($s, $a) $a.Handled = $true; Show-Details $s.Tag; Run-Job @($s.Tag) (Get-Actions $s.Tag.state).mainDo })
        $r.toggle.Add_Click({ param($s, $a) $a.Handled = $true; Show-Details $s.Tag; Run-Job @($s.Tag) (Get-Actions $s.Tag.state).toggleDo })
        [void]$ui.Cards.Children.Add($card)
        $state.rows += $r
    }
}
function Load-Catalog {
    Set-Status "Reading the mod list..."; & $script:Pump
    try {
        $state.data = Read-Catalog
        $keep = if ($state.selected) { $state.selected.entry.id } else { "" }
        Build-Cards
        $state.selected = @($state.rows | Where-Object { $_.entry.id -eq $keep })[0]
        if (-not $state.selected -and $state.rows.Count -gt 0) { $state.selected = $state.rows[0] }
        Refresh-All
        Set-Status $(if ($script:Offline) { "No internet: showing the mod list from last time. Installed mods can still be switched on, off or removed." } else { "{0} mod(s) in the forge." -f $state.rows.Count })
        Say ("Catalogue loaded: " + $state.rows.Count + " mod(s).")
        $newer = $state.data.manager -and (Compare-Ver "$($state.data.manager.version)" $AppVersion) -gt 0
        $ui.BtnSelfUpdate.Visibility = $(if ($newer) { "Visible" } else { "Collapsed" })
        if ($newer) {
            $ui.BtnSelfUpdate.Content = "Update Mod Manager to " + $state.data.manager.version
            Say ("A newer Mod Manager is out (" + $state.data.manager.version + ", you have " + $AppVersion + ").")
        }
    } catch {
        Say ("Could not load the mod list: " + $_.Exception.Message)
        Set-Status "Could not load the mod list. Check your internet connection and press Refresh."
        $ui.EmptyText.Text = "Could not load the mod list. Check your internet connection and press Refresh."; $ui.EmptyText.Visibility = "Visible"
    }
}
function Choose-Game {
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = "Pick the QueensDomain folder (inside steamapps\common)"
    if ($d.ShowDialog() -eq "OK") {
        if (Test-Game $d.SelectedPath) { $state.game = $d.SelectedPath; Save-Settings $state.game; Refresh-All; Set-Status "Game folder set." }
        else { Set-Status "That folder is not Queen's Domain (no game program in it)." }
    }
}

# wiring
$ui.VersionText.Text = "Mod Manager " + $AppVersion
$hdr = Join-Path $here "header.png"
if (Test-Path $hdr) { $ui.HeaderImage.Source = Load-Image $hdr; $ui.HeaderText.Visibility = "Collapsed" }
$ico = Join-Path $here "icon.png"                      # the Blacksmith's face: window icon and signature
if (Test-Path $ico) { $face = Load-Image $ico; $win.Icon = $face; $ui.Avatar.Source = $face }
$ui.SearchBox.Add_TextChanged({ $ui.SearchHint.Visibility = $(if ($ui.SearchBox.Text) { "Collapsed" } else { "Visible" }); Apply-Filter })
$ui.BtnBrowse.Add_Click({ Choose-Game }); $ui.BtnBrowse2.Add_Click({ Choose-Game })
$ui.BtnFolder.Add_Click({ if (Test-Game $state.game) { Start-Process explorer.exe $state.game } })
$ui.BtnBackup.Add_Click({
    Set-Status "Backing up your saves..."; & $script:Pump
    try { $z = Backup-Saves ${function:Say}; if ($z) { Set-Status ("Saves backed up to " + $z) } else { Set-Status "No save files found to back up." } }
    catch { Say ("Backup failed: " + $_.Exception.Message); Set-Status "Backup failed. Press Show log to see why." }
})
$ui.BtnRefresh.Add_Click({ Load-Catalog })
$win.Add_KeyDown({ param($s, $e) if ($e.Key -eq "F5" -and -not $state.busy) { Load-Catalog } })
$ui.BtnSaves.Add_Click({ if (Test-Path $SavesDir) { Start-Process explorer.exe $SavesDir } else { Set-Status "No save folder yet. Play the game once first." } })
$ui.BtnShots.Add_Click({
    $d = Join-Path $env:LOCALAPPDATA "QueensDomain\Saved\Screenshots\WindowsNoEditor"
    if (Test-Path $d) { Start-Process explorer.exe $d } else { Set-Status "No screenshots folder yet." }
})
$ui.BtnGameLog.Add_Click({
    $logs = @((Join-Path $state.game "QueensDomain\Binaries\Win64\UE4SS.log"), (Join-Path $state.game "QueensDomain\Binaries\Win64\ue4ss\UE4SS.log")) | Where-Object { Test-Path $_ }
    if ($logs) { Start-Process notepad.exe ('"' + @($logs)[0] + '"') } else { Set-Status "No game log yet. It is written when the game runs with a script mod." }
})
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
    if (-not $Test -and (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue)) { Set-Status "Queen's Domain is running. Close the game first."; return }
    $state.busy = $true; $win.Cursor = [System.Windows.Input.Cursors]::Wait
    try { $ok = Install-ModFile $d.FileName $state.game ${function:Say} } finally { $state.busy = $false; $win.Cursor = $null }
    Refresh-All
    if ($ok) { Set-Status "Installed from the file." } else { Set-Status "Not installed. The log below says why."; $ui.LogBox.Visibility = "Visible"; $ui.BtnLog.Content = "Hide log" }
})
$ui.BtnAll.Add_Click({
    $onRows = @($state.rows | Where-Object { $_.state -eq "ok" -or $_.state -eq "update" })
    if ($onRows.Count -gt 0) { Run-Job $onRows "disable" } else { Run-Job @($state.rows | Where-Object { $_.state -eq "off" }) "enable" }
})
$ui.BtnSelfUpdate.Add_Click({
    if ($state.busy) { return }
    Set-Status "Updating the Mod Manager..."; & $script:Pump
    if (Update-Manager ${function:Say}) {
        Start-Process powershell.exe -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $here "QueensBlacksmith.ps1") + '"') -WindowStyle Hidden
        $win.Close()
    } else { Set-Status "The Mod Manager could not update itself. The log below says why."; $ui.LogBox.Visibility = "Visible"; $ui.BtnLog.Content = "Hide log" }
})
$ui.BtnLog.Add_Click({
    $show = $ui.LogBox.Visibility -ne "Visible"
    $ui.LogBox.Visibility = $(if ($show) { "Visible" } else { "Collapsed" }); $ui.BtnLog.Content = $(if ($show) { "Hide log" } else { "Show log" })
})
$ui.BtnSelected.Add_Click({
    $picked = @($state.rows | Where-Object { $_.chk.IsChecked })
    if ($picked.Count -eq 0) { Set-Status "Tick the mods you want first, or use the Install button on a mod." } else { Run-Job $picked "install" }
})
$ui.BtnUpdateAll.Add_Click({ Run-Job @($state.rows | Where-Object { $_.state -eq "update" }) "install" })
$ui.DMain.Add_Click({ if ($state.selected) { Run-Job @($state.selected) (Get-Actions $state.selected.state).mainDo } })
$ui.DToggle.Add_Click({ if ($state.selected) { Run-Job @($state.selected) (Get-Actions $state.selected.state).toggleDo } })
$ui.DRemove.Add_Click({ if ($state.selected) { Run-Job @($state.selected) "uninstall" } })
$ui.DPage.Add_Click({ if ($state.selected) { Start-Process ("https://github.com/$Repo/blob/$Branch/" + $state.selected.entry.page) } })
$ui.BtnPlay.Add_Click({
    if (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue) { Set-Status "Queen's Domain is already running." }
    else { Set-Status "Starting Queen's Domain through Steam..."; Start-Process "steam://rungameid/1799840" }
})

$state.game = if ($GameDir) { $GameDir.TrimEnd("\") } else { $s = (Read-Settings).gameDir; if (Test-Game $s) { $s } else { Find-Game } }
if (-not $GameDir -and (Test-Game $state.game)) { Save-Settings $state.game }
$win.Add_ContentRendered({
    Load-Catalog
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
