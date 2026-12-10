<#
Switches legacy Logitech wheels (Driving Force Pro, G25, Driving Force GT, G27)
from "Driving Force EX" compatibility mode into their native mode, then sets
the rotation range. User mode only: it talks to the wheel through the normal
Windows HID driver, so no kernel driver, test signing or Core Isolation change
is needed.

When a legacy wheel is plugged in it reports itself as a Driving Force EX
(USB PID C294) with a 200 degree range, no clutch and a combined pedal axis.
It only becomes a G25/G27/DFGT/DFP once software sends it a mode-switch
command. Logitech did that in the WmHidLo.sys kernel filter; this script
does it from user mode. The command bytes and the model detection (by USB
bcdDevice) follow the Linux kernel's hid-lg4ff driver.

    .\LogitechWheelSwitch.ps1 -List           show Logitech wheels and their mode (sends nothing)
    .\LogitechWheelSwitch.ps1 -Once           switch any wheel now, set range, then exit
    .\LogitechWheelSwitch.ps1 -Watch          keep running and handle wheels as they are plugged in
    .\LogitechWheelSwitch.ps1 -Once -Range 540

-Range defaults to the value saved by the installer
(HKLM\SOFTWARE\Legacy Logitech Wheels\Range), else 900. 0 leaves range alone.
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(ParameterSetName = 'List')][switch]$List,
    [Parameter(ParameterSetName = 'Once', Mandatory)][switch]$Once,
    [Parameter(ParameterSetName = 'Watch', Mandatory)][switch]$Watch,
    [ValidateScript({ $_ -eq 0 -or ($_ -ge 40 -and $_ -le 900) })][int]$Range = -1,
    [ValidateRange(500, 60000)][int]$IntervalMs = 2000
)
$ErrorActionPreference = 'Stop'

