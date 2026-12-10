<#
Legacy Logitech wheels (Driving Force Pro, G25, Driving Force GT, G27) on
Windows 10/11 WITHOUT kernel drivers. Memory Integrity (Core Isolation),
Secure Boot and driver signature enforcement can all stay on.

Two parts, both user mode:
  1. Force feedback: Logitech's own signed effect driver (wmjoyfrc.dll /
     wmjoyf32.dll from the repository root) is registered with DirectInput
     using the same registry entries Logitech's wmjoyhid.inf writes
     (wheel-registry.json, generated from that INF by tools\gen_registry.py).
     The DLL reaches the wheel through the normal HID driver; it imports no
     DeviceIoControl, so it does not need WmHidLo.sys or WmFilter.sys.
  2. Native mode: LogitechWheelSwitch.ps1 runs at logon as a scheduled task,
     switches the wheel out of Driving Force EX compatibility mode when it is
     plugged in, and sets the rotation range.

    .\Install-Wheels.ps1                 install (range 900, or the saved value)
    .\Install-Wheels.ps1 -Range 540      install and set the range to 540 degrees
    .\Install-Wheels.ps1 -Uninstall      remove everything this script added
Run as Administrator.
#>
param(
    [switch]$Uninstall,
    [ValidateScript({ $_ -eq 0 -or ($_ -ge 40 -and $_ -le 900) })][int]$Range = -1
)
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -eq 'Core') {
    # Get-WindowsDriver (DISM) fails in PowerShell 7 with 'Class not registered'.
    throw 'Run this with Windows PowerShell (powershell.exe), or double-click _Install_Wheels.bat.'
}

$InstallDir  = Join-Path $env:ProgramFiles 'Legacy Logitech Wheels'
$BackupDir   = Join-Path $InstallDir 'registry-backup'
$Manifest    = Join-Path $InstallDir 'installed-keys.txt'
$ConfigKey   = 'SOFTWARE\Legacy Logitech Wheels'
$TaskName    = 'Legacy Logitech Wheels mode switch'
$Marker      = 'InstalledBy'
$MarkerText  = 'Install-Wheels.ps1'
$OemRoot     = 'System\CurrentControlSet\Control\MediaProperties\PrivateProperties\Joystick\OEM'

# Logitech-signed binaries from the repository root, pinned by hash
# (same files and hashes as G940\Install-G940-FFB.ps1).
$Dlls = @(
    @{ Name = 'wmjoyfrc.dll'; Sha256 = 'ADF48CCB99127A41DDEA7B58639F873C99F94ADDB5AC9FD09E2EC808F6CDCE79' },
    @{ Name = 'wmjoyf32.dll'; Sha256 = '7F44A6E74A90859C94451E06D0310F3CAC317D2B93B44E5E8F0E5B3CADB0E08F' }
)
$OwnFiles = 'LogitechWheelSwitch.ps1', 'WheelFFBCheck.exe'

function Step([string]$t) { Write-Host ''; Write-Host "== $t" -ForegroundColor Cyan }
function Ask([string]$q) { (Read-Host "$q [y/N]") -match '^(y|yes)$' }

function Assert-Admin {
    $p = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run this script as Administrator.' }
}

$HKLM = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64')

# Top-level key an entry belongs to: the CLSID key, or the OEM VID/PID key.
function Get-TopKey([string]$key) {
    $sub = $key -replace '^HKLM\\', ''
    if ($sub -match '^(SOFTWARE\\Classes\\(WOW6432Node\\)?CLSID\\\{[^}]+\})') { return $Matches[1] }
    if ($sub -match '^(System\\CurrentControlSet\\Control\\MediaProperties\\PrivateProperties\\Joystick\\OEM\\VID_[0-9A-F]{4}&PID_[0-9A-F]{4})') { return $Matches[1] }
    throw "Unexpected registry key in wheel-registry.json: $key"
}

