# DragonRange-LowSoC

[简体中文](README_zh.md) · [CPU compatibility and hardware observations](COMPATIBILITY.md)

Request the low-power SoC policy on a plugged-in AMD Dragon Range laptop without unplugging the charger or disabling the Microsoft AC Adapter. Includes an English/Chinese WPF interface, telemetry, command-line tools and optional automation.

> [!WARNING]
> This tool uses undocumented SMU power commands through PawnIO. Firmware differences, aggressive Curve Optimizer settings or memory tuning may cause freezes, WHEA errors or crashes. Save your work first. Test on AC power and check stability manually before installing automation. Voltage readings cannot establish long-term stability. See [LICENSE](LICENSE).

## Hardware scope

[11 candidate processors](COMPATIBILITY.md) span Dragon Range 7000HX and Dragon Range-R 8000HX. The project has prior switching observations for **one pairing**, a Ryzen 9 7940HX in an ASUS FA607PV. A model name alone cannot establish support.

**v1.0.1 does not require an installed battery.** The SMBIOS enclosure identifies a laptop. When enclosure information is inconclusive, the Windows mobile system type is used. Battery presence, line power and adapter status do not gate switching. The tool checks AMD silicon code 28, SMU `0x0054xxxx`, the signed driver, the pinned module and a responsive mailbox.

To check the platform only, run `CLI_Shortcuts\Check-Platform.cmd` after extracting the folder. This requires neither elevation nor PawnIO. It does not test firmware acceptance.

## Quick start