if (-not ('LegacyWheels.Switcher' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace LegacyWheels {

public class Wheel {
    public string Path;
    public ushort Pid;
    public ushort Version;
    public int OutputLength;
    public string Mode;       // what the wheel is reporting itself as right now
    public ushort RealPid;    // what it actually is (0 if unknown)
    public string RealName;
}

public static class Switcher {
    const ushort Vid = 0x046D;
    public const ushort DFEX = 0xC294, DFP = 0xC298, G25 = 0xC299, DFGT = 0xC29A, G27 = 0xC29B, G29 = 0xC24F;

    public static string Name(ushort pid) {
        switch (pid) {
            case DFEX: return "Driving Force EX (compatibility mode)";
            case DFP:  return "Driving Force Pro";
            case G25:  return "G25";
            case DFGT: return "Driving Force GT";
            case G27:  return "G27";
            case G29:  return "G29";
            default:   return null;
        }
    }

    // Real model of a wheel in DF-EX mode, from bcdDevice. Same checklist and
    // order as lg4ff_main_checklist in the Linux kernel (G29 first, so it is
    // not mistaken for a DFGT).
    public static ushort Identify(ushort version) {
        if ((version & 0xfff8) == 0x1350) return G29;
        if ((version & 0xff00) == 0x8900) return G29;
        if ((version & 0xff00) == 0x1300) return DFGT;
        if ((version & 0xfff0) == 0x1230) return G27;
        if ((version & 0xff00) == 0x1200) return G25;
        if ((version & 0xf000) == 0x1000) return DFP;
        return 0;   // a real Driving Force EX, or unknown: leave it alone
    }

    // Native-mode switch commands (lg4ff_get_mode_switch_command, target = real model).
    static readonly byte[] Revert   = { 0xf8, 0x0a, 0x00, 0x00, 0x00, 0x00, 0x00 }; // revert mode on USB reset
    public static byte[][] SwitchCommand(ushort real) {
        switch (real) {
            case DFP:  return new[] { new byte[] { 0xf8, 0x01, 0, 0, 0, 0, 0 } };
            case G25:  return new[] { new byte[] { 0xf8, 0x10, 0, 0, 0, 0, 0 } };
            case DFGT: return new[] { Revert, new byte[] { 0xf8, 0x09, 0x03, 0x01, 0, 0, 0 } };
            case G27:  return new[] { Revert, new byte[] { 0xf8, 0x09, 0x04, 0x01, 0, 0, 0 } };
            default:   return null;   // G29 is left to G HUB
        }
    }

    // Rotation range (lg4ff_set_range_g25 / lg4ff_set_range_dfp).
    public static byte[][] RangeCommand(ushort pid, int range) {
        if (range < 40) range = 40;
        if (range > 900) range = 900;
        if (pid == G25 || pid == G27 || pid == DFGT)
            return new[] { new byte[] { 0xf8, 0x81, (byte)(range & 0xff), (byte)(range >> 8), 0, 0, 0 } };
        if (pid == DFP) {
            int full = range > 200 ? 900 : 200;
            byte[] coarse = { 0xf8, (byte)(range > 200 ? 0x03 : 0x02), 0, 0, 0, 0, 0 };
            byte[] fine = { 0x81, 0x0b, 0, 0, 0, 0, 0 };
            if (range != 200 && range != 900) {
                int startLeft = ((full - range + 1) * 2047) / full;
                int startRight = 0xfff - startLeft;
                fine[2] = (byte)(startLeft >> 4);
                fine[3] = (byte)(startRight >> 4);
                fine[4] = 0xff;
                fine[5] = (byte)(((startRight & 0xe) << 4) | (startLeft & 0xe));
                fine[6] = 0xff;
            }
            return new[] { coarse, fine };
        }
        return null;
    }

    // ---- HID plumbing ------------------------------------------------------

    [StructLayout(LayoutKind.Sequential)]
    struct SP_DEVICE_INTERFACE_DATA { public int cbSize; public Guid InterfaceClassGuid; public int Flags; public IntPtr Reserved; }
    [StructLayout(LayoutKind.Sequential)]
    struct HIDD_ATTRIBUTES { public int Size; public ushort VendorID; public ushort ProductID; public ushort VersionNumber; }
    [StructLayout(LayoutKind.Sequential)]
    struct HIDP_CAPS {
        public ushort Usage, UsagePage, InputReportByteLength, OutputReportByteLength, FeatureReportByteLength;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 17)] public ushort[] Reserved;
        public ushort NumberLinkCollectionNodes, NumberInputButtonCaps, NumberInputValueCaps, NumberInputDataIndices,
            NumberOutputButtonCaps, NumberOutputValueCaps, NumberOutputDataIndices,
            NumberFeatureButtonCaps, NumberFeatureValueCaps, NumberFeatureDataIndices;
    }

    [DllImport("hid.dll")] static extern void HidD_GetHidGuid(out Guid g);
    [DllImport("hid.dll", SetLastError = true)] static extern bool HidD_GetAttributes(SafeFileHandle h, ref HIDD_ATTRIBUTES a);
    [DllImport("hid.dll", SetLastError = true)] static extern bool HidD_GetPreparsedData(SafeFileHandle h, out IntPtr p);
    [DllImport("hid.dll")] static extern bool HidD_FreePreparsedData(IntPtr p);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr p, ref HIDP_CAPS c);
    [DllImport("hid.dll", SetLastError = true)] static extern bool HidD_SetOutputReport(SafeFileHandle h, byte[] b, int len);
    [DllImport("setupapi.dll", SetLastError = true)] static extern IntPtr SetupDiGetClassDevsW(ref Guid g, IntPtr enumerator, IntPtr hwnd, int flags);
    [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiEnumDeviceInterfaces(IntPtr set, IntPtr devInfo, ref Guid g, int index, ref SP_DEVICE_INTERFACE_DATA d);
    [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiGetDeviceInterfaceDetailW(IntPtr set, ref SP_DEVICE_INTERFACE_DATA d, IntPtr detail, int size, out int required, IntPtr devInfo);
    [DllImport("setupapi.dll")] static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    static extern SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool WriteFile(SafeFileHandle h, byte[] b, int n, out int written, IntPtr overlapped);

    const int DIGCF_PRESENT = 0x2, DIGCF_DEVICEINTERFACE = 0x10;
    const uint GENERIC_READ = 0x80000000, GENERIC_WRITE = 0x40000000, SHARE_RW = 3, OPEN_EXISTING = 3;

    static List<string> HidPaths() {
        var paths = new List<string>();
        Guid g; HidD_GetHidGuid(out g);
        IntPtr set = SetupDiGetClassDevsW(ref g, IntPtr.Zero, IntPtr.Zero, DIGCF_PRESENT | DIGCF_DEVICEINTERFACE);
        if (set == new IntPtr(-1)) throw new Win32Exception();
        try {
            var d = new SP_DEVICE_INTERFACE_DATA();
            d.cbSize = Marshal.SizeOf(d);
            for (int i = 0; SetupDiEnumDeviceInterfaces(set, IntPtr.Zero, ref g, i, ref d); i++) {
                int need;
                SetupDiGetDeviceInterfaceDetailW(set, ref d, IntPtr.Zero, 0, out need, IntPtr.Zero);
                if (need <= 0) continue;
                IntPtr buf = Marshal.AllocHGlobal(need);
                try {
                    Marshal.WriteInt32(buf, IntPtr.Size == 8 ? 8 : 6);
                    if (SetupDiGetDeviceInterfaceDetailW(set, ref d, buf, need, out need, IntPtr.Zero))
                        paths.Add(Marshal.PtrToStringUni(new IntPtr(buf.ToInt64() + 4)));
                } finally { Marshal.FreeHGlobal(buf); }
            }
        } finally { SetupDiDestroyDeviceInfoList(set); }
        return paths;
    }

    public static List<Wheel> Find() {
        var wheels = new List<Wheel>();
        foreach (var path in HidPaths()) {
            if (path.IndexOf("vid_046d", StringComparison.OrdinalIgnoreCase) < 0) continue;
            // Access 0: query only, works without opening the device for I/O.
            using (var h = CreateFileW(path, 0, SHARE_RW, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero)) {
                if (h.IsInvalid) continue;
                var a = new HIDD_ATTRIBUTES(); a.Size = Marshal.SizeOf(a);
                if (!HidD_GetAttributes(h, ref a) || a.VendorID != Vid || Name(a.ProductID) == null) continue;
                var w = new Wheel { Path = path, Pid = a.ProductID, Version = a.VersionNumber, Mode = Name(a.ProductID) };
                IntPtr pp;
                if (HidD_GetPreparsedData(h, out pp)) {
                    var caps = new HIDP_CAPS();
                    HidP_GetCaps(pp, ref caps);
                    w.OutputLength = caps.OutputReportByteLength;
                    HidD_FreePreparsedData(pp);
                }
                w.RealPid = a.ProductID == DFEX ? Identify(a.VersionNumber) : a.ProductID;
                w.RealName = w.RealPid == 0 ? "Driving Force EX or unknown model" : Name(w.RealPid);
                if (w.OutputLength > 0) wheels.Add(w);   // skip collections with no output report
            }
        }
        return wheels;
    }

    // Sends 7-byte commands as output reports (report ID 0 + 7 data bytes).
    public static void Send(Wheel w, byte[][] commands) {
        using (var h = CreateFileW(w.Path, GENERIC_READ | GENERIC_WRITE, SHARE_RW, IntPtr.Zero, OPEN_EXISTING, 0, IntPtr.Zero)) {
            if (h.IsInvalid) throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not open the wheel for writing");
            foreach (var cmd in commands) {
                var report = new byte[Math.Max(w.OutputLength, cmd.Length + 1)];
                Array.Copy(cmd, 0, report, 1, cmd.Length);
                int written;
                if (!WriteFile(h, report, report.Length, out written, IntPtr.Zero) &&
                    !HidD_SetOutputReport(h, report, report.Length)) {
                    int err = Marshal.GetLastWin32Error();
                    // The wheel drops off the bus as it switches; a failure after
                    // the first switch command is expected.
                    if (cmd[0] == 0xf8 && (cmd[1] == 0x09 || cmd[1] == 0x10 || cmd[1] == 0x01)) return;
                    throw new Win32Exception(err, "Could not send command to the wheel");
                }
                System.Threading.Thread.Sleep(20);
            }
        }
    }

    public static string Hex(byte[][] commands) {
        var parts = new List<string>();
        foreach (var c in commands) parts.Add(BitConverter.ToString(c).Replace("-", " "));
        return string.Join(" | ", parts);
    }

    // ---- One polling step ----------------------------------------------------

    static readonly Dictionary<string, int> switchAttempts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
    static readonly HashSet<string> rangeDone = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

    // Returns log lines. range <= 0 leaves the range alone.
    public static List<string> Tick(int range) {
        var log = new List<string>();
        var wheels = Find();
        var present = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        foreach (var w in wheels) present.Add(w.Path);
        foreach (var p in new List<string>(switchAttempts.Keys)) if (!present.Contains(p)) switchAttempts.Remove(p);
        rangeDone.RemoveWhere(p => !present.Contains(p));

        foreach (var w in wheels) {
            if (w.Pid == DFEX) {
                var cmd = SwitchCommand(w.RealPid);
                if (cmd == null) continue;
                int n; switchAttempts.TryGetValue(w.Path, out n);
                if (n >= 3) continue;   // give up on this connection; replugging retries
                switchAttempts[w.Path] = n + 1;
                try {
                    Send(w, cmd);
                    log.Add(string.Format("{0} (bcdDevice {1:X4}) found in compatibility mode: sent native-mode switch [{2}]", w.RealName, w.Version, Hex(cmd)));
                } catch (Exception e) {
                    log.Add(string.Format("{0}: mode switch failed: {1}", w.RealName, e.Message));
                }
            } else if (range > 0 && !rangeDone.Contains(w.Path)) {
                var cmd = RangeCommand(w.Pid, range);
                rangeDone.Add(w.Path);
                if (cmd == null) continue;
                try {
                    Send(w, cmd);
                    log.Add(string.Format("{0} in native mode: set range to {1} degrees [{2}]", w.Mode, range, Hex(cmd)));
                } catch (Exception e) {
                    log.Add(string.Format("{0}: setting range failed: {1}", w.Mode, e.Message));
                }
            }
        }
        return log;
    }
}
}
'@
}

