<#
.SYNOPSIS
    Prüft, ob dieser PC für WSM (Windows Subsystem for macOS) bereit ist. Ändert nichts.

.DESCRIPTION
    Liest nur: Windows-Version, CPU und Virtualisierung (SVM/VT-x im BIOS), die Windows-Hypervisor-
    Plattform (mit demselben Test wie WSM: WHvGetCapability und eine leere Test-Partition), RAM,
    Grafik/Vulkan, WebView2, freien Speicher, Smart App Control, Netz zu GitHub/Apple und – nur zur
    Info – Werkzeuge für einen Bau auf diesem PC (wird nicht gebraucht, wir bauen auf GitHub).

    Läuft ohne Adminrechte; als Admin kommen ein paar Details dazu (bcdedit, Feature-Status).
    Ergebnis: Konsole + wsm-check-report.txt und .json neben diesem Skript.

.EXAMPLE
    pwsh -ExecutionPolicy Bypass -File .\Check-WsmReady.ps1
    pwsh -ExecutionPolicy Bypass -File .\Check-WsmReady.ps1 -SkipNetwork
#>
[CmdletBinding()]
param(
    [switch]$SkipNetwork,
    # Freier Platz, ab dem ein Laufwerk für die macOS-VM als geeignet gilt (macOS + Xcode + Simulator).
    [int]$NeedFreeGB = 120
)

Set-StrictMode -Off
$ErrorActionPreference = 'Continue'
$results = New-Object System.Collections.Generic.List[object]

function Add-Result([string]$Area, [string]$Check, [ValidateSet('OK', 'WARN', 'FAIL', 'INFO')][string]$Status, [string]$Detail, [string]$Fix = '') {
    $results.Add([pscustomobject]@{ Area = $Area; Check = $Check; Status = $Status; Detail = $Detail; Fix = $Fix })
    $color = @{ OK = 'Green'; WARN = 'Yellow'; FAIL = 'Red'; INFO = 'Gray' }[$Status]
    Write-Host ('[{0,-4}] {1,-14} {2}' -f $Status, $Area, $Check) -ForegroundColor $color -NoNewline
    Write-Host (' – ' + $Detail)
    if ($Fix) { Write-Host ('         → ' + $Fix) -ForegroundColor DarkYellow }
}

function Try-Cim([string]$Class, [string]$Namespace = 'root/cimv2', [string]$Filter = '') {
    try {
        if ($Filter) { return Get-CimInstance -ClassName $Class -Namespace $Namespace -Filter $Filter -ErrorAction Stop }
        return Get-CimInstance -ClassName $Class -Namespace $Namespace -ErrorAction Stop
    } catch { return $null }
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Host ''
Write-Host 'WSM-Bereitschaftsprüfung (nur lesen, ändert nichts)' -ForegroundColor Cyan
Write-Host ("PowerShell {0} · {1}" -f $PSVersionTable.PSVersion, $(if ($isAdmin) { 'als Administrator' } else { 'ohne Adminrechte (reicht)' })) -ForegroundColor DarkGray
Write-Host ''

# ------------------------------------------------------------------ Windows
$os = Try-Cim Win32_OperatingSystem
if ($os) {
    $build = [int]$os.BuildNumber
    $ok = $build -ge 19044
    Add-Result 'Windows' 'Version' $(if ($ok) { 'OK' } else { 'FAIL' }) ("{0} (Build {1}, {2})" -f $os.Caption, $os.BuildNumber, $os.OSArchitecture) `
        $(if (-not $ok) { 'WSM braucht Windows 10 21H2 (Build 19044) oder neuer.' } else { '' })
}

# ------------------------------------------------------------------ BIOS / Mainboard
$bios = Try-Cim Win32_BIOS
$board = Try-Cim Win32_BaseBoard
if ($bios) {
    $date = try { ([datetime]$bios.ReleaseDate).ToString('yyyy-MM-dd') } catch { "$($bios.ReleaseDate)" }
    Add-Result 'BIOS' 'Firmware' 'INFO' ("{0} {1} · BIOS {2} vom {3}" -f $board.Manufacturer, $board.Product, $bios.SMBIOSBIOSVersion, $date)
}

# ------------------------------------------------------------------ CPU und Virtualisierung im BIOS
$cpu = @(Try-Cim Win32_Processor)[0]
$cs = Try-Cim Win32_ComputerSystem
$hypervisorRunning = $false
if ($cs) { $hypervisorRunning = [bool]$cs.HypervisorPresent }
if ($cpu) {
    Add-Result 'CPU' 'Prozessor' 'INFO' ("{0} · {1} Kerne / {2} Threads" -f $cpu.Name.Trim(), $cpu.NumberOfCores, $cpu.NumberOfLogicalProcessors)
    $isAmd = $cpu.Manufacturer -match 'AMD'
    $name = if ($isAmd) { 'SVM Mode (AMD-V)' } else { 'Intel VT-x' }
    # Läuft schon ein Hypervisor, meldet Windows die Firmware-Werte als "aus" – er könnte aber ohne sie nicht laufen.
    if ($hypervisorRunning) {
        Add-Result 'BIOS' $name 'OK' 'an (ein Hypervisor läuft bereits, das geht nur mit eingeschalteter Virtualisierung)'
    } elseif ($cpu.VirtualizationFirmwareEnabled) {
        Add-Result 'BIOS' $name 'OK' 'im BIOS eingeschaltet'
    } else {
        Add-Result 'BIOS' $name 'FAIL' 'im BIOS ausgeschaltet' `
            $(if ($isAmd) { 'BIOS (Entf/F2 beim Start) › Advanced › CPU Configuration › SVM Mode = Enabled, speichern (F10).' } else { 'BIOS › CPU/Advanced › Intel Virtualization Technology = Enabled.' })
    }
    if (-not $hypervisorRunning) {
        $slat = $cpu.SecondLevelAddressTranslationExtensions
        Add-Result 'CPU' 'SLAT (NPT/EPT)' $(if ($slat) { 'OK' } else { 'WARN' }) $(if ($slat) { 'vorhanden' } else { 'nicht gemeldet' })
    }
    if ($isAmd) {
        Add-Result 'CPU' 'Hersteller' 'WARN' 'AMD: WSM unterstützt AMD erst seit 0.2.6 und kaum erprobt. Erster Start kann bis zu 45 min schwarz bleiben – nicht abbrechen.'
    }
}

