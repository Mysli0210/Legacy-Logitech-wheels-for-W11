<#
Finds old Logitech kernel drivers that stop Memory Integrity (Core Isolation)
from being turned on, and optionally removes their driver packages.

These come from Logitech Gaming Software and from this repository's
kernel-driver package. Windows keeps them after the software is uninstalled,
in two places, and Memory Integrity refuses to turn on while they are there:
  - driver packages in the driver store (removed with pnputil)
  - driver services with their .sys file in System32\drivers, which removing
    a driver package leaves behind
The wheel setup in this folder needs none of them.

    .\Remove-LegacyLogitechDrivers.ps1           list matching packages (changes nothing)
    .\Remove-LegacyLogitechDrivers.ps1 -Remove   ask about each package and remove the ones you confirm

Before removing: Logitech Gaming Software uses these drivers for some older
keyboards, mice and headsets. G HUB does not.
Run as Administrator.
#>
param(
    [switch]$Remove,
    [string[]]$Names = @(
        # Reported by Windows Security as incompatible with Memory Integrity
        'WmBEnum.sys', 'WmXlCore.sys', 'WmVirHid.sys', 'WmFilter.sys',
        # This repository's kernel-driver package
        'WmHidLo.sys', 'LGJoyHidFilter32.sys', 'LGJoyHidFilter64.sys', 'LGJoyHidLo32.sys', 'LGJoyHidLo64.sys'
    )
)
$ErrorActionPreference = 'Stop'

$p = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this script as Administrator.' }

# Reads Provider and DriverVer from an INF's [Version] section, resolving %strings%.
function Get-InfInfo([string]$path) {
    $section = ''; $ver = @{}; $str = @{}
    foreach ($line in Get-Content -LiteralPath $path -ErrorAction SilentlyContinue) {
        $l = ($line -replace ';.*$', '').Trim()
        if ($l -match '^\[(.+)\]$') { $section = $Matches[1].ToLower(); continue }
        if ($l -notmatch '^([^=]+?)\s*=\s*(.*)$') { continue }
        $k = $Matches[1].ToLower(); $v = $Matches[2].Trim().Trim('"')
        if ($section -eq 'version') { $ver[$k] = $v }
        elseif ($section -eq 'strings' -and -not $str.ContainsKey($k)) { $str[$k] = $v }
    }
    $provider = $ver['provider']
    if ($provider -match '^%(.+)%$' -and $str.ContainsKey($Matches[1].ToLower())) { $provider = $str[$Matches[1].ToLower()] }
    $date, $version = ($ver['driverver'] -split ',', 2) | ForEach-Object { $_.Trim() }
    [pscustomobject]@{ Provider = $provider; Date = $date; Version = $version }
}

Write-Host 'Searching the driver store...'
$repo = Join-Path $env:SystemRoot 'System32\DriverStore\FileRepository'
$hits = @(Get-ChildItem $repo -Recurse -Include $Names -ErrorAction SilentlyContinue)

# Each published package (C:\Windows\INF\oemNN.inf) is a byte-for-byte copy of
# the INF in its driver-store folder, so match them by hash. This avoids the
# DISM cmdlets, which fail in PowerShell 7 ("Class not registered").
$published = @{}
foreach ($oem in Get-ChildItem (Join-Path $env:SystemRoot 'INF') -Filter 'oem*.inf' -ErrorAction SilentlyContinue) {
    $published[(Get-FileHash -LiteralPath $oem.FullName -Algorithm SHA256).Hash] = $oem.Name
}