function Get-ConfiguredRange {
    if ($Range -ge 0) { return $Range }
    $v = (Get-ItemProperty 'HKLM:\SOFTWARE\Legacy Logitech Wheels' -Name Range -ErrorAction SilentlyContinue).Range
    if ($null -ne $v -and ($v -eq 0 -or ($v -ge 40 -and $v -le 900))) { return [int]$v }
    return 900
}

$logDir  = Join-Path $env:LOCALAPPDATA 'Legacy Logitech Wheels'
$logFile = Join-Path $logDir 'switch.log'

function Write-Log([string]$msg) {
    $line = '{0:yyyy-MM-dd HH:mm:ss}  {1}' -f (Get-Date), $msg
    if ($Watch) {
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir | Out-Null }
        if ((Test-Path $logFile) -and (Get-Item $logFile).Length -gt 256KB) { Move-Item $logFile "$logFile.old" -Force }
        Add-Content -Path $logFile -Value $line
    } else {
        Write-Host $line
    }
}

if ($PSCmdlet.ParameterSetName -eq 'List') {
    $wheels = [LegacyWheels.Switcher]::Find()
    if ($wheels.Count -eq 0) { Write-Host 'No supported Logitech wheel found. Is it plugged in?'; return }
    foreach ($w in $wheels) {
        Write-Host ('{0}' -f $w.Mode)
        Write-Host ('  USB PID {0:X4}, bcdDevice {1:X4}, output report {2} bytes' -f $w.Pid, $w.Version, $w.OutputLength)
        if ($w.Pid -eq [LegacyWheels.Switcher]::DFEX) {
            $cmd = [LegacyWheels.Switcher]::SwitchCommand($w.RealPid)
            Write-Host ('  Real model: {0}' -f $w.RealName)
            if ($cmd) { Write-Host '  Run with -Once to switch it to native mode.' }
            else { Write-Host '  No user-mode switch for this model; it stays as it is.' }
        } else {
            Write-Host '  Already in native mode.'
        }
        Write-Host ('  {0}' -f $w.Path)
    }
    return
}

