# Queen's Domain Blacksmith - Mod Manager. Tick mods with checkboxes; it downloads, installs, updates, switches on and
# off, and removes them, and starts the game.
# The list of mods is not built into this file: it is read from the catalogue in the GitHub repo every time the app
# starts, so new mods and new sections show up by themselves.
param([string]$Catalog = "", [string]$GameDir = "", [string]$SelfTest = "", [string[]]$Ids = @(), [string]$Snapshot = "", [switch]$Test)
$ErrorActionPreference = "Stop"
$AppVersion = "1.0.0"
$Repo = "DeviTheOfficial/queens-blacksmith"
$Branch = "main"
if (-not $Catalog) { $Catalog = "https://raw.githubusercontent.com/$Repo/$Branch/catalog.json" }
$exeRel = "QueensDomain\Binaries\Win64\QueensDomain-Win64-Shipping.exe"
try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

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
function Get-StateDir([string]$g) { return (Join-Path $g "QueensDomain\Binaries\Win64\QueensBlacksmith") }
function Read-Catalog {
    if ($Catalog -match '^https?://') { $text = (Invoke-WebRequest -Uri $Catalog -UseBasicParsing -Headers @{ "Cache-Control" = "no-cache" }).Content }
    else { $text = Get-Content -LiteralPath $Catalog -Raw }
    if ($text -is [byte[]]) { $text = [Text.Encoding]::UTF8.GetString($text) }
    $c = $text | ConvertFrom-Json
    if (-not $c.mods) { throw "The catalogue has no mods in it." }
    return $c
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
    if ("$($i.version)" -ne "$($entry.version)" -or ("$($i.build)" -and "$($i.build)" -lt "$($entry.build)")) { return @{ state = "update"; text = "Update available: $($i.version) -> $($entry.version)" } }
    if (($i.PSObject.Properties.Name -contains "enabled") -and ($i.enabled -eq $false)) { return @{ state = "off"; text = "Installed $($i.version) - switched off" } }
    return @{ state = "ok"; text = "Installed $($i.version)" }
}
function Get-Package($entry, [scriptblock]$say) {          # downloads and unpacks a mod zip; returns the folder holding install.ps1
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("QueensBlacksmith\" + $entry.id + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
    New-Item -ItemType Directory -Force $tmp | Out-Null
    $zip = Join-Path $tmp "mod.zip"
    if ($Catalog -match '^https?://') {
        & $say ("downloading " + $entry.name + " (" + [math]::Round($entry.size / 1MB, 1) + " MB)...")
        Invoke-WebRequest -Uri $entry.url -OutFile $zip -UseBasicParsing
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
    $a = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $ps1, $mode, "-GameDir", $g)
    if ($Test) { $a += "-Test" }
    $out = & powershell.exe @a 2>&1
    $code = $LASTEXITCODE
    foreach ($line in $out) { $t = "$line".TrimEnd(); if ($t) { & $say ("   " + $t) } }
    return ($code -eq 0)
}
function Install-Mod($entry, [string]$g, [scriptblock]$say) {
    $pkg = $null
    try {
        $pkg = Get-Package $entry $say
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
            $tmp = Join-Path ([IO.Path]::GetTempPath()) ("QueensBlacksmith\un-" + $entry.id + "-" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
            New-Item -ItemType Directory -Force $tmp | Out-Null
            Copy-Item -Path (Join-Path (Split-Path -Parent $kept) "*") -Destination $tmp -Force
            $pkg = @{ dir = $tmp; tmp = $tmp }
        } else { $pkg = Get-Package $entry $say }
        return (Invoke-ModScript (Join-Path $pkg.dir "install.ps1") $mode $g $say)
    } catch { & $say ("   FAILED: " + $_.Exception.Message); return $false }
    finally { if ($pkg -and (Test-Path $pkg.tmp)) { Remove-Item -LiteralPath $pkg.tmp -Recurse -Force -Confirm:$false -ErrorAction SilentlyContinue } }
}

function Uninstall-Mod($entry, [string]$g, [scriptblock]$say) { return (Invoke-KeptInstaller $entry "uninstall" $g $say) }
function Switch-Mod($entry, [bool]$on, [string]$g, [scriptblock]$say) { return (Invoke-KeptInstaller $entry $(if ($on) { "enable" } else { "disable" }) $g $say) }

# ------------------------------------------------------------------------------------------- headless mode (for tests)
if ($SelfTest) {
    $c = Read-Catalog
    $say = { param($t) Write-Host $t }
    $ok = $true
    foreach ($e in @($c.mods | Where-Object { $Ids.Count -eq 0 -or $Ids -contains $_.id })) {
        if ($SelfTest -eq "status") { Write-Host ($e.id + ": " + (Get-Status $e $GameDir).text) }
        elseif ($SelfTest -eq "install") { $ok = (Install-Mod $e $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "uninstall") { $ok = (Uninstall-Mod $e $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "disable") { $ok = (Switch-Mod $e $false $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "enable") { $ok = (Switch-Mod $e $true $GameDir $say) -and $ok }
        elseif ($SelfTest -eq "update-all") { if ((Get-Status $e $GameDir).state -eq "update") { $ok = (Install-Mod $e $GameDir $say) -and $ok } }
    }
    if ($ok) { exit 0 } else { exit 1 }
}

# -------------------------------------------------------------------------------------------------------------- window
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()
function C([string]$hex) { return [System.Drawing.ColorTranslator]::FromHtml($hex) }
$colBg = C "#12100e"; $colPanel = C "#1c1815"; $colCard = C "#241f1b"; $colLine = C "#3a302a"
$colEmber = C "#ff8a2a"; $colGold = C "#f2c66d"; $colText = C "#efe6da"; $colDim = C "#a39685"; $colOk = C "#7fd08a"; $colBlue = C "#6fc3ff"
function F([float]$size, [string]$style = "Regular", [string]$face = "Segoe UI") { return New-Object System.Drawing.Font($face, $size, [System.Drawing.FontStyle]$style) }

$form = New-Object System.Windows.Forms.Form
$form.Text = "Queen's Domain Blacksmith - Mod Manager $AppVersion"
$form.ClientSize = New-Object System.Drawing.Size(860, 760)
$form.MinimumSize = New-Object System.Drawing.Size(860, 600)
$form.StartPosition = "CenterScreen"
$form.BackColor = $colBg; $form.ForeColor = $colText; $form.Font = F 9.5

# header: custom-painted (anvil, sparks, title)
$header = New-Object System.Windows.Forms.Panel
$header.Dock = "Top"; $header.Height = 96; $header.BackColor = $colPanel
$header.Add_Paint({
    param($s, $e)
    $g = $e.Graphics; $g.SmoothingMode = "AntiAlias"; $g.TextRenderingHint = "AntiAliasGridFit"
    $r = $s.ClientRectangle
    $br = New-Object System.Drawing.Drawing2D.LinearGradientBrush($r, (C "#2a1c12"), (C "#12100e"), 0.0)
    $g.FillRectangle($br, $r); $br.Dispose()
    # anvil
    $steel = New-Object System.Drawing.SolidBrush (C "#8d8f96"); $dark = New-Object System.Drawing.SolidBrush (C "#55575e")
    $pts = @((New-Object System.Drawing.Point(26, 40)), (New-Object System.Drawing.Point(86, 40)), (New-Object System.Drawing.Point(86, 52)), (New-Object System.Drawing.Point(70, 56)),
             (New-Object System.Drawing.Point(66, 68)), (New-Object System.Drawing.Point(78, 76)), (New-Object System.Drawing.Point(78, 82)), (New-Object System.Drawing.Point(34, 82)),
             (New-Object System.Drawing.Point(34, 76)), (New-Object System.Drawing.Point(46, 68)), (New-Object System.Drawing.Point(42, 56)), (New-Object System.Drawing.Point(26, 52)), (New-Object System.Drawing.Point(12, 44)))
    $g.FillPolygon($steel, [System.Drawing.Point[]]$pts)
    $g.FillRectangle($dark, 26, 50, 60, 3)
    # crown on the anvil
    $gold = New-Object System.Drawing.SolidBrush $colGold
    $cr = @((New-Object System.Drawing.Point(40, 38)), (New-Object System.Drawing.Point(38, 20)), (New-Object System.Drawing.Point(47, 29)), (New-Object System.Drawing.Point(56, 14)),
            (New-Object System.Drawing.Point(65, 29)), (New-Object System.Drawing.Point(74, 20)), (New-Object System.Drawing.Point(72, 38)))
    $g.FillPolygon($gold, [System.Drawing.Point[]]$cr)
    # sparks
    $sp = New-Object System.Drawing.SolidBrush $colEmber
    foreach ($p in @(@(94, 30, 4), @(104, 22, 3), @(100, 40, 2), @(112, 34, 2), @(18, 26, 3), @(10, 34, 2), @(90, 14, 2))) { $g.FillEllipse($sp, $p[0], $p[1], $p[2], $p[2]) }
    $t1 = F 22 "Bold" "Georgia"; $t2 = F 10
    $b1 = New-Object System.Drawing.SolidBrush $colGold; $b2 = New-Object System.Drawing.SolidBrush $colDim
    $g.DrawString("QUEEN'S DOMAIN BLACKSMITH", $t1, $b1, 126, 20)
    $g.DrawString("Mod Manager  -  install, update, switch on and off, remove", $t2, $b2, 130, 58)
    $pen = New-Object System.Drawing.Pen($colEmber, 2); $g.DrawLine($pen, 0, $r.Height - 1, $r.Width, $r.Height - 1)
    foreach ($d in $steel, $dark, $gold, $sp, $t1, $t2, $b1, $b2, $pen) { $d.Dispose() }
})

# game folder row
$top = New-Object System.Windows.Forms.Panel
$top.Width = 860; $top.Dock = "Top"; $top.Height = 58; $top.BackColor = $colBg; $top.Padding = New-Object System.Windows.Forms.Padding(16, 10, 16, 6)
$lblGame = New-Object System.Windows.Forms.Label
$lblGame.Text = "Game folder"; $lblGame.AutoSize = $true; $lblGame.ForeColor = $colDim; $lblGame.Location = New-Object System.Drawing.Point(16, 6)
$txtGame = New-Object System.Windows.Forms.TextBox
$txtGame.Location = New-Object System.Drawing.Point(16, 26); $txtGame.Width = 700; $txtGame.Anchor = "Top,Left,Right"
$txtGame.BackColor = $colCard; $txtGame.ForeColor = $colText; $txtGame.BorderStyle = "FixedSingle"
function New-Button([string]$text, $back, $fore, [int]$w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text; $b.Width = $w; $b.Height = 34; $b.FlatStyle = "Flat"; $b.BackColor = $back; $b.ForeColor = $fore
    $b.FlatAppearance.BorderColor = $colLine; $b.FlatAppearance.BorderSize = 1; $b.Font = F 9.5 "Bold"; $b.Cursor = "Hand"
    return $b
}
$btnBrowse = New-Button "Browse..." $colCard $colText 100
$btnBrowse.Height = 25; $btnBrowse.Font = F 9; $btnBrowse.Location = New-Object System.Drawing.Point(728, 25); $btnBrowse.Anchor = "Top,Right"
$top.Controls.AddRange(@($lblGame, $txtGame, $btnBrowse))

# bottom: actions + log
$bottom = New-Object System.Windows.Forms.Panel
$bottom.Width = 860; $bottom.Dock = "Bottom"; $bottom.Height = 232; $bottom.BackColor = $colPanel
$btnInstall = New-Button "Install / update" $colEmber (C "#1a0f06") 170
$btnInstall.FlatAppearance.BorderSize = 0; $btnInstall.Location = New-Object System.Drawing.Point(16, 12)
$btnOn = New-Button "Switch on" $colCard $colText 104; $btnOn.Location = New-Object System.Drawing.Point(196, 12)
$btnOff = New-Button "Switch off" $colCard $colText 104; $btnOff.Location = New-Object System.Drawing.Point(308, 12)
$btnRemove = New-Button "Uninstall" $colCard (C "#ff9a8c") 104; $btnRemove.Location = New-Object System.Drawing.Point(420, 12)
$btnPlay = New-Button "Play Queen's Domain" (C "#2f6f4a") (C "#eafff0") 190
$btnPlay.FlatAppearance.BorderSize = 0; $btnPlay.Location = New-Object System.Drawing.Point(654, 12); $btnPlay.Anchor = "Top,Right"
function New-Link([string]$text, [int]$x) {
    $l = New-Object System.Windows.Forms.LinkLabel
    $l.Text = $text; $l.AutoSize = $true; $l.LinkColor = $colBlue; $l.ActiveLinkColor = $colGold; $l.LinkBehavior = "HoverUnderline"
    $l.Location = New-Object System.Drawing.Point($x, 60)
    return $l
}
$lnkAll = New-Link "Update everything" 18
$lnkSelect = New-Link "Select all" 150
$lnkRefresh = New-Link "Refresh list" 232
$lnkFolder = New-Link "Open game folder" 326
$lnk = New-Link "github.com/$Repo" 552; $lnk.Anchor = "Top,Right"
$log = New-Object System.Windows.Forms.TextBox
$log.Multiline = $true; $log.ReadOnly = $true; $log.ScrollBars = "Vertical"; $log.BackColor = $colBg; $log.ForeColor = $colDim; $log.BorderStyle = "FixedSingle"
$log.Font = F 9 "Regular" "Consolas"; $log.Location = New-Object System.Drawing.Point(16, 90); $log.Size = New-Object System.Drawing.Size(828, 130); $log.Anchor = "Top,Bottom,Left,Right"
$bottom.Controls.AddRange(@($btnInstall, $btnOn, $btnOff, $btnRemove, $btnPlay, $lnkAll, $lnkSelect, $lnkRefresh, $lnkFolder, $lnk, $log))
$actionButtons = @($btnInstall, $btnOn, $btnOff, $btnRemove)

# the mod list (built from the catalogue)
$list = New-Object System.Windows.Forms.FlowLayoutPanel
$list.Dock = "Fill"; $list.AutoScroll = $true; $list.FlowDirection = "TopDown"; $list.WrapContents = $false
$list.BackColor = $colBg; $list.Padding = New-Object System.Windows.Forms.Padding(12, 4, 12, 8)
$form.Controls.Add($list); $form.Controls.Add($bottom); $form.Controls.Add($top); $form.Controls.Add($header)

$script:rows = @()
$script:data = $null
function Say([string]$t) { $log.AppendText($t + "`r`n"); [System.Windows.Forms.Application]::DoEvents() }
function Get-RowWidth { return [Math]::Max(400, $list.ClientSize.Width - 44) }
function Update-Status {
    foreach ($r in $script:rows) {
        $s = Get-Status $r.entry $txtGame.Text
        $r.status.Text = $s.text
        $r.status.ForeColor = switch ($s.state) { "ok" { $colOk } "update" { $colGold } "off" { C "#c9a36a" } default { $colDim } }
        $r.state = $s.state
    }
    $valid = Test-Game $txtGame.Text
    foreach ($b in $actionButtons) { $b.Enabled = $valid }
    $txtGame.ForeColor = if ($valid) { $colText } else { C "#ff7b6b" }
}
function Build-List {
    $list.SuspendLayout(); $list.Controls.Clear(); $script:rows = @()
    $w = Get-RowWidth
    foreach ($cat in @($script:data.categories)) {
        $mods = @($script:data.mods | Where-Object { $_.category -eq $cat.id })
        if ($mods.Count -eq 0) { continue }                 # a section appears once it has a mod in it
        $h = New-Object System.Windows.Forms.Label
        $h.Text = ("{0}   -   {1}" -f $cat.title.ToUpper(), $cat.blurb); $h.Font = F 10.5 "Bold" "Georgia"; $h.ForeColor = $colEmber
        $h.AutoSize = $false; $h.Size = New-Object System.Drawing.Size($w, 26); $h.Margin = New-Object System.Windows.Forms.Padding(6, 12, 0, 2)
        $list.Controls.Add($h)
        foreach ($m in $mods) {
            $card = New-Object System.Windows.Forms.Panel
            $card.BackColor = $colCard; $card.Size = New-Object System.Drawing.Size($w, 92); $card.Margin = New-Object System.Windows.Forms.Padding(6, 4, 0, 4)
            $cb = New-Object System.Windows.Forms.CheckBox
            $cb.Text = "  " + $m.name; $cb.Font = F 12 "Bold"; $cb.ForeColor = $colText; $cb.AutoSize = $true; $cb.Location = New-Object System.Drawing.Point(12, 8)
            $ver = New-Object System.Windows.Forms.Label
            $ver.Text = "v" + $m.version; $ver.ForeColor = $colDim; $ver.AutoSize = $true; $ver.Location = New-Object System.Drawing.Point(($cb.PreferredSize.Width + 18), 14)
            $st = New-Object System.Windows.Forms.Label
            $st.AutoSize = $false; $st.TextAlign = "MiddleRight"; $st.Size = New-Object System.Drawing.Size(300, 22); $st.Location = New-Object System.Drawing.Point(($w - 312), 11); $st.Anchor = "Top,Right"; $st.Font = F 9.5 "Bold"
            $tag = New-Object System.Windows.Forms.Label
            $tag.Text = $m.tagline; $tag.ForeColor = $colGold; $tag.AutoSize = $false; $tag.Size = New-Object System.Drawing.Size(($w - 60), 18); $tag.Location = New-Object System.Drawing.Point(34, 38); $tag.Anchor = "Top,Left,Right"
            $desc = New-Object System.Windows.Forms.Label
            $desc.Text = $m.description; $desc.ForeColor = $colDim; $desc.AutoSize = $false; $desc.Size = New-Object System.Drawing.Size(($w - 60), 32); $desc.Location = New-Object System.Drawing.Point(34, 56); $desc.Anchor = "Top,Left,Right"; $desc.Font = F 8.8
            $card.Controls.AddRange(@($cb, $ver, $st, $tag, $desc))
            $list.Controls.Add($card)
            $script:rows += @{ entry = $m; check = $cb; status = $st; card = $card; state = "none" }
        }
    }
    $list.ResumeLayout()
    Update-Status
}
function Load-Catalog {
    try {
        $script:data = Read-Catalog
        Build-List
        Say ("Catalogue loaded: " + @($script:data.mods).Count + " mod(s).")
        if ($script:data.manager -and "$($script:data.manager.version)" -ne $AppVersion) {
            Say ("A newer Mod Manager is out (" + $script:data.manager.version + ", you have " + $AppVersion + "). Get it from github.com/" + $Repo)
        }
    } catch {
        Say ("Could not load the mod list: " + $_.Exception.Message)
        Say "Check your internet connection and press Refresh list."
    }
}
function Run-Rows($rowsToRun, [string]$mode) {
    $g = $txtGame.Text
    if (-not (Test-Game $g)) { Say "Pick the Queen's Domain game folder first."; return }
    if (@($rowsToRun).Count -eq 0) { Say $(if ($mode -eq "update-all") { "Everything installed is up to date." } else { "Tick at least one mod." }); return }
    if (-not $Test -and (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue)) { Say "Queen's Domain is running. Close it first."; return }
    foreach ($b in $actionButtons) { $b.Enabled = $false }
    $form.Cursor = "WaitCursor"
    try {
        foreach ($r in @($rowsToRun)) {
            $e = $r.entry
            Say ""
            $ok = $false
            switch ($mode) {
                "uninstall" { Say ("== Removing " + $e.name); $ok = Uninstall-Mod $e $g ${function:Say} }
                "enable" { if ($r.state -eq "none") { Say ("== " + $e.name + " is not installed, nothing to switch on") } else { Say ("== Switching on " + $e.name); $ok = Switch-Mod $e $true $g ${function:Say} } }
                "disable" { if ($r.state -eq "none") { Say ("== " + $e.name + " is not installed, nothing to switch off") } else { Say ("== Switching off " + $e.name); $ok = Switch-Mod $e $false $g ${function:Say} } }
                default { Say ("== Installing " + $e.name + " " + $e.version); $ok = Install-Mod $e $g ${function:Say} }
            }
            Say $(if ($ok) { "== done" } else { "== NOT done, see above" })
            if ($ok) { $r.check.Checked = $false }
        }
    } finally {
        $form.Cursor = "Default"
        Update-Status
    }
}
function Run-Selected([string]$mode) { Run-Rows @($script:rows | Where-Object { $_.check.Checked }) $mode }
$btnBrowse.Add_Click({
    $d = New-Object System.Windows.Forms.FolderBrowserDialog
    $d.Description = "Pick the Queen's Domain folder (inside steamapps\common)"
    if ($d.ShowDialog() -eq "OK") { $txtGame.Text = $d.SelectedPath }
})
$txtGame.Add_TextChanged({ Update-Status })
$btnInstall.Add_Click({ Run-Selected "install" })
$btnRemove.Add_Click({ Run-Selected "uninstall" })
$btnOn.Add_Click({ Run-Selected "enable" })
$btnOff.Add_Click({ Run-Selected "disable" })
$lnkAll.Add_LinkClicked({ Update-Status; Run-Rows @($script:rows | Where-Object { $_.state -eq "update" }) "update-all" })
$lnkSelect.Add_LinkClicked({ $all = @($script:rows | Where-Object { -not $_.check.Checked }).Count -gt 0; foreach ($r in $script:rows) { $r.check.Checked = $all } })
$lnkRefresh.Add_LinkClicked({ Load-Catalog })
$lnkFolder.Add_LinkClicked({ if (Test-Game $txtGame.Text) { Start-Process explorer.exe $txtGame.Text } })
$btnPlay.Add_Click({
    if (Get-Process "QueensDomain*" -ErrorAction SilentlyContinue) { Say "Queen's Domain is already running." }
    else { Say "Starting Queen's Domain through Steam..."; Start-Process "steam://rungameid/1799840" }
})
$lnk.Add_LinkClicked({ Start-Process ("https://github.com/" + $Repo) })
$list.Add_Resize({ $w = Get-RowWidth; foreach ($c in $list.Controls) { $c.Width = $w } })

$txtGame.Text = if ($GameDir) { $GameDir } else { Find-Game }
$form.Add_Shown({
    Load-Catalog
    if (-not (Test-Game $txtGame.Text)) { Say "Queen's Domain was not found automatically. Use Browse... to pick its folder." }
    if ($Snapshot) {
        if ($script:rows.Count -gt 0) { $script:rows[0].check.Checked = $true }
        [System.Windows.Forms.Application]::DoEvents()
        $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
        $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
        $bmp.Save($Snapshot, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        $form.Close()
    }
})
[void]$form.ShowDialog()