# reg.exe writes its success message to stderr, which $ErrorActionPreference = 'Stop'
# would turn into a terminating error. Run it with errors relaxed and check the exit code.
function Invoke-Reg {
    $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { & reg.exe @args 2>&1 | Out-Null; $LASTEXITCODE } finally { $ErrorActionPreference = $old }
}

# True if the key carries our marker, or is a COM key whose DLL is in our install folder
# (wmjoyfrc.dll re-registers its own config CLSID when loaded, which can drop the marker).
function Test-OurKey([string]$sub) {
    $k = $HKLM.OpenSubKey($sub)
    if (-not $k) { return $false }
    try {
        if ($k.GetValue($Marker) -eq $MarkerText) { return $true }
        $srv = $k.OpenSubKey('InProcServer32')
        if ($srv) { $dll = [string]$srv.GetValue(''); $srv.Close(); return $dll -like "$InstallDir\*" }
        return $false
    } finally { $k.Close() }
}

function Test-Key([string]$sub) { $k = $HKLM.OpenSubKey($sub); if ($k) { $k.Close(); $true } else { $false } }

function Get-WheelPackages {
    @(Get-WindowsDriver -Online | Where-Object { (Split-Path $_.OriginalFileName -Leaf) -ieq 'wmjoyhid.inf' })
}

function Get-MemoryIntegrity {
    $k = 'HKLM:\SYSTEM\CurrentControlSet\Control\DeviceGuard\Scenarios\HypervisorEnforcedCodeIntegrity'
    (Get-ItemProperty $k -ErrorAction SilentlyContinue).Enabled -eq 1
}

