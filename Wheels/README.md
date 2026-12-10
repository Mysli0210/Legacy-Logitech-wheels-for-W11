# Legacy Logitech wheels on Windows 10/11 without kernel drivers

For the **Driving Force Pro, G25, Driving Force GT and G27**.

This works with **Memory Integrity (Core Isolation), Secure Boot and driver signature enforcement all on**. There's no test signing and no self-signed certificate.

**Tested:** a G27 (bcdDevice 1238) on Windows 11 with Memory Integrity on. Native-mode switching on plug-in, the 900° range and DirectInput force feedback all work. The G25, Driving Force GT and Driving Force Pro use the same mechanism, but haven't been tried yet. If you have one, please report how it goes.

## Why this works

These wheels need two things that Windows' own HID driver doesn't do:

1. **Native mode.** When it's plugged in, the wheel presents itself as a *Driving Force EX* (USB PID `C294`). In that mode it has a 200° range and no clutch, and the pedals are combined. Software has to send it a mode-switch command before it becomes a G25 or G27. Logitech did this in the `WmHidLo.sys` kernel filter, which is the driver that clashes with Memory Integrity.
   `LogitechWheelSwitch.ps1` sends the same command as an ordinary HID output report, from a normal user process. It identifies the real model from the USB `bcdDevice` value. The command bytes and the detection logic are taken from the Linux kernel's `hid-lg4ff` driver. Once the wheel is in native mode, the script also sets the rotation range.
2. **Force feedback.** DirectInput loads an "effect driver" DLL for a controller when the registry names one. Logitech's signed `wmjoyfrc.dll` (64-bit) and `wmjoyf32.dll` (32-bit) in the repository root contain the implementations for these wheels. They reach the wheel through `CreateFile`/`WriteFile`/`HidD_SetFeature` on the normal HID device. They import no `DeviceIoControl`, so they don't depend on any Logitech kernel driver.
   The installer writes the same registry entries Logitech's `wmjoyhid.inf` uses for these wheels. `tools/gen_registry.py` generates `wheel-registry.json` from that INF. The only change is that the DLL paths point to `Program Files\Legacy Logitech Wheels`.

## Install

1. If you installed the kernel-driver package from the repository root, the installer offers to remove it. It also offers to remove the repository's driver-signing certificate. Say yes to both.
2. Double-click `_Install_Wheels.bat` and click **Yes** when Windows asks for administrator rights.
3. Plug in the wheel, or unplug it and plug it back in. It should calibrate by turning lock to lock.
4. Run `C:\Program Files\Legacy Logitech Wheels\WheelFFBCheck.exe`. This check is read-only. It should show the real model, such as `USB PID C29B: G27`, and `force feedback: YES`.
   For a hands-on test, run `WheelFFBCheck.exe --pulse` (a gentle push left, then right) or `--spring` (a centering spring).

The installer adds the following:

- **Files:** copies of the two Logitech DLLs, `LogitechWheelSwitch.ps1` and `WheelFFBCheck.exe` in `C:\Program Files\Legacy Logitech Wheels`.
- **Force-feedback registry entries:** DirectInput COM and OEM entries for PIDs C294, C298, C299, C29A and C29B. Any existing keys are exported to `registry-backup\` first.
- **Rotation range setting:** `HKLM\SOFTWARE\Legacy Logitech Wheels\Range` (default 900).
- **A logon task:** *Legacy Logitech Wheels mode switch*. It runs the switch script, not elevated and with no window, for the user who installed it, and polls for a wheel every 2 seconds. Its log is at `%LOCALAPPDATA%\Legacy Logitech Wheels\switch.log`.

**Uninstall:** double-click `_Uninstall_Wheels.bat`. It removes the task, the files and the registry keys it created, and restores any backed-up keys.

## If Memory Integrity won't turn on

Windows Security lists the drivers that block it. Old Logitech Gaming Software drivers (`WmBEnum.sys`, `WmXlCore.sys`, `WmVirHid.sys`, `WmFilter.sys`) often stay behind after the software itself is uninstalled. So does the repository's kernel-driver package (`WmFilter.sys`, `WmHidLo.sys`). They stay in two places: as driver packages in the driver store, and as driver services with a `.sys` file in `System32\drivers`, which removing the package doesn't delete. In an admin PowerShell in this folder:

```powershell
.\Remove-LegacyLogitechDrivers.ps1           # list packages, services and leftover files (changes nothing)
.\Remove-LegacyLogitechDrivers.ps1 -Remove   # asks before removing each one
```

It won't delete a service that a device or device class still lists as a filter. Restart, then turn Memory Integrity on. Logitech Gaming Software still needs these drivers for some older keyboards, mice and headsets. G HUB doesn't use them.

## Rotation range

The default is 900°. You can change it in either of these ways:

- **Permanently:** reinstall with `Install-Wheels.ps1 -Range 540`, or edit the `Range` DWORD (40 to 900, or 0 to leave the wheel alone). The watcher reads the value each time it applies the range, which is once per plug-in.
- **For now:** run `LogitechWheelSwitch.ps1 -Once -Range 540`.

## Manual use (no install)

```powershell
.\LogitechWheelSwitch.ps1 -List    # what's connected and in which mode; sends nothing
.\LogitechWheelSwitch.ps1 -Once    # switch to native mode now and set the range
```

## WheelFFBCheck.exe

`WheelFFBCheck.exe` is built from `WheelFFBCheck.cpp` with MinGW-w64. It is not code-signed.

```
x86_64-w64-mingw32-g++ -O2 -s -static -municode WheelFFBCheck.cpp -o WheelFFBCheck.exe -ldinput8 -ldxguid -luser32 -lole32
```

SHA-256: `896cffde0b876e3e12622a12002c45317d6e1b2bc7ad216419603f2ecc2870a7`. The build command for Visual Studio is at the top of the source file.

## Limitations

- **No Logitech Gaming Software or G HUB features.** There are no profiles, no per-game range from the Logitech SDK, and no rev LEDs. Games that use DirectInput force feedback work. The DLL still reads its strength settings from the registry key Logitech's software used (`Software\Logitech\Gaming Software\DriverSettings`), so its defaults apply.
- **Mode switching starts at logon.** If the wheel stays in compatibility mode, the task isn't running. Check the log, or run `-Once`.
- **The G29 is left alone.** G HUB supports it.
- **The G940 is not covered here.** It's handled in `../G940`.
