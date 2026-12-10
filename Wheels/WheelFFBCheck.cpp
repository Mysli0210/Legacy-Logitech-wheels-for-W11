// WheelFFBCheck: confirms that DirectInput sees a legacy Logitech wheel with force feedback.
//   WheelFFBCheck.exe           read-only report, sends nothing to the wheel
//   WheelFFBCheck.exe --spring  centering spring until you press Enter (asks first)
//   WheelFFBCheck.exe --pulse   gentle push left, then right, 1 second each (asks first)
//
// Build (Visual Studio): cl /EHsc /O2 /MT /std:c++17 WheelFFBCheck.cpp dinput8.lib dxguid.lib user32.lib ole32.lib
// Build (MinGW):         x86_64-w64-mingw32-g++ -O2 -s -static -municode WheelFFBCheck.cpp -o WheelFFBCheck.exe -ldinput8 -ldxguid -luser32 -lole32
#define DIRECTINPUT_VERSION 0x0800
#include <windows.h>
#include <dinput.h>
#include <cstdio>
#include <cwchar>

struct Model { WORD pid; const wchar_t* name; };
static const Model kModels[] = {
    { 0xC294, L"Driving Force EX (compatibility mode)" },
    { 0xC298, L"Driving Force Pro" },
    { 0xC299, L"G25" },
    { 0xC29A, L"Driving Force GT" },
    { 0xC29B, L"G27" },
};

struct Found { GUID instance{}; WORD pid = 0; wchar_t name[MAX_PATH]{}; };

static const wchar_t* ModelName(WORD pid) {
    for (auto& m : kModels) if (m.pid == pid) return m.name;
    return nullptr;
}

static BOOL CALLBACK OnDevice(LPCDIDEVICEINSTANCEW d, LPVOID ctx) {
    // guidProduct.Data1 holds MAKELONG(VID, PID) for HID game controllers.
    if (LOWORD(d->guidProduct.Data1) != 0x046D || !ModelName(HIWORD(d->guidProduct.Data1))) return DIENUM_CONTINUE;
    auto f = static_cast<Found*>(ctx);
    f->instance = d->guidInstance;
    f->pid = HIWORD(d->guidProduct.Data1);
    wcsncpy(f->name, d->tszProductName, MAX_PATH - 1);
    return DIENUM_STOP;
}

static BOOL CALLBACK OnEffect(LPCDIEFFECTINFOW e, LPVOID count) {
    wprintf(L"    - %ls\n", e->tszName);
    ++*static_cast<int*>(count);
    return DIENUM_CONTINUE;
}

static BOOL CALLBACK OnActuator(LPCDIDEVICEOBJECTINSTANCEW o, LPVOID count) {
    wprintf(L"    - %ls\n", o->tszName);
    ++*static_cast<int*>(count);
    return DIENUM_CONTINUE;
}

static bool Confirm(const wchar_t* what) {
    wprintf(L"\n%ls\nHands on the wheel, keep fingers clear of the spokes.\nType YES and press Enter to start: ", what);
    wchar_t answer[16]{};
    if (!fgetws(answer, 16, stdin) || wcsncmp(answer, L"YES", 3) != 0) { wprintf(L"Cancelled.\n"); return false; }
    return true;
}

static HRESULT Acquire(IDirectInputDevice8W* dev, HWND* wnd) {
    *wnd = CreateWindowExW(0, L"STATIC", L"WheelFFBCheck", WS_OVERLAPPED, 0, 0, 0, 0, nullptr, nullptr, nullptr, nullptr);
    HRESULT hr = dev->SetCooperativeLevel(*wnd, DISCL_EXCLUSIVE | DISCL_BACKGROUND);
    if (SUCCEEDED(hr)) hr = dev->SetDataFormat(&c_dfDIJoystick2);
    if (SUCCEEDED(hr)) {
        // Turn off the firmware's own centering spring so only our effect acts.
        DIPROPDWORD ac{ { sizeof(DIPROPDWORD), sizeof(DIPROPHEADER), 0, DIPH_DEVICE }, DIPROPAUTOCENTER_OFF };
        dev->SetProperty(DIPROP_AUTOCENTER, &ac.diph);
        hr = dev->Acquire();
    }
    return hr;
}

static void Release(IDirectInputDevice8W* dev, HWND wnd) {
    dev->SendForceFeedbackCommand(DISFFC_STOPALL);
    dev->SendForceFeedbackCommand(DISFFC_RESET);
    dev->Unacquire();
    DestroyWindow(wnd);
}

static DIEFFECT BaseEffect(DWORD* axis, LONG* dir) {
    DIEFFECT eff{};
    eff.dwSize = sizeof(DIEFFECT);
    eff.dwFlags = DIEFF_CARTESIAN | DIEFF_OBJECTOFFSETS;
    eff.dwGain = DI_FFNOMINALMAX;
    eff.dwTriggerButton = DIEB_NOTRIGGER;
    eff.cAxes = 1;
    eff.rgdwAxes = axis;
    eff.rglDirection = dir;
    return eff;
}