function Stop-Watchers {
    Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" |
        Where-Object { $_.CommandLine -like '*LogitechWheelSwitch.ps1*-Watch*' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Remove-OurKeys {
    if (-not (Test-Path $Manifest)) { return }
    foreach ($sub in Get-Content $Manifest) {
        if (-not $sub) { continue }
        $ours = Test-OurKey $sub
        if ($ours) { $HKLM.DeleteSubKeyTree($sub); Write-Host "  Removed HKLM\$sub" }
        elseif (Test-Key $sub) { Write-Warning "HKLM\$sub was changed by something else; left in place." }
    }
    # Put back whatever was there before we installed.
    if (Test-Path $BackupDir) {
        foreach ($f in Get-ChildItem $BackupDir -Filter *.reg) {
            if ((Invoke-Reg import $f.FullName) -eq 0) { Write-Host "  Restored $($f.BaseName)" } else { Write-Warning "Could not restore $($f.Name)" }
        }
    }
    Remove-Item $Manifest -Force
}

Assert-Admin

# ---------------------------------------------------------------- uninstall --
if ($Uninstall) {
    Step 'Stopping the mode-switch watcher'
    Stop-Watchers
    if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
        Write-Host "  Removed scheduled task '$TaskName'"
    }
    Step 'Removing force feedback registration'
    Remove-OurKeys
    if (Test-Key $ConfigKey) { $HKLM.DeleteSubKeyTree($ConfigKey); Write-Host "  Removed HKLM\$ConfigKey" }
    Step 'Removing files'
    if (Test-Path $InstallDir) {
        try { Remove-Item $InstallDir -Recurse -Force; Write-Host "  Removed $InstallDir" }
        catch { Write-Warning "Could not remove all of $InstallDir (a game may still have the DLL loaded). Close games and run uninstall again." }
    }
    Write-Host ''
    Write-Host 'Uninstall complete. Unplug and replug the wheel.' -ForegroundColor Green
    return
}

# ------------------------------------------------------------------ install --
$RepoRoot = Split-Path $PSScriptRoot -Parent
$RegFile  = Join-Path $PSScriptRoot 'wheel-registry.json'

Step 'Checking for the kernel-driver package'
$pk = Get-WheelPackages
if ($pk.Count -gt 0) {
    Write-Host '  The repository''s kernel-driver package (wmjoyhid.inf) is installed. Its WmHidLo/WmFilter'
    Write-Host '  filters are what need Memory Integrity off, and they would also sit on top of the wheel.'
    foreach ($p in $pk) { Write-Host ('    {0}  provider: {1}  version: {2}' -f $p.Driver, $p.ProviderName, $p.Version) }
    if (-not (Ask 'Remove it now? (required for this setup)')) { throw 'Kernel-driver package still installed. Remove it (or run _Uninstall.bat) and try again.' }
    foreach ($p in $pk) {
        pnputil /delete-driver $p.Driver /uninstall /force | Out-Host
        if ($LASTEXITCODE -notin 0, 3010) { throw "pnputil returned $LASTEXITCODE for $($p.Driver)" }
    }
} else {
    Write-Host '  Not installed. Good.'
}

foreach ($subject in @("CN=Mysli's driver certificate")) {
    $certs = @(foreach ($store in 'Root', 'TrustedPublisher') { Get-ChildItem "Cert:\LocalMachine\$store" | Where-Object Subject -eq $subject })
    if ($certs.Count -gt 0) {
        Step "Driver-signing certificate '$($subject.Substring(3))' is trusted"
        Write-Host '  This setup needs no driver-signing certificate.'
        if (Ask 'Remove it from Trusted Root and Trusted Publishers? (recommended)') {
            foreach ($c in $certs) { Remove-Item $c.PSPath; Write-Host "  Removed $($c.Thumbprint) from $($c.PSParentPath -replace '.*::','')" }
        }
    }
}

Step 'Checking files'
foreach ($dll in $Dlls) {
    $src = Join-Path $RepoRoot $dll.Name
    if (-not (Test-Path $src)) { throw "Missing $($dll.Name) in $RepoRoot" }
    $hash = (Get-FileHash $src -Algorithm SHA256).Hash
    if ($hash -ne $dll.Sha256) { throw "$($dll.Name) hash mismatch ($hash). Refusing to install a modified DLL." }
    # Windows checks a matching system catalog before the file's own signature,
    # so Get-AuthenticodeSignature can report the catalog's signer (for example
    # Microsoft's driver-signing certificate) instead of Logitech. In that case
    # read the file's embedded signer directly. The pinned hash above is what
    # ties the file to the exact Logitech-signed version that was reviewed.
    $sig = Get-AuthenticodeSignature $src
    if ($sig.SignatureType -eq 'Embedded') {
        if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notmatch 'O=Logitech') {
            throw "$($dll.Name): embedded signature is $($sig.Status), signer '$($sig.SignerCertificate.Subject)'."
        }
        Write-Host "  OK  $($dll.Name) (hash pinned, Logitech signature valid)"
    } else {
        $embedded = [Security.Cryptography.X509Certificates.X509Certificate]::CreateFromSignedFile($src)
        if ($embedded.Subject -notmatch 'O=Logitech') { throw "$($dll.Name): embedded signer is '$($embedded.Subject)', not Logitech." }
        Write-Host "  OK  $($dll.Name) (hash pinned, signed by Logitech; Windows also matched it to a $($sig.Status) catalog)"
    }
}
foreach ($f in $OwnFiles + 'wheel-registry.json') {
    if (-not (Test-Path (Join-Path $PSScriptRoot $f))) { throw "Missing $f next to this script." }
}
$entries = Get-Content $RegFile -Raw | ConvertFrom-Json

Step "Copying files to $InstallDir"
Stop-Watchers
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
# Copy only what is missing or different: DirectInput keeps the DLL loaded in any
# program that has the wheel open (Steam, a game), and a loaded DLL can't be replaced.
function Copy-IfChanged([string]$src) {
    $dst = Join-Path $InstallDir (Split-Path $src -Leaf)
    if ((Test-Path $dst) -and (Get-FileHash $dst).Hash -eq (Get-FileHash $src).Hash) { return }
    try { Copy-Item $src $dst -Force }
    catch { throw "Could not update $dst ($($_.Exception.Message)). Close games, Steam and other programs that use the wheel, then run the installer again." }
}
foreach ($dll in $Dlls) { Copy-IfChanged (Join-Path $RepoRoot $dll.Name) }
foreach ($f in $OwnFiles) { Copy-IfChanged (Join-Path $PSScriptRoot $f) }
# The logon task runs the copy in Program Files, which only administrators can
# change, not the copy in your clone.

