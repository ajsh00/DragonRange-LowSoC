# DragonRange-LowSoC（中文说明）

**[English Documentation (README.md)](README.md)**

> **AMD Ryzen 7000HX（Dragon Range）笔记本专用的纯软件免拔插 SoC 低功耗工具** — 插电待机下将 SoC 功耗从 **~10 W（`1.10 V`）直降至 ~2.5 W（`0.80 V`）**，整机封装省电 **~10 W**，待机温度直降 **6–10 °C**。
> **全程免拔插充电器 · 无需禁用 Microsoft AC 适配器 · 不改 BIOS · 不关 Secure Boot · 零变砖风险。**

---

## 一、原理解析：为什么 7940HX / 7945HX / 7845HX 插电待机这么热？

AMD **Dragon Range** 系列（`7945HX3D / 7945HX / 7940HX / 7845HX / 7745HX`）直接沿用了桌面端 Zen 4 多芯片架构（CCD + 6nm cIOD）。只要插上电源，固件就会把 `VDDCR_SOC` 钉死在 **`1.10 V`**，哪怕完全空载 SoC 也要白烧 **`9–10 W`**，导致插电待机整机封装动辄 15–25 W、温度 70 °C+、风扇呼呼响。

此前网上常见的野路子要么是 **UMAF 魔改 BIOS 电压**（无 FlashBack 的天选等机型极易变砖），要么是每次开机手动 **拔电源 → 禁用 Microsoft AC 适配器 → 插电源**（繁琐、破坏电源识别、重启/休眠失效）。

通过反汇编 AMD 官方 AGESA 固件表 `SSDT\AMD\Vortex__`，我们定位到了拔插电源底层真正调用的 **Dragon Range 未公开 MP1 SMU 原生指令**：

```
插拔充电器 -> DSDT ADP0._PSR() -> \_SB.ALIB(0x01, AC=0 / DC=1)
           -> SSDT (AMD\Vortex__) A026 -> A011 -> A018
           -> MP1 SMU 邮箱 (SMN: MSG=0x03B10530, RSP=0x03B1057C, ARG0..5=0x03B109C4..0x03B109D8)
                ├── 0x69 (6参数全0) = 固件原生 DC 低功耗 SoC 态 (~0.80V / ~2.5W)
                └── 0x68 (6参数全0) = 固件原生 AC 满血态 (~1.10V / ~10W)
```