# ------------------------------------------------------------------ Windows-Features
$features = @(
    @{ Name = 'HypervisorPlatform';      Label = 'Windows-Hypervisor-Plattform'; Required = $true },
    @{ Name = 'VirtualMachinePlatform';  Label = 'VM-Plattform';                Required = $false },
    @{ Name = 'Microsoft-Hyper-V-All';   Label = 'Hyper-V';                     Required = $false },
    @{ Name = 'Microsoft-Windows-Subsystem-Linux'; Label = 'WSL';               Required = $false }
)
foreach ($f in $features) {
    $state = $null
    $feature = Try-Cim Win32_OptionalFeature -Filter "Name='$($f.Name)'"
    if ($feature) { $state = [int]$feature.InstallState }   # 1 an, 2 aus, 3 nicht vorhanden
    $text = switch ($state) { 1 { 'aktiviert' } 2 { 'deaktiviert' } 3 { 'nicht verfügbar' } default { 'unbekannt' } }
    if ($f.Required) {
        # Bewertet erst nach dem WHPX-Test unten: Windows meldet das Feature mitunter als aus,
        # obwohl die Schnittstelle (die WSM tatsächlich nutzt) funktioniert.
        $hvpState = $state; $hvpText = $text; $hvpLabel = $f.Label
    } else {
        Add-Result 'Features' $f.Label 'INFO' "$text (für WSM nicht nötig)"
    }
}

