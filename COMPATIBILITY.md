# CPU 兼容性 / CPU compatibility

[简体中文说明](README_zh.md) · [English guide](README.md)

**目前找到 11 款 Dragon Range 系列候选型号，其中只有 1 款有本项目的实机切换记录。** 7000HX 有 7 款，8000HX 有 4 款。下表的型号链接用于核对 AMD 产品代号。它们不代表 AMD 为本工具提供背书，也不能确认某台笔记本的固件支持切换。

**11 candidate models, one previously observed CPU and laptop pairing.** AMD lists these processors under Dragon Range and describes the four 8000HX models as Dragon Range-R in its [processor reference guide](https://www.amd.com/content/dam/amd/en/documents/partner-hub/ryzen/ryzen-consumer-master-quick-reference-competitive.pdf). The links identify the silicon family. Firmware behavior still needs individual verification.

| AMD 官方型号 / AMD model | 系列 / Series | 项目证据 / Evidence |
|---|---|---|
| [Ryzen 9 7940HX](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-9-7940hx.html) | 7000HX | ASUS FA607PV · 既有实测记录 / Prior observation |
| [Ryzen 9 7945HX3D](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-9-7950hx3d.html) | 7000HX | 候选，待实测 / Unverified |
| [Ryzen 9 7945HX](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-9-7945hx.html) | 7000HX | 候选，待实测 / Unverified |
| [Ryzen 9 7845HX](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-9-7845hx.html) | 7000HX | 候选，待实测 / Unverified |
| [Ryzen 7 7840HX](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-7-7840hx.html) | 7000HX | 候选，待实测 / Unverified |
| [Ryzen 7 7745HX](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-7-7745hx.html) | 7000HX | 候选，待实测 / Unverified |
| [Ryzen 5 7645HX](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-5-7645hx.html) | 7000HX | 候选，待实测 / Unverified |
| [Ryzen 9 8945HX](https://www.amd.com/en/products/processors/laptop/ryzen/8000-series/amd-ryzen-9-8945hx.html) | 8000HX | 候选，待实测 / Unverified |
| [Ryzen 9 8940HX](https://www.amd.com/en/products/processors/laptop/ryzen/8000-series/amd-ryzen-9-8940hx.html) | 8000HX | 候选，待实测 / Unverified |
| [Ryzen 7 8840HX](https://www.amd.com/en/products/processors/laptop/ryzen/8000-series/amd-ryzen-7-8840hx.html) | 8000HX | 候选，待实测 / Unverified |
| [Ryzen 7 8745HX](https://www.amd.com/en/products/processors/laptop/ryzen/8000-series/amd-ryzen-7-8745hx.html) | 8000HX | 候选，待实测 / Unverified |

## 程序如何判断

1. 随附模块按 CPUID 识别芯片。当 Family = `0x19`（25）、Model = `0x61`（97）、PkgType = `1` 时，模块判为 Dragon Range，返回 `CodeName=28`。同一 Family 和 Model 的其他封装不能据此放行。[上游模块的枚举与判断](https://github.com/namazso/PawnIO.Modules/blob/0.2.12/RyzenSMU.p#L19-L145) · [封装字段来源](https://github.com/namazso/PawnIO.Modules/blob/0.2.12/RyzenSMU.p#L814-L834)
2. v1.0.1 默认识别笔记本机身，不要求安装电池、接入适配器、打开上盖或启用内屏。型号后缀不决定资格。切换还需管理员权限、AMD 处理器、签名有效的驱动、模块哈希、`SMU 0x0054xxxx` 和有效的邮箱状态。只允许两条模式指令。
3. 固件回执和实际观测分别记录。当前识别的遥测表只有 `0x540208`、`0x540108`、`0x540005`。未知布局不能自动写入、验证切换或解锁自启。手动切换在其余检查通过时仍可尝试，结果会标为无法确认。
4. 既有记录来自 Ryzen 9 7940HX、ASUS FA607PV、BIOS FA607PV.311、SMU `0x00546900` 和 PM 表 `0x540208`。本次复核了参考机的 CPUID 和机型检测。未在无电池或其他机型上验证真实切换。系列相近的 [9955HX](https://www.amd.com/en/products/processors/laptop/ryzen/9000-series/amd-ryzen-9-9955hx.html) 属于 Fire Range，未列入候选范围。

### 机型与芯片分开判断

[AMD 的 7945HX 规格](https://www.amd.com/en/products/processors/laptop/ryzen/7000-series/amd-ryzen-9-7945hx.html)同时列有笔记本和桌面机。[MINISFORUM BD790i](https://www.minisforum.com/collections/desk-mini-series/products/minisforum-bd790i) 也有 7945HX 和 7940HX 桌面主板型号。检测到 Dragon Range 不能证明整机一定是笔记本。

| 系统信息 | 默认处理 |
|---|---|
| [SMBIOS 机身类型](https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-systemenclosure)为 8、9、10、14、31 或 32 | 通过机型检查，仍需芯片和固件实检 |
| 明确为桌面、塔式、迷你电脑、一体机等非笔记本机身 | 禁止默认切换，即使系统类型显示为移动平台 |
| 机身类型同时出现笔记本和非笔记本 | 标为冲突。扩展坞不算主机机身 |
| 没有明确的机身信息 | 查 [Windows 系统类型](https://learn.microsoft.com/en-us/windows/win32/cimwin32prov/win32-computersystem)。优先使用 PCSystemTypeEx，缺失或为 0 时使用 PCSystemType，仅接受 2（Mobile） |

厂商填写的机身信息可能有误。用户若明确选择忽略机型判定，报告会标记 `Policy=ManualOverride`。这仅允许在其余检查通过后手动尝试，不能用于自动任务。非标准平台结果须与默认支持范围分开记录。

## How the program decides

The pinned [module](https://github.com/namazso/PawnIO.Modules/blob/0.2.12/RyzenSMU.p#L87-L145) maps AMD family 25, model 97, package type 1 to Dragon Range (code 28). The standard path uses SMBIOS laptop types 8, 9, 10, 14, 31 and 32. Only when the enclosure is inconclusive does it fall back to Windows mobile system type 2. A missing battery, closed lid or unknown power source does not block switching. Conflicting enclosure types and desktops are blocked by default. The experimental GUI exception applies only to the form factor for manual requests. Administrator rights, AMD vendor, driver signature, module integrity, chip, SMU `0x0054xxxx` and mailbox checks remain mandatory. Manual switching can receive a firmware acknowledgement on an unknown PM layout, but automatic writes and verification require a supported table and valid readings.

The historical observation comes from an ASUS FA607PV with BIOS FA607PV.311, SMU `0x00546900` and PM table `0x540208`. The current software revision has been tested with simulated responses. Independent hardware reports are welcome.

## 如何积累实测 / Collecting evidence

已公开的[参考机实测记录](README_zh.md#工作原理与既有观测)包含 Low 和 Full 两种状态。当前没有其他已核实的机型组合。是否能切换应按 CPU、整机型号、BIOS、SMU 版本、PM 表和指令方向分别判断。

若已经手动切换，在**重新检测或关闭界面前**点击“复制兼容性结果”。检查内容后可自愿提交到 [GitHub Issues](https://github.com/ajsh00/DragonRange-LowSoC/issues/new/choose)，选择 CPU 兼容性反馈。请勿公开完整日志或设备识别信息。无需为反馈额外切换模式。程序不自动上传。

After normal manual use, choose **Copy compatibility report** before rechecking or closing the window. Review the text before posting it to [GitHub Issues](https://github.com/ajsh00/DragonRange-LowSoC/issues/new/choose). No upload, extra switch or additional SMU command is triggered by copying.

| 字段 / Field | 判读 / Interpretation |
|---|---|
| `Policy` | Standard 为常规路径。ManualOverride 为跳过机型限制的实验结果，单独归类。Keep experimental reports separate. |
| `NotTested` 或 `Ack=NotSent` | 未测试或未发送，不能计入固件拒绝。No actual command outcome. |
| `Ack=Yes` | 收到本次指令的成功回执 1。A successful firmware acknowledgement alone does not establish a transition. |
| `Ack=NonOK` 或 `Ack=Unknown` | 返回非成功值，或没有可信回执。保留原始 Reply 和 Issue。An isolated error does not rule out a CPU family. |
| `BeforeV`、`SamplesV` | 切换前电压和复测序列。问号为无有效值。Before and post-request readings in volts. |
| `Estimated` | Full→Low 或 Low→Full 表示估算模式跨过阈值且连续两次符合目标。Low→Low 或 Full→Full 仅表示原来已经符合目标。Only a change between the two estimated states counts as transition evidence. |
| `Power` | 两次供电观测。电源变化或未知会削弱归因。Prefer comparable power and load conditions. |

维护兼容性表时，保留反馈链接、固件版本和两个方向的实际结果。把“仅回执成功”“观察到切换”“长期稳定”分别记录。来自不同 BIOS 的矛盾结果并列保留，不能把单台机器的反馈推广到全系列。