static int SpringTest(IDirectInputDevice8W* dev) {
    if (!Confirm(L"Spring test: the wheel will be pulled to the centre with a moderate spring.")) return 0;
    HWND wnd; HRESULT hr = Acquire(dev, &wnd);
    if (FAILED(hr)) { wprintf(L"Could not acquire the wheel exclusively: 0x%08lX\n", hr); DestroyWindow(wnd); return 1; }
    DWORD axis = DIJOFS_X; LONG dir = 0;
    DICONDITION cond{};
    cond.lPositiveCoefficient = cond.lNegativeCoefficient = 5000;
    cond.dwPositiveSaturation = cond.dwNegativeSaturation = 10000;
    DIEFFECT eff = BaseEffect(&axis, &dir);
    eff.dwDuration = INFINITE;
    eff.cbTypeSpecificParams = sizeof(cond);
    eff.lpvTypeSpecificParams = &cond;
    IDirectInputEffect* e = nullptr;
    hr = dev->CreateEffect(GUID_Spring, &eff, &e, nullptr);
    if (SUCCEEDED(hr)) hr = e->Start(1, 0);
    if (FAILED(hr)) wprintf(L"Spring effect failed: 0x%08lX\n", hr);
    else { wprintf(L"Spring running. Turn the wheel: it should pull back to centre. Press Enter to stop.\n"); wchar_t b[16]; fgetws(b, 16, stdin); }
    if (e) { e->Stop(); e->Release(); }
    Release(dev, wnd);
    wprintf(L"Stopped.\n");
    return FAILED(hr) ? 1 : 0;
}

static int PulseTest(IDirectInputDevice8W* dev) {
    if (!Confirm(L"Pulse test: a gentle push to the left for 1 s, then to the right for 1 s.")) return 0;
    HWND wnd; HRESULT hr = Acquire(dev, &wnd);
    if (FAILED(hr)) { wprintf(L"Could not acquire the wheel exclusively: 0x%08lX\n", hr); DestroyWindow(wnd); return 1; }
    int failures = 0;
    const struct { LONG dir; const wchar_t* name; } steps[] = { { -1, L"left" }, { 1, L"right" } };
    for (auto& s : steps) {
        DWORD axis = DIJOFS_X; LONG dir = s.dir;
        DICONSTANTFORCE cf{ 3500 };
        DIEFFECT eff = BaseEffect(&axis, &dir);
        eff.dwDuration = 1000000;
        eff.cbTypeSpecificParams = sizeof(cf);
        eff.lpvTypeSpecificParams = &cf;
        IDirectInputEffect* e = nullptr;
        hr = dev->CreateEffect(GUID_ConstantForce, &eff, &e, nullptr);
        if (SUCCEEDED(hr)) hr = e->Start(1, 0);
        wprintf(L"  push %-5ls 0x%08lX%ls\n", s.name, hr, FAILED(hr) ? L"  <-- FAILED" : L"");
        if (FAILED(hr)) ++failures;
        Sleep(1200);
        if (e) { e->Stop(); e->Unload(); e->Release(); }
        Sleep(300);
    }
    Release(dev, wnd);
    wprintf(L"Stopped.\n");
    return failures ? 1 : 0;
}

int wmain(int argc, wchar_t** argv) {
    const wchar_t* mode = argc > 1 ? argv[1] : L"";
    IDirectInput8W* di = nullptr;
    if (FAILED(DirectInput8Create(GetModuleHandleW(nullptr), DIRECTINPUT_VERSION, IID_IDirectInput8W, (void**)&di, nullptr))) {
        wprintf(L"DirectInput8Create failed.\n"); return 1;
    }
    Found f;
    di->EnumDevices(DI8DEVCLASS_GAMECTRL, OnDevice, &f, DIEDFL_ATTACHEDONLY);
    if (f.pid == 0) {
        wprintf(L"No Driving Force EX/Pro, G25, Driving Force GT or G27 found. Is it plugged in?\n");
        di->Release(); return 2;
    }
    IDirectInputDevice8W* dev = nullptr;
    if (FAILED(di->CreateDevice(f.instance, &dev, nullptr))) { wprintf(L"CreateDevice failed.\n"); di->Release(); return 1; }
    DIDEVCAPS caps{}; caps.dwSize = sizeof(caps);
    dev->GetCapabilities(&caps);
    bool ff = (caps.dwFlags & DIDC_FORCEFEEDBACK) != 0;
    wprintf(L"Device: %ls\n  USB PID %04X: %ls\n  axes %lu, buttons %lu, POVs %lu\n  force feedback: %ls\n",
            f.name, f.pid, ModelName(f.pid), caps.dwAxes, caps.dwButtons, caps.dwPOVs, ff ? L"YES" : L"NO");
    if (f.pid == 0xC294)
        wprintf(L"\n  The wheel is still in compatibility mode (200 degrees, no clutch). Check that the\n"
                L"  'Legacy Logitech Wheels mode switch' task is running, or run LogitechWheelSwitch.ps1 -Once.\n");

    int rc = 0;
    if (!ff) {
        wprintf(L"\nDirectInput does not report force feedback. Run _Install_Wheels.bat as administrator,\n"
                L"then unplug and replug the wheel.\n");
        rc = 3;
    } else {
        int axes = 0, effects = 0;
        wprintf(L"  force feedback axes:\n");
        dev->EnumObjects(OnActuator, &axes, DIDFT_AXIS | DIDFT_FFACTUATOR);
        wprintf(L"  supported effects:\n");
        dev->EnumEffects(OnEffect, &effects, DIEFT_ALL);
        if (_wcsicmp(mode, L"--spring") == 0) rc = SpringTest(dev);
        else if (_wcsicmp(mode, L"--pulse") == 0) rc = PulseTest(dev);
        else wprintf(L"\nRead-only check done; nothing was sent to the wheel. Use --pulse or --spring for a hands-on test.\n");
    }
    dev->Release();
    di->Release();
    return rc;
}