# ------------------------------------------------------------------ Hypervisor wirklich bereit? (derselbe Test wie WSM)
$whpxReady = $false
try {
    if (-not ('WsmCheck.Whp' -as [type])) {
        Add-Type -Namespace WsmCheck -Name Whp -MemberDefinition @'
[DllImport("WinHvPlatform.dll", ExactSpelling = true)]
public static extern int WHvGetCapability(int code, byte[] buffer, uint size, out uint written);
[DllImport("WinHvPlatform.dll", ExactSpelling = true)]
public static extern int WHvCreatePartition(out IntPtr partition);
[DllImport("WinHvPlatform.dll", ExactSpelling = true)]
public static extern int WHvSetPartitionProperty(IntPtr partition, int code, byte[] value, uint size);
[DllImport("WinHvPlatform.dll", ExactSpelling = true)]
public static extern int WHvSetupPartition(IntPtr partition);
[DllImport("WinHvPlatform.dll", ExactSpelling = true)]
public static extern int WHvDeletePartition(IntPtr partition);
'@
    }
    $buf = New-Object byte[] 64
    [uint32]$written = 0
    $hr = [WsmCheck.Whp]::WHvGetCapability(0, $buf, 64, [ref]$written)   # WHvCapabilityCodeHypervisorPresent
    $present = ($hr -eq 0) -and ([BitConverter]::ToInt32($buf, 0) -ne 0)
    if ($present) {
        # Eine leere VM-Partition anlegen und gleich wieder löschen – das prüft WSM beim Start auch.
        $part = [IntPtr]::Zero
        $hr1 = [WsmCheck.Whp]::WHvCreatePartition([ref]$part)
        $hr2 = 1; $hr3 = 1
        if ($hr1 -eq 0) {
            $hr2 = [WsmCheck.Whp]::WHvSetPartitionProperty($part, 0x1fff, [BitConverter]::GetBytes([uint32]1), 4)   # ProcessorCount = 1
            if ($hr2 -eq 0) { $hr3 = [WsmCheck.Whp]::WHvSetupPartition($part) }
            [void][WsmCheck.Whp]::WHvDeletePartition($part)
        }
        $whpxReady = ($hr1 -eq 0 -and $hr2 -eq 0 -and $hr3 -eq 0)
        Add-Result 'Hypervisor' 'WHPX (wie WSM)' $(if ($whpxReady) { 'OK' } else { 'FAIL' }) `
            $(if ($whpxReady) { 'Hypervisor läuft, eine Test-VM ließ sich anlegen und wieder löschen' } else { ('Hypervisor da, aber Test-VM scheiterte (hr={0:X8}/{1:X8}/{2:X8})' -f $hr1, $hr2, $hr3) }) `
            $(if (-not $whpxReady) { 'Andere Virtualisierer (alte VirtualBox/VMware, Emulatoren) schließen; Windows neu starten.' } else { '' })
    } else {
        Add-Result 'Hypervisor' 'WHPX (wie WSM)' 'FAIL' ('Hypervisor läuft nicht (hr={0:X8})' -f $hr) `
            'Virtualisierung im BIOS + Windows-Hypervisor-Plattform einschalten; Admin: bcdedit /set hypervisorlaunchtype auto; neu starten.'
    }
} catch [System.DllNotFoundException] {
    Add-Result 'Hypervisor' 'WHPX (wie WSM)' 'FAIL' 'WinHvPlatform.dll fehlt – die Windows-Hypervisor-Plattform ist nicht installiert' `
        'Admin-PowerShell: Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform  (danach neu starten)'
} catch {
    Add-Result 'Hypervisor' 'WHPX (wie WSM)' 'WARN' ("Test nicht möglich: {0}" -f $_.Exception.Message)
}

$hvpFix = 'Admin-PowerShell: Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform  (danach neu starten)'
if ($hvpState -eq 1) {
    Add-Result 'Features' $hvpLabel 'OK' $hvpText
} elseif ($whpxReady) {
    Add-Result 'Features' $hvpLabel 'WARN' "Windows meldet „$hvpText“, die Schnittstelle funktioniert aber (Test oben)" `
        "Zur Sicherheit einschalten – $hvpFix"
} else {
    Add-Result 'Features' $hvpLabel 'FAIL' $hvpText $hvpFix
}

if ($isAdmin) {
    try {
        $bcd = (& bcdedit /enum '{current}') 2>$null | Select-String -Pattern 'hypervisorlaunchtype'
        $val = if ($bcd) { ($bcd.Line -split '\s+')[-1] } else { '(nicht gesetzt = Auto)' }
        Add-Result 'Hypervisor' 'Starttyp (bcdedit)' $(if ($val -match 'Off') { 'FAIL' } else { 'OK' }) $val `
            $(if ($val -match 'Off') { 'Admin: bcdedit /set hypervisorlaunchtype auto  (danach neu starten)' } else { '' })
    } catch { }
}

$dg = Try-Cim Win32_DeviceGuard -Namespace 'root/Microsoft/Windows/DeviceGuard'
if ($dg) {
    $vbs = switch ([int]$dg.VirtualizationBasedSecurityStatus) { 0 { 'aus' } 1 { 'aktiviert, läuft nicht' } 2 { 'läuft' } default { 'unbekannt' } }
    Add-Result 'Hypervisor' 'VBS / Speicherintegrität' 'INFO' "$vbs (WSM kommt damit zurecht)"
}

