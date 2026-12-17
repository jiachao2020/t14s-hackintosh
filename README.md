# ThinkPad T14s Gen 6（骁龙 X1E-78-100）黑苹果适配成果

针对 [sqlsec/Snapdragon-Hackintosh](https://github.com/sqlsec/Snapdragon-Hackintosh)（Yoga Slim 7x）的
**ThinkPad T14s Gen 6** 适配补丁、诊断工具与分析文档。上游项目让 macOS 27 直接跑在骁龙 X Elite 上，
本仓库记录把它迁到 T14s 上的全部增量工作。

## 机器与现状（2026-12）

- ThinkPad T14s Gen 6，X1E-78-100（12 核），32 GB，2880×1800 OLED 120 Hz
- 启动链：原厂 Insyde UEFI → UniXNU 菜单 → DarwinBoot → XNU + 原生驱动
- 正常：CPU 调频/温控、GPU（原生 Metal）、内屏与背光、NVMe、键盘/小红点/触控板、Wi-Fi、视频硬编硬解、电池电量、USB-A 与两个 Type-C 口
- 未做：音频（需 T14s 拓扑文件）、EC/风扇转速、HDMI、摄像头、指纹、NPU、RTC
- 已知问题：见下文

## patches/ — 在上游仓库上按序号应用

基于 sqlsec 仓库 main（2026-12-16 前后）验证，`git am` 或 `patch -p1` 均可：

| 补丁 | 内容 |
| --- | --- |
| 0001 | ADT：T14s 的键盘/触控板 I2C HID 设备 |
| 0002 | build-kc 脚本变量名修正 |
| 0003 | safe 条目 fb-bgra |
| 0004 | 显示：lossless 面板参数 |
| 0005 | USB：T14s 的 5 控制器表（a400000 多口 + a200000 单口，去掉 Yoga 的 a000000） |
| 0006 | Wi-Fi：T14s 供电引脚 |
| 0007 | 显示：T14s 原生面板（2880×1800） |
| 0008 | 显示：native active height 与 120 Hz |
| 0009 | Wi-Fi：PCIe 入站 ATU |
| 0010 | Wi-Fi：PCIe cfg0/ATU/GPIO/BHI 同步（现役版本；早期 preserve 变体在 `patches/alternatives/`） |
| 0011 | ADT：T14s 无刘海（去掉 notch） |

上游没有的启动参数：`x1e-window-high`（DarwinBoot 把 8 GiB 内核窗口放到内存顶部，32 GB 机器必需，
补丁在 `patches/efi/darwinboot-window-high.patch`，上游仓库内）、`x1e-bt-dma-flush`（无效参数，可删）。
菜单示例见 `config/unixnu-t14s-example.toml`（safe 条目 950 字符，experimental 1020 字符；
DarwinBoot 上限 1023 字符）。

## tools/ — 诊断

- **x1e-btlog.sh**：macOS 侧单次启动诊断中继。launchd 加载后把蓝牙/显示/Wi-Fi 状态快照（含 IORegistry 的
  swap/flip/vsync 计数器）、WindowServer 与蓝牙进程的统一日志、驱动日志环尾部，经
  `debug.x1e_ulog` 写进内核日志环；Linux 侧用上游 `tools/fetch-xnu-log.sh` 取回。全部输出有预算计数
  （软 200 KiB / 硬 245 KiB，内核上限 256 KiB），超限时保最后快照。
- **x1e-powerprobe.sh**：发热诊断的只读采样（温度 `debug.x1e_tsens`、三簇频率/占用
  `debug.x1e_cpufreq_clusters`、MEMLAT、Wi-Fi 中断与收帧、电池、top 进程），配合
  `docs/powerprobe-guide.zh.md` 的 6 场景流程使用。

## docs/

- **t14s-driver-analysis.zh.md**：2026-12-17 的全量驱动分析——设备树匹配矩阵、逐设备根因、
  启动参数预算（1023 字符上限的来源与分档方案）、三阶段适配路线图、固件校验和附录。
- **powerprobe-guide.zh.md**：给 macOS 侧智能体的发热检测流程（只读，两个可还原的运行时开关）。

## 已知问题（截至 2026-12-17）

1. **关机卡死**：NVMe 驱动同步等待命令完成，超时（5 s）后不清理队列，之后每条命令的完成号错位一格、
   永不恢复，APFS fsync 失败后系统挂起。关机前先退出应用可降低触发概率；修法是超时后丢弃过期完成。
2. **发热大、风扇满转**：现象确认，根因待 `tools/x1e-powerprobe.sh` 的场景采样定位
   （嫌疑：无 CPU 深度空闲、GPU 高频驻留、Wi-Fi 收帧量为 Linux 同网络的 35 倍）。
3. **Wi-Fi 切换慢**（热点→办公网 >1 分钟）：日志环被 91 分钟会话冲掉，未取到切换时间线。
4. **登录偶发黑屏卡死**：间歇性，两轮带显示计数器的 instrument 启动未复现。
5. **蓝牙**：内核侧就绪（H4 通道、固件 BTFW.HAMILTON.2.0），用户态传输守护进程
   `org.x1e.bluetool` 因登录后死机史而禁用中。

## 许可

本仓库的补丁与脚本基于上游 MIT 代码的改编，按 MIT 发布（见 LICENSE）。上游与
[macOS-DroidVM](https://github.com/Droid-VM/macOS-DroidVM)、[UniXNU](https://github.com/UniXNU)
等项目是这一切的基础，致谢清单见上游 README。本仓库不含任何 Apple、高通或联想的二进制文件。

> 注意：每台机器必须用上游 `tools/gen-identity.py` 生成自己的序列号/MLB/MAC；
> `config/machine.env` 与任何身份信息都不应提交。