借助**微软 WHQL 官方签名驱动 [PawnIO](https://github.com/namazso/PawnIO.Setup)** + 官方签名模块 **`RyzenSMU.bin`**（新版 HWiNFO64 / FanControl 同款，替代已淘汰的 `WinRing0`，兼容 Secure Boot），即可在**完全不拔电源、不禁用 Microsoft AC 适配器**的前提下，直接向 MP1 SMU 发送 `0x69` / `0x68`，并配合 Windows 计划任务实现**开机 / 登录 / 休眠唤醒 / 插电全自动生效**！

---

## 二、本机实测数据（华硕天选 5 Pro · FA607PV · R9 7940HX）

数据直读自硬件 SMU PM Table（`PMVer = 0x540208`），全程插电（`PowerOnline = True`、`Microsoft AC Adapter = OK`、零电池放电）：

| 状态 | 指令 | `VDDCR_SOC` | SoC 功耗 (SVI3) | Core+SoC+MISC 瞬时总功耗 | CPU 温度 (`Tctl`) |
| :--- | :---: | :---: | :---: | :---: | :---: |
| 原厂满血 AC 态 | `MP1 0x68` | `1.100 V` | `9.96 W` (`9.02 A`) | `22.13 W` | `67.5 °C`（此前最高 ~`72 °C`） |
| **免拔插低功耗 SoC 态** | **`MP1 0x69`** | **`0.805 V`** | **`2.54 W` (`3.15 A`)** | **`11.32 W`** | **`61.2 °C`** |
| **实际收益** | 纯软件免拔插 | **-0.295 V** | **省 ~7.4 W** | **省 ~10.8 W** | **降 6–10 °C** |

---

## 三、安全性保障（绝对不会写坏 BIOS / 变砖）

1. **纯易失性运行时指令**：`MP1 0x69 / 0x68` 只修改 CPU 内部 SMU 的运行时状态，与你平时拔插充电器完全等价，**不写 SPI Flash、不写 UEFI NVRAM、不改 BIOS、不碰 EC**。只要重启电脑，100% 恢复出厂状态。
2. **驱动层签名白名单**：`PawnIO` 在内核中强制校验证书并加载 `RyzenSMU.bin`，其寄存器写权限被硬编码限制在 SMU 邮箱区间，物理上不可能写入 BIOS 闪存。
3. **多层硬核安全拦截（GUI 自动检测）**：
   - 自动拦截 **台式机**（无电池设备禁止运行）。
   - 自动拦截 **非 Dragon Range CPU**（严格校验硬件 `CodeName == 28` + `SMU 主版本 0x54`，台式机 7950X/7800X3D、Intel 处理器、单芯片锐龙 7840HS/8845HS 全部硬拦截）。
   - 指令硬白名单：只允许 `0x68` 和 `0x69`。
4. **防重启循环门禁**：GUI 默认锁定「安装开机自启」按钮，必须先完成全部 7 项资格检测 **且手动点一次「进入低功耗 SoC 态」验证不蓝屏** 后，才解锁安装全自动任务（尤其保护已设置激进 PBO 负压 CO 的机器）。
5. **100% 明文开源**：所有脚本均为明文 PowerShell + WPF 代码，无任何编译黑盒 `.exe`，欢迎全网审计。

---

## 四、使用步骤（带图形界面 GUI）

1. **安装官方微软签名驱动 PawnIO**（如已装新版 HWiNFO64 可能已自带）：
   - 前往 [namazso/PawnIO.Setup Releases](https://github.com/namazso/PawnIO.Setup/releases) 下载 `PawnIO_setup.exe` 安装。（也可以直接先打开本工具 GUI，检测页自带一键跳转下载按钮）
2. **解压本仓库全部文件**，双击根目录下的 **`Launch-GUI.cmd`**（同意管理员 UAC 授权）。
3. **查看 7 项资格检测**：
   - 支持中英一键切换；如你此前手动禁用过 `Microsoft AC 适配器`，GUI 会自动识别并提供**一键启用修复按钮**。
   - 全部绿灯后底部横幅变绿，操作按钮自动解锁。
4. **先手动测试**：点击 **「一键进入低功耗 SoC 态 (MP1 0x69)」**，3 秒后可直接在界面实时遥测卡片里看到 `VDDCR_SOC` 降到 `~0.80–0.85 V`、`SoC` 降到 `~2.5–3.9 W`！
5. **按需开启全自动**：确认稳定后，点击 **「安装全自动省电任务」**（自动部署至 `C:\Program Files\DragonRangeLowSoC`，注册系统级计划任务 `\DragonRange_AutoLowSoC`）：
   - 开机启动（+15s）
   - 用户登录（+10s）
   - 休眠 / 睡眠 / 快速启动唤醒（Event ID `1`，+5s）
   - 插拔电源适配器（Event ID `105`，+3s）

---

## 五、常见问题（FAQ）

- **对游戏和性能有影响吗？**
  - 日常办公、写代码、看视频、轻度游戏完全无感，且显著降温降噪。
  - 由于 `MP1 0x69` 会进入 DC 的 SoC/内存节能策略，如果准备玩**吃内存带宽的高帧率电竞/大型 3A**，可在 GUI 里一键点 **「恢复满血 AC 态 (MP1 0x68)」**（下次重启/休眠唤醒/重插电源前会一直保持满血）。
- **如何彻底卸载？**
  - 在 GUI 内点击 **「卸载自动任务并恢复满血」** 即可一键清空计划任务与安装目录；如连驱动也想删，在 Windows「设置 → 应用 → 已安装的应用」卸载 **PawnIO** 即可。
- **反作弊兼容性？**
  - `PawnIO` 为微软 WHQL 官方签名驱动（HWiNFO64 / FanControl 官方同款），安全性远高于 `WinRing0`。极少数超严内核反作弊（如 FACEIT）偶发会提示通用硬件访问驱动，按需使用或一键卸载即可。
- **`Core\RyzenSMU.bin` 文件校验**
  - 来源：官方 [namazso/PawnIO.Modules](https://github.com/namazso/PawnIO.Modules) v0.2.12（LGPL-2.1 协议，原封未改）。
  - SHA-256：`301D9CA397108E09F31BFBD5AC4C9BB4F352A5DE68532C32DB3BA7DDCDE93450`
  - **内核级防篡改**：`PawnIO.sys` 在内核加载 `RyzenSMU.bin` 前会强制校验 `namazso` 的密码学签名——哪怕改坏 1 个字节都会被内核直接拒载，因此任何人都无法在其中植入恶意代码。
