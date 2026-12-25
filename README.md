# DragonRange-LowSoC

**[简体中文文档 (README_zh.md)](README_zh.md)**

> **Plugless, BIOS-safe, Secure-Boot-friendly Low-Power SoC mode for AMD Ryzen 7000HX ("Dragon Range") laptops** — cuts AC idle SoC power from **~10 W (`1.10 V`) → ~2.5 W (`0.80 V`)**, saves **~10 W** total package power, and drops idle temperatures by **6–10 °C** — without unplugging your charger, disabling `Microsoft AC Adapter`, flashing/modding BIOS, or disabling Secure Boot.

> [!WARNING]
> **Disclaimer — Use at Your Own Risk**: This open-source project interacts with undocumented AMD MP1 SMU power-management registers via Microsoft-signed `PawnIO`. While it performs **zero BIOS / SPI Flash / UEFI NVRAM writes** (any effect is 100% volatile and resets on reboot), hardware/BIOS variations or aggressive PBO Curve Optimizer undervolts / RAM overclocks may still cause temporary freezes, WHEA errors, or BSODs. **Always save your work before testing**, run a manual stability check before installing the optional auto-start task, and remember this software is provided **"AS IS"** under the [MIT License](LICENSE) with **no warranty** — the authors assume no liability for crashes, unsaved data loss, anti-cheat compatibility issues, or system-specific problems.

---

## Why This Exists

AMD **Dragon Range** mobile processors (`Ryzen 9 7945HX3D / 7945HX / 7940HX`, `Ryzen 7 7845HX`, `Ryzen 5 7745HX`) reuse desktop Zen 4 multi-chiplet silicon (CCD + 6 nm cIOD). When plugged into AC power, AMD's firmware locks `VDDCR_SOC` to **~1.10 V** and keeps the IOD/SoC rails burning **~9–10 W** even at complete idle — causing **15–25 W** idle package power, **70+ °C** idle temperatures, and noisy fans during light web browsing.

Previously, the only workarounds were:
- Risky BIOS/UMAF `VDDCR_SOC` undervolts (high brick risk on laptops without BIOS FlashBack), or
- Manually unplugging AC → disabling `Microsoft AC Adapter` in Device Manager → plugging AC back in (breaks Windows/OEM AC/DC detection and resets on every reboot/hibernate).

### The Breakthrough: Undocumented Native Dragon Range MP1 SMU AC/DC Opcodes (`0x68` / `0x69`)

By disassembling AMD's Dragon Range AGESA ACPI table (`SSDT\AMD\Vortex__`), we traced the exact hardware chain executed whenever you unplug or plug in a charger:

```mermaid
flowchart LR
    A["Charger Unplug / Plug"] --> B["DSDT: ADP0._PSR()"]
    B --> C["\_SB.ALIB(0x01, AC=0 / DC=1)"]
    C --> D["SSDT (AMD\\Vortex__): A026 -> A011 -> A018"]
    D --> E["MP1 SMU Mailbox (SMN 0x03B10530)"]
    E --> F["0x69 (6x0 args) = DC Low-SoC (~0.80V / ~2.5W)"]
    E --> G["0x68 (6x0 args) = AC Full (~1.10V / ~10W)"]
```

- **MP1 Mailbox SMN Registers**: `MSG = 0x03B10530`, `RSP = 0x03B1057C`, `ARG0..5 = 0x03B109C4..0x03B109D8`
- **`MP1 0x69` (all 6 args = 0)** → Switches immediately into **DC Low-SoC mode**
- **`MP1 0x68` (all 6 args = 0)** → Switches immediately back into **AC Full mode**

