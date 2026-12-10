# Wheels: notes for the Legacy-Logitech-wheels-for-W11 maintainer

This contribution covers the Driving Force Pro, G25, Driving Force GT and G27. It's a new `Wheels/` folder and doesn't change any existing file except a pointer at the top of `README.md`. It follows the same idea as the G940 contribution: no kernel driver at all.

## The short version

Wheels work on Windows 10/11 with **no kernel driver**, so test signing isn't needed, nobody has to install a certificate, and Memory Integrity can stay on. This setup reuses the Logitech-signed `wmjoyfrc.dll` and `wmjoyf32.dll` already in the repo. The only new pieces are registry entries and a small user-mode script.

Tested on a G27 (bcdDevice `1238`) under Windows 11 with Memory Integrity on. The wheel switches to native mode on plug-in, the range sets to 900°, and DirectInput reports force feedback with all 12 effects. Constant-force pulses moved the wheel.

## Why it works

The kernel package does two jobs, and both can be done from user mode.

**1. Native-mode switch (this used to be `WmHidLo.sys`).**
- At power-up, multimode wheels enumerate as a Driving Force EX (`046D:C294`): 200° range, no clutch, combined pedals. They need a command to re-enumerate with their native PID.
- The real model comes from the USB `bcdDevice`, which `HidD_GetAttributes` returns as `VersionNumber`. The same checklist and order as `lg4ff_main_checklist` in the Linux kernel's `drivers/hid/hid-lg4ff.c` is used: G29 `fff8/1350` and `ff00/8900`, DFGT `ff00/1300`, G27 `fff0/1230`, G25 `ff00/1200`, DFP `f000/1000`.
- The commands are the ones `lg4ff_get_mode_switch_command` uses for target = real model, sent as 7-byte output reports (report ID 0):
  - G27: `f8 0a 00 00 00 00 00`, then `f8 09 04 01 00 00 00`
  - DFGT: `f8 0a …`, then `f8 09 03 01 00 00 00`
  - G25: `f8 10 00 00 00 00 00`
  - DFP: `f8 01 00 00 00 00 00`
- Range afterwards: `f8 81 lo hi 00 00 00` for the G25, G27 and DFGT. The DFP uses the coarse plus fine pair from `lg4ff_set_range_dfp`.
- `WriteFile` on the HID collection opened by a normal user works. No elevation is needed. The G29 is identified, so it isn't mistaken for a DFGT, but it's never switched, because G HUB supports it.
- The switch is lost whenever the USB connection resets, so `LogitechWheelSwitch.ps1 -Watch` runs as a logon task. It polls the HID interfaces every 2 seconds and switches each new `C294` connection, up to 3 attempts per connection.
- The task runs through `conhost.exe --headless`. With `powershell -WindowStyle Hidden` alone, Windows 11 shows an empty Windows Terminal window when Terminal is the default console, and closing that window kills the watcher.

**2. Force feedback (this didn't actually need the filter).**
- `wmjoyfrc.dll` (5.09.129) imports only `HidD_*`/`HidP_*`, `CreateFile`, `ReadFile` and `WriteFile`, plus `DirectInputCreateW`. It imports no `DeviceIoControl`. So, like the G940 path, it talks to the wheels through the in-box HID driver.
- DirectInput loads it through `OEMForceFeedback\CLSID` under `MediaProperties\PrivateProperties\Joystick\OEM\VID_046D&PID_xxxx`.
- `tools/gen_registry.py` builds `wheel-registry.json` from the repo's `wmjoyhid.inf`. It collects the `AddReg` sections of `DFInst`, `DFPInst`, `G25Inst`, `DFGTInst` and `SNWInst`, expands the `%strings%`, and points `InProcServer32` at the copies in Program Files. That's 354 values under 17 keys: 6 CLSIDs in both registry views, plus 5 OEM keys.
- `wmjoyfrc.dll` re-registers its own config CLSID (`{60150902-…}`) when it loads. The installer therefore treats a key as its own if either its marker is present or its `InProcServer32` points into the install folder.

## Files

| File | Purpose |
|---|---|
| `Install-Wheels.ps1` | Checks for the kernel package and offers to remove it. Offers to remove the published driver-signing certificate. Checks the DLL hashes and their embedded Logitech signatures. Copies the files to `Program Files\Legacy Logitech Wheels`, backs up any existing keys and writes the registry entries. Registers the logon task. `-Uninstall` reverses all of this and restores the backups. |
| `_Install_Wheels.bat` / `_Uninstall_Wheels.bat` | Double-click wrappers that ask for administrator rights themselves. |
| `LogitechWheelSwitch.ps1` | Mode switch and range. `-List` is read-only, `-Once` acts once, `-Watch` is what the task runs. The HID code is inline C#, compiled by `Add-Type`. |
| `Remove-LegacyLogitechDrivers.ps1` | Finds what blocks Memory Integrity: driver-store packages, plus leftover driver services and `.sys` files in `System32\drivers`. Removes them after asking, and never removes a filter that a device or device class still uses. |
| `WheelFFBCheck.exe` / `.cpp` | DirectInput checker. Read-only by default. `--pulse` and `--spring` are hands-on tests. |
| `wheel-registry.json`, `tools/gen_registry.py` | The force-feedback registry entries, and the script that generates them from the INF. |

## Things to know

- **Leftovers from the kernel package block Memory Integrity.** `pnputil /delete-driver /uninstall` removes the driver package but leaves the `WmFilter` and `WmHidLo` services and their files in `System32\drivers`. Windows Security keeps listing `WmFilter.sys` as incompatible until those are gone. Old Logitech Gaming Software installs leave `WmBEnum`, `WmXlCore` and `WmVirHid` behind in the same way. `Remove-LegacyLogitechDrivers.ps1` handles both.
- **`Get-AuthenticodeSignature` may report a catalog signature.** It checks system catalogs first. On a machine with old Logitech driver catalogs, it reports the catalog's signer, not Logitech. The installer reads the embedded signer with `X509Certificate.CreateFromSignedFile` and relies on the pinned hash.
- **PowerShell 7 can't run the installer.** `Get-WindowsDriver` (DISM) fails there with "Class not registered", so the installer refuses to run under 7, and the `.bat` files use Windows PowerShell. `Remove-LegacyLogitechDrivers.ps1` avoids DISM: it matches `C:\Windows\INF\oem*.inf` to driver-store INFs by hash.
- **Some features aren't covered.** There are no Logitech Gaming Software or G HUB features: no profiles, no SDK range control, and no rev LEDs on the G27.