# ------------------------------------------------------------------ RAM
if ($cs) {
    $gb = [math]::Round($cs.TotalPhysicalMemory / 1GB)
    $free = if ($os) { [math]::Round($os.FreePhysicalMemory * 1KB / 1GB, 1) } else { '?' }
    $st = if ($gb -ge 16) { 'OK' } elseif ($gb -ge 8) { 'WARN' } else { 'FAIL' }
    Add-Result 'RAM' 'Arbeitsspeicher' $st ("{0} GB, frei {1} GB" -f $gb, $free) `
        $(if ($gb -ge 24) { 'In WSM-Einstellungen 12–16 GB und 6–8 Kerne für macOS vergeben (Xcode + iOS-Simulator).' } elseif ($gb -ge 16) { 'In WSM 8 GB und 6 Kerne für macOS vergeben.' } else { 'Für den iOS-Simulator empfiehlt WSM mindestens 16 GB im PC.' })
}

# ------------------------------------------------------------------ Grafik / Vulkan
$gpus = @(Try-Cim Win32_VideoController)
foreach ($g in $gpus) {
    if (-not $g) { continue }
    $basic = $g.Name -match 'Basic Display|Basic Render'
    Add-Result 'Grafik' $g.Name $(if ($basic) { 'FAIL' } else { 'INFO' }) ("Treiber {0} vom {1}" -f $g.DriverVersion, $(try { ([datetime]$g.DriverDate).ToString('yyyy-MM-dd') } catch { '?' })) `
        $(if ($basic) { 'Richtigen Grafiktreiber von NVIDIA/AMD/Intel installieren.' } else { '' })
}
$vk = Join-Path $env:WINDIR 'System32\vulkan-1.dll'
if (Test-Path $vk) {
    $ver = (Get-Item $vk).VersionInfo.ProductVersion
    $api = $null
    $vkinfo = Get-Command vulkaninfo -ErrorAction SilentlyContinue
    if (-not $vkinfo -and (Test-Path (Join-Path $env:WINDIR 'System32\vulkaninfo.exe'))) { $vkinfo = Join-Path $env:WINDIR 'System32\vulkaninfo.exe' }
    if ($vkinfo) {
        try {
            $sum = & $vkinfo --summary 2>$null | Out-String
            $m = [regex]::Matches($sum, 'apiVersion\s*=\s*([\d\.]+)')
            if ($m.Count) { $api = ($m | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Descending | Select-Object -First 1) }
        } catch { }
    }
    $okApi = (-not $api) -or ([version]$api -ge [version]'1.3')
    Add-Result 'Grafik' 'Vulkan' $(if ($okApi) { 'OK' } else { 'WARN' }) ("vulkan-1.dll {0}{1}" -f $ver, $(if ($api) { ", Grafikkarte kann Vulkan $api" } else { '' })) `
        $(if (-not $okApi) { 'WSM fragt Vulkan 1.3 an: Grafiktreiber aktualisieren.' } else { '' })
} else {
    Add-Result 'Grafik' 'Vulkan' 'FAIL' 'vulkan-1.dll fehlt' 'Aktuellen Grafiktreiber installieren (bringt Vulkan mit).'
}

# ------------------------------------------------------------------ WebView2 (Oberfläche von WSM)
$wv = $null
foreach ($k in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
               'HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}') {
    try { $p = (Get-ItemProperty -Path $k -ErrorAction Stop).pv; if ($p -and $p -ne '0.0.0.0') { $wv = $p } } catch { }
}
Add-Result 'Software' 'WebView2 Runtime' $(if ($wv) { 'OK' } else { 'WARN' }) $(if ($wv) { "Version $wv" } else { 'nicht gefunden' }) `
    $(if (-not $wv) { 'Bei Windows 11 normalerweise dabei; sonst „Microsoft Edge WebView2 Runtime“ (Evergreen) von Microsoft installieren.' } else { '' })

# ------------------------------------------------------------------ Smart App Control (blockiert unsignierte Programme wie unsere selbst gebaute Setup.exe)
try {
    $sac = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy' -ErrorAction Stop).VerifiedAndReputablePolicyState
    $txt = switch ([int]$sac) { 0 { 'aus' } 1 { 'an' } 2 { 'Evaluierung' } default { "Wert $sac" } }
    Add-Result 'Software' 'Smart App Control' $(if ([int]$sac -eq 1) { 'WARN' } else { 'OK' }) $txt `
        $(if ([int]$sac -eq 1) { 'Blockiert unsignierte Programme – unsere selbst gebaute Setup.exe ist unsigniert.' } else { '' })
} catch {
    Add-Result 'Software' 'Smart App Control' 'INFO' 'nicht vorhanden (älteres Windows) – nichts zu tun'
}

# ------------------------------------------------------------------ Andere Virtualisierer (nur Info)
$others = @()
foreach ($n in 'VirtualBox', 'VMware Workstation', 'VMware Player', 'BlueStacks', 'LDPlayer', 'Nox', 'MEmu') {
    $hit = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall', 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
        Get-ItemProperty -ErrorAction SilentlyContinue | Where-Object { $_.PSObject.Properties['DisplayName'] -and $_.DisplayName -like "*$n*" } | Select-Object -First 1
    if ($hit) { $others += ("{0} {1}" -f $hit.DisplayName, $hit.DisplayVersion) }
}
Add-Result 'Software' 'Andere Virtualisierer' 'INFO' $(if ($others) { ($others -join '; ') + ' – laufen nicht gleichzeitig mit einer WSM-VM' } else { 'keine gefunden' })

# ------------------------------------------------------------------ Speicher
$mediaByLetter = @{}
try {
    foreach ($pd in Get-PhysicalDisk -ErrorAction Stop) {
        $parts = Get-Partition -DiskNumber $pd.DeviceId -ErrorAction SilentlyContinue | Where-Object DriveLetter
        foreach ($pt in $parts) { $mediaByLetter["$($pt.DriveLetter)"] = "$($pd.MediaType) / $($pd.BusType)" }
    }
} catch { }
$bestDrive = $null
foreach ($d in Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue) {
    $letter = $d.DeviceID.TrimEnd(':')
    $freeGB = [math]::Round($d.FreeSpace / 1GB)
    $media = $mediaByLetter[$letter]
    $isSsd = $media -match 'SSD|NVMe'
    $st = if ($freeGB -ge $NeedFreeGB -and ($isSsd -or -not $media)) { 'OK' } elseif ($freeGB -ge $NeedFreeGB) { 'WARN' } else { 'INFO' }
    $note = if ($freeGB -lt $NeedFreeGB) { "zu wenig für die VM (≥ $NeedFreeGB GB empfohlen)" } elseif (-not $isSsd -and $media) { 'Festplatte: geht, aber langsam' } else { 'geeignet für die macOS-VM' }
    Add-Result 'Speicher' ("{0} {1}" -f $d.DeviceID, $d.VolumeName) $st ("{0} GB frei von {1} GB · {2} · {3}" -f $freeGB, [math]::Round($d.Size / 1GB), $(if ($media) { $media } else { 'Typ unbekannt' }), $note)
    if ($st -eq 'OK' -and (-not $bestDrive -or $freeGB -gt $bestDrive.Free)) { $bestDrive = @{ Letter = $d.DeviceID; Free = $freeGB } }
}
$sys = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($env:SystemDrive)'" -ErrorAction SilentlyContinue
if ($sys -and $sys.FreeSpace -lt 10GB) {
    Add-Result 'Speicher' "$($env:SystemDrive) (Windows)" 'WARN' ("nur {0:N1} GB frei" -f ($sys.FreeSpace / 1GB)) `
        'Windows selbst und das WSM-Programm (ca. 230 MB, Standard %LOCALAPPDATA%\Programs\WSM) brauchen Platz: im Setup einen Ordner auf der VM-SSD wählen oder C: aufräumen.'
}
if ($bestDrive) {
    Add-Result 'Speicher' 'Empfehlung' 'OK' ("macOS-Speicherort in WSM vor dem Setup auf {0}\WSM legen" -f $bestDrive.Letter)
} else {
    Add-Result 'Speicher' 'Empfehlung' 'FAIL' "Keine SSD mit mindestens $NeedFreeGB GB frei" 'Platz schaffen; den WSM-Speicherort beim ersten Start in WSM wählen (bevor macOS geladen wird).'
}

# ------------------------------------------------------------------ Vorhandene WSM-Installation
$wsmApp = Join-Path $env:LOCALAPPDATA 'Programs\WSM'
$wsmData = Join-Path $env:LOCALAPPDATA 'WSM'
$rootTxt = Join-Path $wsmData 'root.txt'
$existing = @()
if (Test-Path $wsmApp) { $existing += "Programm in $wsmApp" }
if (Test-Path $rootTxt) { $existing += ('Speicherort ' + (Get-Content $rootTxt -TotalCount 1)) } elseif (Test-Path $wsmData) { $existing += "Daten in $wsmData" }
Add-Result 'WSM' 'Bereits installiert' 'INFO' $(if ($existing) { $existing -join '; ' } else { 'nein' })

# ------------------------------------------------------------------ Netz (macOS kommt von Apple, WSM-Teile von GitHub)
if (-not $SkipNetwork) {
    foreach ($u in 'https://github.com', 'https://swscan.apple.com', 'https://swcdn.apple.com', 'https://developer.apple.com') {
        try {
            $r = Invoke-WebRequest -Uri $u -Method Head -TimeoutSec 10 -UseBasicParsing -ErrorAction Stop
            Add-Result 'Netz' $u 'OK' "erreichbar (HTTP $($r.StatusCode))"
        } catch {
            $code = try { [int]$_.Exception.Response.StatusCode } catch { 0 }
            if ($code -gt 0) { Add-Result 'Netz' $u 'OK' "erreichbar (HTTP $code)" }
            else { Add-Result 'Netz' $u 'WARN' ("nicht erreichbar: {0}" -f $_.Exception.Message) 'DNS/Firewall prüfen (z. B. Technitium-Filterlisten).' }
        }
    }
}

# ------------------------------------------------------------------ Bauwerkzeuge (nur Info – gebaut wird auf GitHub)
function Find-Tool([string]$Name, [string[]]$Paths = @()) {
    $c = Get-Command $Name -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($p in $Paths) { if (Test-Path $p) { return $p } }
    return $null
}
$tools = [ordered]@{
    'Git'                = Find-Tool git
    'Rust (cargo)'       = Find-Tool cargo @("$env:USERPROFILE\.cargo\bin\cargo.exe")
    'CMake'              = Find-Tool cmake @("${env:ProgramFiles}\CMake\bin\cmake.exe")
    'MSYS2'              = Find-Tool msys2 @('C:\msys64\usr\bin\bash.exe')
    'Inno Setup'         = Find-Tool ISCC @("${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe", "${env:ProgramFiles}\Inno Setup 6\ISCC.exe")
}
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$tools['Visual Studio C++'] = if (Test-Path $vswhere) { & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property displayName 2>$null } else { $null }
foreach ($k in $tools.Keys) {
    Add-Result 'Bauwerkzeug' $k 'INFO' $(if ($tools[$k]) { "vorhanden ($($tools[$k]))" } else { 'nicht installiert – wird nicht gebraucht, wir bauen auf GitHub' })
}

# ------------------------------------------------------------------ Zusammenfassung + Bericht
$fails = @($results | Where-Object Status -eq 'FAIL')
$warns = @($results | Where-Object Status -eq 'WARN')
Write-Host ''
if ($fails.Count -eq 0) {
    Write-Host ("Bereit für WSM. {0} Hinweis(e)." -f $warns.Count) -ForegroundColor Green
} else {
    Write-Host ("Noch nicht bereit: {0} Punkt(e) fehlen, {1} Hinweis(e)." -f $fails.Count, $warns.Count) -ForegroundColor Red
    foreach ($f in $fails) { Write-Host ("  - {0}: {1}" -f $f.Check, $f.Fix) -ForegroundColor Red }
}

$stamp = Get-Date -Format 'yyyy-MM-dd HH:mm'
$txtPath = Join-Path $PSScriptRoot 'wsm-check-report.txt'
$jsonPath = Join-Path $PSScriptRoot 'wsm-check-report.json'
$lines = @("WSM-Bereitschaftsprüfung $stamp (PowerShell $($PSVersionTable.PSVersion), Admin: $isAdmin)", '')
$lines += $results | ForEach-Object { "[{0}] {1} / {2}: {3}{4}" -f $_.Status, $_.Area, $_.Check, $_.Detail, $(if ($_.Fix) { "  → $($_.Fix)" } else { '' }) }
$lines | Set-Content -Path $txtPath -Encoding UTF8
[pscustomobject]@{ date = $stamp; admin = $isAdmin; ready = ($fails.Count -eq 0); results = $results } |
    ConvertTo-Json -Depth 4 | Set-Content -Path $jsonPath -Encoding UTF8
Write-Host ''
Write-Host "Bericht: $txtPath" -ForegroundColor DarkGray