Using the official **Microsoft WHQL-signed [PawnIO](https://github.com/namazso/PawnIO.Setup)** driver + signed **`RyzenSMU.bin`** module (the exact modern replacement for unsafe `WinRing0`, used by HWiNFO64 v8.30+, FanControl, and LibreHardwareMonitor), we can send `0x69` / `0x68` directly on AC power — **while keeping `Microsoft AC Adapter` 100% enabled and Secure Boot ON**.

---

## Verified Real-Silicon Results (ASUS TUF A16 FA607PV · Ryzen 9 7940HX)

Measured directly from the hardware SMU PM Table (`PMVer = 0x540208`), continuously plugged into AC (`PowerOnline = True`, `Microsoft AC Adapter = OK`, zero battery drain):

| Mode | MP1 Opcode | `VDDCR_SOC` | SoC Power (SVI3) | Core + SoC + MISC | CPU Temp (`Tctl`) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| Stock AC Full | `0x68` | `1.100 V` | `9.96 W` (`9.02 A`) | `22.13 W` | `67.5 °C` (up to `~72 °C`) |
| **Low-SoC on AC** | **`0x69`** | **`0.805 V`** | **`2.54 W` (`3.15 A`)** | **`11.32 W`** | **`61.2 °C`** |
| **Savings** | Plugless | **-0.295 V** | **-7.42 W** | **-10.81 W** | **-6 to -10 °C** |

---

## Safety Guarantees (Can This Brick My BIOS?)

**No — it is architecturally impossible for this tool to write to BIOS, SPI Flash, UEFI NVRAM, or EC firmware:**

1. **100% Volatile Runtime SMU Command**: `MP1 0x69` / `0x68` only changes volatile runtime state inside the CPU's SMU microcontroller — the exact same register sequence AMD's BIOS runs every time you unplug/plug your charger. **Rebooting restores 100% stock factory behavior immediately.**
2. **Kernel-Signed Register Whitelist**: `PawnIO` cryptographically verifies `RyzenSMU.bin` inside the kernel; `RyzenSMU.bin` only permits writes to SMU mailbox addresses (`0x03B10000..0x03B10FF0`) and cannot touch SPI flash, NVRAM, or arbitrary memory.
3. **Strict Multi-Layer Hardware Gates**:
   - Hard-blocks **Desktop PCs** (`Win32_Battery` required).
   - Hard-blocks **non-Dragon-Range CPUs** (`CodeName == 28` and `SMU major == 0x54` strictly enforced; Desktop Raphael `CodeName == 16`, Intel CPUs, and monolithic Ryzen HS/U APUs are rejected).
   - Hard-whitelists **ONLY opcodes `0x68` and `0x69`**.
4. **Manual Stability Interlock**: The GUI **locks the Auto-Task installer** until all 7 pre-flight eligibility checks pass **and** you manually test `MP1 0x69` once to verify stability (important if you already run an aggressive PBO Curve Optimizer undervolt).
5. **Zero Local Privilege Escalation**: The optional `SYSTEM` scheduled task copies runtime files into admin-protected `C:\Program Files\DragonRangeLowSoC\`.

---

## Supported Hardware

- **Supported**: AMD **Ryzen 7000HX ("Dragon Range")** laptops (`CodeName = 28`):
  - Ryzen 9 `7945HX3D` / `7945HX` / `7940HX`
  - Ryzen 7 `7845HX`
  - Ryzen 5 `7745HX`
  - Works across OEMs using AMD's AGESA Dragon Range firmware (ASUS TUF/ROG, Lenovo Legion, MSI, TongFang/Mechrevo, etc.).
- **NOT Supported (auto-blocked by GUI)**: Desktop Ryzen 7000 (Raphael), Ryzen 7040HS/8040HS/AI 300 monolithic APUs (they already have low idle SoC), Intel laptops.

---

## Quick Start (GUI)

1. **Install Official PawnIO** (Microsoft WHQL-signed, Secure Boot compatible):
   - Download `PawnIO_setup.exe` from [namazso/PawnIO.Setup Releases](https://github.com/namazso/PawnIO.Setup/releases) and install it. *(Or launch our GUI first — it has a 1-click button straight to the official release page.)*
2. **Download & Extract** this repository to any folder.
3. **Double-click `Launch-GUI.cmd`** (accept the UAC prompt).
4. **Verify Eligibility**: The GUI automatically runs all **7 Pre-Flight Checks** (Admin, Laptop Battery/AC, Dragon Range `CodeName=28` Silicon Gate, PawnIO WHQL signature, `RyzenSMU.bin` SHA-256, MP1 Mailbox & PM Table probe, Security/Anti-Cheat advisory).
   - If you previously disabled `Microsoft AC Adapter` manually, the GUI detects it and provides a **1-click Re-enable** button!
5. **Manual Test**: Once the banner turns green, click **`Enter Low-Power SoC Mode (MP1 0x69)`** and watch `VDDCR_SOC` drop from `~1.10 V` to `~0.80–0.85 V` live in the telemetry cards!
6. **Optional Automation**: Once manual test passes, click **`Install Auto-Task`** to automatically re-apply `MP1 0x69` silently on:
   - System Boot (`+15s`)
   - User Logon (`+10s`)
   - Wake from Sleep / Hibernate / Fast Startup (`Power-Troubleshooter` Event ID `1`, `+5s`)
   - AC Plug-in (`Kernel-Power` Event ID `105`, `+3s`)

---

## Trade-offs & FAQ

- **Does Low-SoC mode affect gaming or heavy workloads?**
  - Daily browsing, coding, video playback, office work, and light GPU tasks feel identical while running much cooler and quieter.
  - Because `MP1 0x69` enables DC SoC/memory power-saving policies, for **heavy memory-bandwidth workloads or competitive high-FPS gaming**, simply click **`Restore Full AC Mode (MP1 0x68)`** (stays in Full AC mode until next reboot/wake/replug or until you switch back).
- **What about anti-cheat (Vanguard, FACEIT, EAC, BattlEye)?**
  - `PawnIO` is Microsoft WHQL-signed and specifically designed to replace insecure `WinRing0` (it's the official driver used by HWiNFO64 v8.30+ and FanControl). However, ultra-strict kernel anti-cheats (occasionally FACEIT) can flag general hardware-access drivers; if needed, you can uninstall the task in 1 click inside the GUI and remove `PawnIO` from **Windows Settings → Apps**.
- **Is `Core\RyzenSMU.bin` unmodified?**
  - Yes. Included binary is official signed `RyzenSMU.bin` from [namazso/PawnIO.Modules](https://github.com/namazso/PawnIO.Modules) v0.2.12 (`LGPL-2.1-or-later`).
  - Verify SHA-256: `301D9CA397108E09F31BFBD5AC4C9BB4F352A5DE68532C32DB3BA7DDCDE93450`
  - **Tamper-proof by design**: `PawnIO.sys` cryptographically verifies `namazso`'s signature in the kernel before executing `RyzenSMU.bin` — modifying even a single byte causes the kernel driver to reject it.
  - Every `.ps1` script in this repository is 100% plain-text auditable source code — zero compiled mystery `.exe` binaries.

---

## Community Compatibility Table (PRs Welcome!)

| Laptop Model | CPU | BIOS | SMU Ver | PMVer | Status |
| :--- | :--- | :--- | :---: | :---: | :---: |
| ASUS TUF Gaming A16 (`FA607PV`) | Ryzen 9 7940HX | `FA607PV.311` | `0x00546900` | `0x540208` | ✅ Verified (`1.10V/9.96W → 0.805V/2.54W`) |

*Use the **"Copy Diagnostic Report"** button in the GUI to report your laptop model & results!*

---

## License & Credits

- Scripts & GUI in this repository: **MIT License** (see [LICENSE](LICENSE)).
- `PawnIO` & `RyzenSMU.bin`: Copyright © [namazso](https://github.com/namazso) (`PawnIO.Modules` licensed under **LGPL-2.1-or-later**).
- PM Table offset reference: [ZenStates-Core](https://github.com/irusanov/ZenStates-Core).