1. Install [official PawnIO](https://github.com/namazso/PawnIO.Setup/releases) if needed.
2. Extract the complete directory on 64-bit Windows with Windows PowerShell 5.1. Run `Launch-GUI.cmd` and approve elevation.
3. Check the top status bar. Use **Show 7 checks** to expand the details. A blocking issue opens them automatically. The optional AC adapter repair appears only for an explicitly disabled device.
4. With AC connected and the laptop idle, select **Enter Low SoC**. After an acknowledgement, the program waits three seconds and takes up to four readings 600 ms apart. It requires two consecutive matches. Select **Restore Full AC** to restore the performance policy.
5. Observe stability before opting in to automation. Both first install and update require a verified manual Low request in the current session, explicit confirmation and two fresh matching readings at install time.
6. When removing automation, choose whether to request Full AC as a separate step. If eligibility fails, only removal is offered. Uninstall PawnIO in Windows Settings only if other applications no longer need it.

### If Windows misidentifies the enclosure

The second check may offer **Ignore form factor**. Desktop boards and nonstandard firmware are unverified. A switch could cause crashes or data loss. Save your work and review the warning. The default is No.

Accepting the warning rechecks the actual chip and remaining prerequisites without switching. Only manual Low and Full are available in this window. Re-Check or closing the window clears the exception. It cannot install or update automation and does not affect existing tasks. Firmware errors and telemetry failures cannot be corrected by ignoring the form factor.

## Interpreting the readings

- `SMU_OK` records the firmware acknowledgement. Low and Full are estimates using a 0.95 V threshold from the reference machine. Voltages at or below this threshold suggest Low.
- `Confirmed` requires two consecutive valid readings matching the request and the same PM table version as the probe. An invalid sample resets the count. Sampling retries never resend a mode command. `Mismatch` indicates a final reading suggesting the opposite mode. `Unverified` indicates insufficient or invalid readings, an unavailable layout or a PM version change. The log records samples in order under `SamplesV`. A `?` marks a missing reading.
- The supported PM tables are `0x540208`, `0x540108` and `0x540005`. With an unknown layout, manual commands are still available if other checks pass, but their effects cannot be verified and automation cannot be installed.
- Memory-intensive applications and games may perform differently under the low-power policy. Hardware monitoring and anti-cheat software can affect driver access. Review any diagnostic report for identifying details before sharing.

### When a request fails after the checks pass

The action area shows the error ID, any firmware reply and available voltage samples. See the log for details.

| Error | Next step |
|---|---|
| `LOCK_FAILED`, `PREFLIGHT_FAILED` | Wait for other operations to finish. Review the latest checks. |
| `SEND_ERROR`, `SMU_TIMEOUT`, `INVALID_REPLY` | The outcome is uncertain. Inspect the current state and driver before retrying. |
| `SMU_NON_OK` | Keep the raw response and BIOS version. Avoid automation. |
| `TARGET_MISMATCH` | Acknowledged, but the last reading disagrees. Check again at idle. |
| `VERIFY_UNSTABLE` | The last reading matches but two consecutive matches are required. Check at steady load. |
| `VERIFY_UNAVAILABLE`, `READ_FAILED` | The first follows an acknowledgement. The second occurs without a mode command. Check the PM layout and log. |
| `LOG_FAILED` | The operation completed. Check the output path and permissions. |

**Copy compatibility report** includes the most recent manual Low and Full outcomes, with chip, model, BIOS, firmware, reply, readings and issue ID. Re-Check and closing the window clear this session data. There is no automatic upload. Review before sharing. See [report fields and voluntary feedback](COMPATIBILITY.md).

## Automation

If an older task is installed, repeat the manual verification and use **Install or update**. Replacing the downloaded folder alone leaves the installed copy unchanged. Updating a disabled task keeps it disabled. Use Windows Task Scheduler to enable it again.

The optional SYSTEM task `\DragonRange_AutoLowSoC` uses files in `%ProgramFiles%\DragonRangeLowSoC`. It runs after boot (15 s), logon (10 s), wake event 1 (5 s) and power source change event 105 (3 s). Automation may reapply Low after a reboot.

Overlapping triggers are ignored while an instance is running. Automatic runs skip writes if two readings already suggest Low or if telemetry is unavailable. With v1.0.1 automation installed, an acknowledged manual Full request in standard mode takes priority for 20 seconds. A form factor exception never sets or clears that marker. Later events can still reapply Low. Installation and removal check task ownership and installation records. If registration cannot be verified, files may be retained for a task that is still active. Inspect the action path in Task Scheduler. If the installation record is invalid, keep the directory and error details for troubleshooting.

## Command line and tests

`CLI_Shortcuts` contains Platform, Status, Low and Full shortcuts. Run the following queries from the project directory in Windows PowerShell 5.1.

~~~powershell
.\Core\Set-SoCMode.ps1 -Mode Platform
.\Core\Set-SoCMode.ps1 -Mode Status
.\Core\Set-SoCMode.ps1 -Mode Probe -Silent -LogFile "$env:TEMP\DragonRange-probe.log"
~~~

- `Low` and `Full` request hardware changes. `Status` reads telemetry and `Probe` checks platform and firmware readiness. For `Platform`, exit 0 only means the inventory completed. Use a dedicated log file. The tool keeps the latest 60 entries and refuses to rotate unrelated files. Choose a new filename if necessary. A logging failure does not undo a completed operation.
- `Set-SoCMode.ps1` exits with 0 for completion or a policy skip, 1 for a failed check or command, 2 for unverified readings, 3 for a mismatch and 4 for a log write failure after success.
- `Core\Install-AutoTask.ps1` supports `-RunNow`. Using this option on a disabled task cancels the update. Silent installation requires `-ConfirmManualTest` after a successful manual test. `Core\Uninstall-AutoTask.ps1` removes the task and runtime files. Add `-RestoreFullAC` to also request Full.
- Run `powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\Tests\Offline.Tests.ps1` for isolated regression tests with simulated hardware. A successful `-SelfTestOnly` GUI exit indicates that the interface test ran. See the separate eligibility result. Add `-SelfTestOut` with a dedicated filename to save the report.

## Mechanism and historical measurements

The project traced the reference laptop's `SSDT\AMD\Vortex__` ACPI path to two MP1 power requests. The shared bridge limits the power-mode commands to `0x69` (Low) and `0x68` (Full). It contains no BIOS flashing routine. Firmware behavior can vary across laptops.

~~~mermaid
flowchart LR
    A["Reference ACPI power change"] --> B["ALIB 0x01"]
    B --> C["Vortex A026 → A011 → A018"]
    C --> D["MP1 mailbox"]
    D --> E["0x69 · Low"]
    D --> F["0x68 · Full"]
~~~

| Historical sample | SoC voltage | SoC power | Core + SoC + MISC | Tctl |
|---|---:|---:|---:|---:|
| Full | 1.100 V | ~10 W | 22.13 W | 67.5 °C |
| Low | 0.805 V | 2.54 W | 11.32 W | 61.2 °C |

These are instantaneous AC-powered readings from the same 7940HX laptop. The three-rail sum differed by 10.81 W and Tctl by 6.3 °C. The three-rail sum, SMU PPT and wall power are different metrics. Hardware validation of this revision is pending.

## Source and credits

- `Core\DragonRangeSmu.cs` is the shared runtime-compiled bridge. Keep the entire `Core` folder together.
- The bundled `RyzenSMU.bin` is from [PawnIO.Modules 0.2.12](https://github.com/namazso/PawnIO.Modules/releases/tag/0.2.12) under LGPL-2.1-or-later. Expected SHA-256 is `301D9CA397108E09F31BFBD5AC4C9BB4F352A5DE68532C32DB3BA7DDCDE93450`. A mismatch blocks loading.
- The scripts, GUI and C# source are MIT-licensed. PM table reference comes from [ZenStates-Core](https://github.com/irusanov/ZenStates-Core/blob/master/Hardware/PowerTable.cs#L295-L308).