$found = foreach ($hit in $hits) {
    # The package folder is the first folder under FileRepository.
    $rel = $hit.FullName.Substring($repo.Length).TrimStart('\')
    $pkgDir = Join-Path $repo ($rel -split '\\')[0]
    $inf = Get-ChildItem -LiteralPath $pkgDir -Filter '*.inf' -ErrorAction SilentlyContinue | Select-Object -First 1
    $pkg = if ($inf) { $published[(Get-FileHash -LiteralPath $inf.FullName -Algorithm SHA256).Hash] }
    $info = if ($inf) { Get-InfInfo $inf.FullName }
    [pscustomobject]@{
        Package  = if ($pkg) { $pkg } else { '(not registered)' }
        Inf      = Split-Path $pkgDir -Leaf
        Provider = $info.Provider
        Version  = $info.Version
        Date     = $info.Date
        Files    = $hit.Name
    }
}
# One row per package, listing all its matching files.
$found = @(foreach ($g in ($found | Group-Object Inf)) {
    $r = $g.Group[0]
    $r.Files = (($g.Group.Files) | Sort-Object -Unique) -join ', '
    $r
})
$found = @($found | Sort-Object Package, Inf -Unique)

# ---- Leftover driver services --------------------------------------------------
# A service whose ImagePath points at one of the files, plus any device or device
# class that still lists it as an upper or lower filter. A filter that is still
# referenced must be removed from those lists first, or the device stops working.

function Resolve-ImagePath([string]$p) {
    if (-not $p) { return $null }
    $p = $p.Trim('"') -replace '^\\\?\?\\', ''
    $p = $p -replace '^(?i)\\SystemRoot', $env:SystemRoot
    if ($p -match '^(?i)system32\\') { $p = Join-Path $env:SystemRoot $p }
    return $p
}

$svcRoot = 'HKLM:\SYSTEM\CurrentControlSet\Services'
$services = @(foreach ($k in Get-ChildItem $svcRoot -ErrorAction SilentlyContinue) {
    $img = (Get-ItemProperty -LiteralPath $k.PSPath -Name ImagePath -ErrorAction SilentlyContinue).ImagePath
    if ($img -and ($Names -contains (Split-Path $img -Leaf))) {
        $file = Resolve-ImagePath $img
        [pscustomobject]@{ Service = $k.PSChildName; ImagePath = $img; File = $file; FileExists = [bool]($file -and (Test-Path -LiteralPath $file)) }
    }
})

# Driver files left in System32\drivers with no service pointing at them.
$driverDir = Join-Path $env:SystemRoot 'System32\drivers'
$orphans = @(foreach ($n in $Names) {
    $p = Join-Path $driverDir $n
    if ((Test-Path -LiteralPath $p) -and -not ($services | Where-Object { $_.File -and ($_.File -ieq $p) })) {
        Get-Item -LiteralPath $p -Force
    }
})

# Deletes a driver file, taking ownership first if Windows refuses.
function Remove-DriverFile([string]$path) {
    try { Remove-Item -LiteralPath $path -Force -ErrorAction Stop; Write-Host "  Deleted $path"; return }
    catch { Write-Host "  First attempt failed ($($_.Exception.Message)); taking ownership and retrying" }
    takeown.exe /f $path /a | Out-Null
    icacls.exe $path /grant '*S-1-5-32-544:F' | Out-Null
    try { Remove-Item -LiteralPath $path -Force -ErrorAction Stop; Write-Host "  Deleted $path" }
    catch { Write-Warning "Could not delete ${path}: $($_.Exception.Message)" }
}

# Keys that can carry UpperFilters/LowerFilters: device classes and Logitech device instances.
$filterKeys = @(Get-ChildItem 'HKLM:\SYSTEM\CurrentControlSet\Control\Class' -ErrorAction SilentlyContinue)
foreach ($bus in 'USB', 'HID') {
    foreach ($dev in Get-ChildItem "HKLM:\SYSTEM\CurrentControlSet\Enum\$bus" -ErrorAction SilentlyContinue | Where-Object PSChildName -like 'VID_046D*') {
        $filterKeys += @(Get-ChildItem -LiteralPath $dev.PSPath -ErrorAction SilentlyContinue)
    }
}
$refs = @(foreach ($k in $filterKeys) {
    foreach ($v in 'UpperFilters', 'LowerFilters') {
        $list = @((Get-ItemProperty -LiteralPath $k.PSPath -Name $v -ErrorAction SilentlyContinue).$v)
        foreach ($svc in $services) {
            if ($list -contains $svc.Service) {
                [pscustomobject]@{ Service = $svc.Service; Key = $k.Name; Value = $v; PSPath = $k.PSPath }
            }
        }
    }
})

if ($found.Count -eq 0 -and $services.Count -eq 0 -and $orphans.Count -eq 0) {
    Write-Host 'None found. If Memory Integrity still will not turn on, check the drivers Windows Security lists.' -ForegroundColor Green
    return
}

if ($found.Count -gt 0) {
    Write-Host 'Driver packages:'
    $found | Format-Table Package, Inf, Provider, Version, Date, Files -AutoSize | Out-Host
}
if ($services.Count -gt 0) {
    Write-Host 'Leftover driver services:'
    $services | Format-Table Service, ImagePath, FileExists -AutoSize | Out-Host
    if ($refs.Count -gt 0) {
        Write-Host 'Still listed as a filter by:'
        $refs | Format-Table Service, Value, Key -AutoSize | Out-Host
    } else {
        Write-Host '  No device or device class lists them as a filter.'
        Write-Host ''
    }
}

if ($orphans.Count -gt 0) {
    Write-Host 'Leftover driver files with no service:'
    $orphans | Format-Table FullName, Length, LastWriteTime -AutoSize | Out-Host
}

if (-not $Remove) {
    Write-Host 'Nothing was changed. Run again with -Remove to choose what to remove.'
    return
}

$restart = $false
foreach ($f in $found) {
    if ($f.Package -notlike 'oem*.inf') {
        Write-Warning "$($f.Inf) is not registered as a driver package, so pnputil cannot remove it. Skipped."
        continue
    }
    $answer = Read-Host "Remove driver package $($f.Package) ($($f.Inf), $($f.Provider) $($f.Version): $($f.Files))? [y/N]"
    if ($answer -notmatch '^(y|yes)$') { continue }
    pnputil /delete-driver $f.Package /uninstall | Out-Host
    switch ($LASTEXITCODE) {
        0       { }
        3010    { $restart = $true }
        default { Write-Warning "pnputil returned $LASTEXITCODE for $($f.Package)." }
    }
}

foreach ($svc in $services) {
    $mine = @($refs | Where-Object Service -eq $svc.Service)
    $what = "service '$($svc.Service)' ($($svc.ImagePath))"
    if ($mine.Count) { $what += " and its entry in $($mine.Count) filter list(s)" }
    if ($svc.FileExists) { $what += ", and delete $($svc.File)" }
    $answer = Read-Host "Remove $($what)? [y/N]"
    if ($answer -notmatch '^(y|yes)$') { continue }

    $ok = $true
    foreach ($r in $mine) {
        try {
            $list = @((Get-ItemProperty -LiteralPath $r.PSPath -Name $r.Value).($r.Value) | Where-Object { $_ -ne $svc.Service })
            if ($list.Count) { Set-ItemProperty -LiteralPath $r.PSPath -Name $r.Value -Value ([string[]]$list) -Type MultiString }
            else { Remove-ItemProperty -LiteralPath $r.PSPath -Name $r.Value }
            Write-Host "  Removed $($svc.Service) from $($r.Value) of $($r.Key)"
        } catch {
            Write-Warning "Could not edit $($r.Value) of $($r.Key): $($_.Exception.Message)"
            $ok = $false
        }
    }
    if (-not $ok) { Write-Warning "Left service '$($svc.Service)' in place because a device still lists it."; continue }

    sc.exe stop $svc.Service 2>&1 | Out-Null
    $out = sc.exe delete $svc.Service 2>&1
    switch ($LASTEXITCODE) {
        0       { Write-Host "  Deleted service $($svc.Service)" }
        1072    { Write-Host "  Service $($svc.Service) is marked for deletion; it goes at the next restart." }
        1060    { Write-Host "  Service $($svc.Service) was already gone." }
        default { Write-Warning "sc.exe delete $($svc.Service) failed ($LASTEXITCODE): $($out -join ' ')"; continue }
    }
    $restart = $true
    if ($svc.FileExists) { Remove-DriverFile $svc.File }
}

foreach ($o in $orphans) {
    $answer = Read-Host "Delete leftover driver file $($o.FullName)? [y/N]"
    if ($answer -match '^(y|yes)$') { Remove-DriverFile $o.FullName }
}

# Report what is left, so a failed step is visible.
$left = @(foreach ($svc in $services) {
    sc.exe query $svc.Service 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 1060) { "service $($svc.Service)" }
    if ($svc.File -and (Test-Path -LiteralPath $svc.File)) { $svc.File }
}) + @($orphans | Where-Object { Test-Path -LiteralPath $_.FullName } | ForEach-Object FullName)
if ($left.Count -gt 0) {
    Write-Host ''
    Write-Host 'Still present (a service marked for deletion goes at the next restart):' -ForegroundColor Yellow
    $left | ForEach-Object { Write-Host "  $_" }
}

Write-Host ''
Write-Host 'Done. Restart, then turn Memory Integrity on in Windows Security > Device security > Core isolation and restart again.' -ForegroundColor Green
if ($restart) { Write-Host 'A restart is needed before the removed drivers are fully gone.' -ForegroundColor Yellow }