Step 'Registering force feedback with DirectInput'
Remove-OurKeys   # clean up an earlier install of ours first
$tops = @($entries | ForEach-Object { Get-TopKey $_.Key } | Sort-Object -Unique)
New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
foreach ($sub in $tops) {
    if (Test-Key $sub) {
        $file = Join-Path $BackupDir (($sub -replace '[\\{}&]', '_') + '.reg')
        if (-not (Test-Path $file)) {
            if ((Invoke-Reg export "HKLM\$sub" $file /y /reg:64) -ne 0) { throw "Could not back up HKLM\$sub" }
            Write-Host "  Backed up existing HKLM\$sub"
        }
        $HKLM.DeleteSubKeyTree($sub)
    }
}
Set-Content -Path $Manifest -Value $tops

foreach ($e in $entries) {
    $k = $HKLM.CreateSubKey(($e.Key -replace '^HKLM\\', ''))
    switch ($e.Type) {
        'String' { $k.SetValue($e.Name, ($e.Value -replace '\{INSTALLDIR\}', $InstallDir), 'String') }
        'Binary' { $k.SetValue($e.Name, [byte[]]@($e.Value), 'Binary') }
        'DWord'  { $k.SetValue($e.Name, [int]$e.Value, 'DWord') }
    }
    $k.Close()
}
foreach ($sub in $tops) { $k = $HKLM.CreateSubKey($sub); $k.SetValue($Marker, $MarkerText, 'String'); $k.Close() }
Write-Host "  Wrote $($entries.Count) values under $($tops.Count) keys (Driving Force EX/Pro, G25, DFGT, G27)"

Step 'Saving settings'
$cfg = $HKLM.CreateSubKey($ConfigKey)
if ($Range -ge 0) { $cfg.SetValue('Range', $Range, 'DWord') }
elseif ($null -eq $cfg.GetValue('Range')) { $cfg.SetValue('Range', 900, 'DWord') }
Write-Host "  Rotation range: $($cfg.GetValue('Range')) degrees (0 = leave the wheel's own setting)"
$cfg.Close()

Step 'Creating the logon task for the mode switch'
$user = (Get-CimInstance Win32_ComputerSystem).UserName
if (-not $user) { $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name }
$script = Join-Path $InstallDir 'LogitechWheelSwitch.ps1'
# conhost --headless runs PowerShell with no window at all. -WindowStyle Hidden is
# not enough on Windows 11 when Windows Terminal is the default console: it leaves
# an empty terminal window, and closing that window kills the watcher.
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\conhost.exe" `
    -Argument "--headless `"$ps`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$script`" -Watch"
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $user
$principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'Switches legacy Logitech wheels to native mode when plugged in (Legacy-Logitech-wheels-for-W11, Wheels folder).' -Force | Out-Null
Start-ScheduledTask -TaskName $TaskName
Write-Host "  Task '$TaskName' runs at logon for $user (not elevated) and is running now."
Write-Host "  Log: %LOCALAPPDATA%\Legacy Logitech Wheels\switch.log"

Step 'Security state'
Write-Host "  Memory Integrity: $(if (Get-MemoryIntegrity) { 'ON (fine, nothing here needs it off)' } else { 'off (you can turn it back on)' })"
$ts = (bcdedit /enum '{current}' | Out-String) -match '(?im)^\s*testsigning\s+Yes'
if ($ts) { Write-Host '  Test signing is ON. This setup does not need it: bcdedit /set testsigning off, then restart.' -ForegroundColor Yellow }

Write-Host ''
Write-Host 'Done. Plug in the wheel (or unplug and replug it). It should calibrate and turn lock to lock.' -ForegroundColor Green
Write-Host "Then run `"$InstallDir\WheelFFBCheck.exe`" to confirm force feedback."