if ($Once) {
    $r = Get-ConfiguredRange
    $msgs = [LegacyWheels.Switcher]::Tick($r)
    foreach ($m in $msgs) { Write-Log $m }
    if (@($msgs | Where-Object { $_ -match 'native-mode switch' }).Count -gt 0) {
        # The wheel re-enumerates with its native PID; give Windows a moment, then set range.
        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Seconds 1
            $more = [LegacyWheels.Switcher]::Tick($r)
            foreach ($m in $more) { Write-Log $m }
            if (@($more | Where-Object { $_ -match 'set range|range failed' }).Count -gt 0) { break }
        }
    }
    if ($msgs.Count -eq 0) { Write-Log 'Nothing to do (no wheel in compatibility mode, range already handled or not applicable).' }
    return
}

# -Watch: one instance per user session.
$mutex = New-Object System.Threading.Mutex($false, 'Local\LegacyLogitechWheelSwitch')
if (-not $mutex.WaitOne(0)) { return }
Write-Log "Watcher started (range: $(Get-ConfiguredRange), poll every $IntervalMs ms)"
try {
    while ($true) {
        try {
            foreach ($m in [LegacyWheels.Switcher]::Tick((Get-ConfiguredRange))) { Write-Log $m }
        } catch {
            Write-Log "Error: $($_.Exception.Message)"
        }
        Start-Sleep -Milliseconds $IntervalMs
    }
} finally {
    $mutex.ReleaseMutex()
}
