# ThinkPad T14s Gen 6（骁龙 X1E78100）黑苹果：驱动分析、设备树匹配与适配方案

> 依据：2026-12-17 在本机做的只读检查（`ioreg`、`sysctl debug.x1e_*`、驱动自诊断、合盖实测），以及三份源码的核对——上游 `sqlsec/Snapdragon-Hackintosh` main 分支、Linux 主线 `hamoa.dtsi`（SoC）、`x1e78100-lenovo-thinkpad-t14s.dtsi`（本机）与 `x1e80100-lenovo-yoga-slim7x.dts`（上游参照机 Yoga Slim 7x）。
> 本机的 Linux 分区从 macOS 侧无法读取，所以硬件事实来自 Linux 主线设备树，而不是你机器上的那份。两者描述同一块硬件，结论不受影响。

---

## 0. 摘要

**这台机器的基础体验已经完整，剩下的问题不是"驱动没加载"，而是三类原因：功能开关没打开、用户态组件没接上、驱动里写死了 Yoga 的板级参数。**

| 档位 | 设备 |
| --- | --- |
| 正常工作 | CPU 调频与温控、GPU（原生 Metal）、内置屏与背光、NVMe 与 APFS、键盘、小红点、触控板、Wi-Fi、视频硬编硬解、电池与充电、USB（至少全速设备） |
| 只差开关 | Type-C 外接显示（两个口接线都与 Yoga 一致）、睡眠与合盖 |
| 卡在用户态 | 蓝牙（内核侧已就绪，替代守护进程被禁用，启用后曾死机） |
| 要改驱动 | 音频、EC（风扇转速、充电阈值）、光线传感器、电池容量显示 |
| 要移植 | HDMI、摄像头、NPU、指纹、WWAN（选配） |

五个关键判断：

1. **设备树不是瓶颈。** 本机真正的 Apple 设备树只有 20 个节点，靠它匹配的驱动只有 GPU 半虚拟节点和两个 I2C HID 设备。其余驱动挂在 `IOResources` 上，用源码里写死的物理地址和 GPIO 工作。适配 T14s 的实质是审计驱动常量，而不是补设备树节点。
2. **T14s 与 Yoga 的硬件差异只有 5 处。** 两个 SoC 相同，SoC 级外设（CPU、GPU、显示控制器、USB、NVMe、Wi-Fi、蓝牙、Type-C 两个口）的地址和引脚全部一致。不同的是：EC 的位置和协议、扬声器的布局、第三个 Type-C 口换成了 HDMI、多一个 USB 2.0 控制器、没有触摸屏。
3. **启动参数有 1023 字符的硬上限**，来自引导器 DarwinBoot 的固定缓冲区，与 EFI 分区空间无关。当前 1020 字符，其中约 70 字符是诊断用的。
4. **风险集中在两处**：睡眠是上游标为"待验证"的实验路径；蓝牙启用后曾导致死机。两者都需要先搭好取证手段再动。
5. **应分三档推进**：先做不改代码的（Type-C 显示、睡眠、蓝牙），再做小改动（电池单位、幽灵 USB 口），最后才是需要移植的（音频、HDMI 等）。

---

## 1. 对象与证据

### 1.1 本机身份

| 项 | 值 |
| --- | --- |
| 硬件 | ThinkPad T14s Gen 6，骁龙 X1E78100（12 核，3 簇），32 GB LPDDR5X，2880×1800 OLED |
| macOS 自称 | `Mac17,11`，"Apple M5 Pro"，`hw.target = K114cAP` |
| 系统版本 | macOS 27.2（26B8125），内核 Darwin 25.5.0（XNU 12377 加上游补丁） |
| 设备树根标识 | `K114cAP`、`Mac17,11`、`lenovo,yoga-slim7x`、`qcom,x1e80100` |
| 存储 | Samsung MZAL81T0HDLB 1 TB；分区：Windows、Linux（`disk0s5`、`disk0s7`）、macOS APFS（`disk0s8`）、iSC 日志环（`disk0s9`）、EFI（`disk0s1` 272.6 MB，`disk0s6` 2.1 GB） |
| 原生 kext | 11 个 `com.x1e.driver.*`：GopDisplay、I2CHID、UsbXhci、Wifi、Bluetooth、NVMeBlock、AdrenoProbe、CpuMetal、Ethernet、EAN、SoftwareAES |

**当前内核不是上游原版。** 启动参数里有 6 个上游 main 没有的开关（`x1e-panel-w/h`、`x1e-window-high`、`x1e-bt-dma-flush`、`sample-name`、`sample-period`），USB 主机表从上游的 3 个扩到了 5 个，设备树里的 HID 产品名写的是 "ThinkPad T14s Gen 6"。说明已有人在上游基础上做过一轮 T14s 适配。这轮改动的来源和完整性需要你自己确认，本报告按"现状可用"处理。

### 1.2 证据的边界

- **已实测**：合盖传感器的读数变化（13:43:07 变 0，13:43:18 变 1）；USB 上枚举出的 2.4G 接收器；Wi-Fi 连接；视频解码会话。
- **来自驱动自诊断**：GPU、显示、触控板、蓝牙、音频、Type-C、DSP 的内部计数器。
- **来自源码核对**：驱动匹配方式、硬编码常量、开关的默认值与运行时可写性。
- **无法确认**：摄像头、光线传感器、指纹的接线（只存在于原厂固件的 ACPI 表里）；`usb_2` 控制器上挂的是什么；已安装的 DSP 固件来自 T14s 还是 Yoga。

---

## 2. 启动链与驱动架构

### 2.1 启动链

```
原厂 Insyde UEFI（Gunyah 占据 EL2）
 └ UniXNU.efi        引导菜单，读取 <ESP>/EFI/UniXNU/unixnu.toml
    └ DarwinBoot.efi 加载内核集合、设备树、信任缓存、固件包；启动参数超过 1023 个 ASCII 字符即拒绝启动
       └ XNU（EL1）+ 补丁 → 原生 kext 与 Apple 自带 kext → 桌面
```

看门狗、DSP 启动、部分 SMMU 由 Gunyah 或 TrustZone 处理，驱动通过 SCM/PAS 调用使用。

### 2.2 两类驱动

**第一类：经设备树匹配。** 只有两个原生驱动属于这一类。

| 驱动类 | 匹配的设备树节点 | 匹配条件 |
| --- | --- | --- |
| `AppleParavirtGPU` | `arm-io/gpu` | `IONameMatch = paravirtualizedgraphics,gpu` |
| `SnapI2CHIDBus` | `arm-io/i2c-hid-kbd`、`arm-io/i2c-hid-tpd` | `IONameMatch = snapintosh,geni-i2c-hid` |

Apple 自带的 kext 则匹配 `cpus`（`ArmCpu`）、`intc@0`（中断控制器）、`psci`、`options`（NVRAM）。

**第二类：挂在 `IOResources` 上的"伪驱动"。** Wi-Fi、蓝牙、NVMe、USB 管理器、GPU 探测、显示（第二个人格）、软件 AES 等都以 `IOResourceMatch = IOKit/IOBSD` 启动，不依赖任何设备树节点，直接访问写死的地址。甚至 USB 的 5 个主机控制器也不在设备树里，而是由 `X1EUsbManager` 按源码里的表发布。

**这意味着：** 给设备树补节点不会带来任何新驱动；要让一个设备工作，必须有人为它写常量。

### 2.3 驱动清单

| kext | 源码位置 | 板级依赖 | 本机状态 |
| --- | --- | --- | --- |
| `GopDisplay` | `tools/stage1-kc/native-display/`（57 个文件） | 最多，见第 3.4 节 | 已加载，多数子系统正常 |
| `I2CHID` | `native-input/` | 无，参数全部来自设备树 | 正常 |
| `UsbXhci` | `native-usb/X1EUsbXhci.cpp` | 主机表（地址、总线号、xHCI 偏移） | 正常，已扩成 5 口 |
| `Wifi` | `native-wifi/` 加独立构建的 Ath12k 组件 | PCIe4、GPIO 117/214 | 正常，AWDL 未启动 |
| `Bluetooth` | `native-bt/` | QUP1 的 SE6 串口、GPIO 56–59/116 | 内核侧就绪，用户态断开 |
| `NVMeBlock` | `native-nvme/` | PCIe6a，以及 `machine.env` 里的 LBA 白名单 | 正常 |
| `AdrenoProbe`、`CpuMetal` | `native-gpu/`、`X1ECpuMetal.cpp` | 无（SoC 级） | 正常 |
| `Ethernet` | `X1EEthernet.cpp` | 无。它是 Wi-Fi 的基类，不是有线网卡 | — |
| `EAN`、`SoftwareAES` | `native-aes/` | 无 | 正常 |

未构建的可选驱动：`Camera`（仅支持 Yoga 的 OV02C10）、`CdspNpu`。

### 2.4 用户态组件

| 路径 | 作用 | 状态 |
| --- | --- | --- |
| `/usr/local/libexec/x1e-wpa_supplicant` | Wi-Fi 认证（`-Dsheng`） | 运行中 |
| `/usr/local/libexec/x1e-bluetool` | 冒充 Apple 的 `com.apple.BlueTool`，让 `bluetoothd` 使用内核的 H4 通道 | 已禁用 |
| `/usr/local/libexec/x1e-dp0d`、`x1e-display-ready.sh` | Type-C 外接显示的帧缓冲服务与启动看门狗 | 运行中，空转 |
| `/usr/local/libexec/x1e-vt-encoderd` | 视频硬编硬解守护进程 | 运行中 |
| `/usr/local/libexec/x1e-btlog.sh` | 把诊断信息转进内核日志环，供 Linux 取回 | 运行中 |
| `/Library/Audio/Plug-Ins/HAL/X1EAudio.driver` | CoreAudio HAL 插件，按 Yoga 命名 | 已安装，无设备可连 |
| `/Library/GPUBundles/NativeAdrenoMetalV2.bundle` | Adreno 原生 Metal | 使用中 |
| `/private/var/firmware/qcom/x1e80100/LENOVO/83ED/` | DSP 固件 12 个文件 | 已安装，来源待确认 |

---

## 3. 设备树匹配情况

### 3.1 本机设备树全量（20 个节点）

| 节点 | 关键属性 | 被谁匹配 |
| --- | --- | --- |
| 根 `device-tree` | `compatible` 含 `lenovo,yoga-slim7x`；机型身份、序列号 | `IOPlatformExpertDevice` |
| `chosen` | 启动 UUID、三个 MAC 地址、内存信息 | 内核 |
| `cpus/cpu0…cpu11` | `qcom,oryon`，逻辑簇 0（核 0–7）与 1（核 8–11） | `ArmCpu` |
| `psci` | `arm,psci-1.0`，`smc` | 内核 |
| `arm-io/intc@0` | GICv3 | `AppleInterruptController` |
| `arm-io/gpu` | `paravirtualizedgraphics,gpu` | `AppleParavirtGPU` |
| `arm-io/i2c-hid-kbd` | GENI 基址 `0xB80000`，地址 `0x3a`，中断引脚 67 | `SnapI2CHIDBus` |
| `arm-io/i2c-hid-tpd` | GENI 基址 `0xB80000`，地址 `0x15`，中断引脚 3 | `SnapI2CHIDBus` |
| `arm-io/bluetooth` | `qcom,wcn7850-bt`，3.2 Mbaud | 无驱动匹配，由 `X1EBluetooth` 另行发布服务节点 |
| `defaults` | `sleep-disabled = 1` | 内核电源管理 |
| `product`、`options` | 产品描述、NVRAM | 内核 |

与上游的设备树生成器相比，本机只有两处不同：HID 产品名改成了 T14s，并去掉了触摸屏节点（上游有 `i2c-hid-ts`）。根节点的 `compatible` 仍写着 Yoga。

### 3.2 设备树之外的"隐形设备树"

| 内容 | 定义位置 | 本机与上游的差异 |
| --- | --- | --- |
| USB 主机表 | `X1EUsbXhci.cpp` 的 `kControllers[]` | 上游 3 项，本机 5 项 |
| Type-C 重定时器表 | `X1ETypecDp.h` 的 `kDpPorts[]` | 未改，前两项恰好与 T14s 一致 |
| 睡眠用的引脚 | 内核补丁 0038 | 未改，与 T14s 一致 |
| 音频图 | `X1EAudioEngine.h` | 未改，仍是 Yoga 的 |
| EC | `X1EYogaEC.h` | 未改，指向 Yoga 的 EC |

### 3.3 地址换算规则

后续对照会反复用到：

- **I2C**：Linux 的 `i2cN` 在物理地址 `0xB80000 + N × 0x4000`；上游源码里的 "I2C(N+1)" 是同一个控制器。
- **USB**：Linux 的 `usb@a000000 / a200000 / a400000 / a600000 / a800000` 依次对应 macOS 的总线 1 到 5。
- **GPIO**：TLMM 第 n 号引脚的寄存器在 `0x0F100000 + n × 0x1000`。

### 3.4 覆盖矩阵：Linux 设备树对本机

状态含义：**一致** 表示接线与 Yoga 相同，驱动可直接用；**不同** 表示必须改驱动。

| 硬件 | Linux 设备树里的位置 | macOS 侧对应 | 状态 |
| --- | --- | --- | --- |
| CPU 与调频 | `cpus`，3 个硬件簇 | `ArmCpu` 加 `X1ECpuFreq` | 一致，正常 |
| 温度传感器 | `tsens0…3` | `X1ETsens` | 一致，正常 |
| GPU | `gpu@3d00000` 加 GMU | `AdrenoProbe` 加 Metal 插件 | 一致，正常 |
| 显示控制器与面板 | `mdss`、`eDP@aea0000`、`INTF_5` | `AppleParavirtDisplay` | 面板时序已适配，正常 |
| NVMe | PCIe6a，复位 GPIO 152 | `NVMeBlock` | 一致，正常 |
| Wi-Fi | PCIe4，复位 GPIO 146 | `Wifi` | 一致，正常 |
| 蓝牙 | SE6 串口，GPIO 56–59、116、117、214 | `Bluetooth` | 一致，内核侧正常 |
| 键盘、小红点 | `i2c0` 地址 `0x3a`，中断 GPIO 67 | `i2c-hid-kbd` | 一致，正常 |
| 触控板 | `i2c0` 地址 `0x15`（ELAN）或 `0x2c`，中断 GPIO 3 | `i2c-hid-tpd` | 一致，正常 |
| 触摸屏 | `i2c8` 地址 `0x10` | 无 | 本机为非触屏，不适用 |
| Type-C 口 0（靠屏幕） | PS8830：`i2c3` 地址 `0x08`，复位 PM8550 GPIO10 加 TLMM GPIO10；`usb@a600000`；PHY `0xFD5000`；DP0 | 驱动端口表第 0 项 | **一致**，开关未开 |
| Type-C 口 1（靠用户） | PS8830：`i2c7` 地址 `0x08`，复位 TLMM GPIO176；`usb@a800000`；PHY `0xFDA000`；DP1 | 驱动端口表第 1 项 | **一致**，开关未开 |
| HDMI | 第三组 PHY `0xFDF000` 走 DP，再经 Realtek RTD2171 桥；HPD 在 GPIO 126 | 无 | **不同**，Yoga 没有 |
| USB-A ×2 | `usb@a400000` | 总线 4 | 一致，正常 |
| 第三组 USB 通道 | `usb@a000000`（无 USB 接线，PHY 给了 HDMI） | 总线 1 | **不同**，幽灵端口 |
| USB 2.0 控制器 | `usb@a200000` | 总线 5，有节点无控制器 | **不同**，用途未知 |
| EC | `i2c6` 地址 `0x28`，中断 GPIO 66，协议 `lenovo,thinkpad-t14s-ec` | `X1EYogaEC` 读 `i2c5` 地址 `0x76` | **不同** |
| 电池与充电 | pmic-glink | `X1EBattery` | 一致，正常 |
| 合盖 | GPIO 92，低电平有效 | 合盖轮询 | 一致，读取正常 |
| 音频 | 2 个 WSA8845 在 SoundWire 0；WCD9385 复位 GPIO 191；有耳机孔 | `X1EAudioEngine` 按 4 个扬声器、两条总线写的 | **不同** |
| 视频编解码 | Iris VPU | 视频半虚拟驱动加 `x1e-vt-encoderd` | 一致，正常 |
| DSP 固件加载 | `remoteproc@6800000` | `X1EAdspPas` | SoC 级，开关未开 |
| 光线传感器 | 不在设备树里（走 DSP 传感器框架） | 固定值的虚拟设备 | 无真实数据 |
| 摄像头、指纹 | 不在设备树里 | 无 | 无 |
| NPU | CDSP 加 `qccdsp8380.mbn` | 未构建 | 未启用 |
| WWAN | PCIe5，复位 GPIO 149，使能 GPIO 221 | 无 | 选配，未驱动 |

### 3.5 结论

设备树层面没有需要补的节点。需要动的只有两处标识：根节点的 `compatible` 可以加上 T14s，供将来按机型分支；触摸屏节点已去掉，无需处理。真正的工作量在 5 处"不同"和若干个没开的开关。

---

## 4. 逐设备状态与根因

| 设备 | 现状 | 根因 | 证据 |
| --- | --- | --- | --- |
| Type-C 外接显示 | 不工作 | 启动参数没有 `x1e-ext`，策略为 0，端口从未探测 | `X1EDp0Status = unprobed`，`debug.x1e_dp0_auto = 0` |
| 睡眠 | 关闭 | 内核默认关闭；设备树写了 `sleep-disabled` | `debug.x1e_sleep_enable = 0` |
| 合盖 | 传感器读到，系统不知道 | 驱动只在睡眠开启时上报合盖 | 实测读数变化；源码里的 `x1e_sleep_enabled()` 判断 |
| 蓝牙 | 内核侧就绪，协议栈未起 | 替代守护进程 `org.x1e.bluetool` 被禁用；Apple 原版启动即退出 | tty 从未打开（`open=0`），HCI 计数全 0；原版退出码 1 |
| 隔空投送 | 不工作 | 依赖蓝牙；AWDL 也未启动 | `debug.x1e_wifi_awdl_stats: started=0` |
| 音频 | 无设备 | DSP 未启动，引擎休眠，且音频图按 Yoga 写 | `debug.x1e_adsp_pas = 0`；`spk ok=0 mic ok=0 hal=0` |
| EC、风扇 | 风扇能转（EC 自主控制），macOS 读不到 | 驱动读的是 Yoga 的 EC | `X1EYogaEcFan rc=-4` |
| 光线传感器 | 假数据 | 虚拟设备返回固定值；传感器框架未启动 | `lux=200 cct=6500K src=idle reports=0` |
| 电池显示 | 读数正常，健康度显示异常 | 容量以 mAh 填入了应为 mWh 的字段 | 设计容量 4511 ≈ 58000 ÷ 12.857，满充 4442 ≈ 57120 ÷ 12.857 |
| USB 3 速率 | 未证实 | 目前只枚举过全速设备 | 唯一设备是 2.4G 接收器 |
| 摄像头、指纹、NPU、HDMI | 无 | 无驱动 | 注册表无对应类 |
| RTC | 开机时间错误直到联网 | 每次开机时钟都停在 2026-12-02 16:26 | `last reboot` 四次启动同一时间 |

**与前期口头结论的勘误。** 过程中有四处我判断错了，以本报告为准：合盖引脚并非不同（同为 GPIO 92）；`hmtnv20.b112` 不是 Yoga 专属，驱动按芯片自己的板号选 NVM；这台机器有风扇，由 EC 独立控制；总线 1 上的 880 次 USB3 链路失败来自幽灵端口，不是故障。

---

## 5. 启动参数预算

### 5.1 上限的来源

启动参数写在 ESP 上的文本文件 `<ESP>/EFI/UniXNU/unixnu.toml` 里，文件本身不限长度。DarwinBoot 把它逐字符复制进 `boot_args.CommandLine[1024]`——这是它传给 XNU 的固定结构，只接受 ASCII。超过 1023 个字符时打印 `boot args rejected` 并拒绝启动，不会截断。所以参数只能换，不能加。

### 5.2 当前参数的分类

| 类别 | 参数 | 说明 |
| --- | --- | --- |
| 内核与启动 | `-v`、`vc-text`、`cpus`、`sheng-smp`、`rootauth`、`amfi_get_out_of_my_way`、`lp-sip0`、`droidvm-*`、`ca-*`、`x1e-panic-wait`、`k27-deny-exec` | 保留 |
| GPU 与显示 | `x1e-native-metal`、`x1e-fb-bgra`、`x1e-dpu-*`、`x1e-gpu-*`、`x1e-scale`、`x1e-relbuf-info`、`x1e-surface-fence`、`x1e-ddr-bw-floor`、`x1e-awdl*` | 保留 |
| Wi-Fi 与蓝牙 | `x1e-bt*`、`x1e-wifi-dma-flush`、`x1e-bt-coex` | 保留 |
| 电源与调频 | `x1e-cpufreq`、`x1e-memlat`、`x1e-batt`、`x1e-backlight` | 保留 |
| 输入 | `x1e-hid-irq`、`x1e-touch-native`、`x1e-input-boost` | 保留 |
| 自定义内核 | `x1e-panel-w/h`、`x1e-window-high`、`x1e-bt-dma-flush` | 上游没有，语义需你确认 |
| 诊断 | `sample-name`、`sample-period`、`x1e-wifi-trace` | 共 70 字符，可去掉 |

### 5.3 建议的条目

去掉三个诊断参数后基础串是 950 字符。各条目在基础串上叠加：

| 条目 | 追加的参数 | 长度 |
| --- | --- | --- |
| `t14s-main` | 无 | 950 |
| `t14s-dp` | `x1e-dpu-irq=2`（替换）、`x1e-ext=2 x1e-dp-auto=3 x1e-typec-pan=3 x1e-boot-wdog=300` | 1008 |
| `t14s-sleep` | `x1e-sleep=1` | 962 |
| `t14s-sleep-test` | `x1e-sleep=1 x1e-sleep-max=30` | 979 |
| `t14s-dp-sleep` | 外接显示参数加 `x1e-sleep=1` | 1020 |
| `t14s-audio` | `x1e-adsp-pas=2 x1e-audio=3` | 977 |
| `t14s-main` 加上游可选项 | `x1e-qrtr-probe=1 x1e-dpu-pcc=1 x1e-dpu-10bit=1` | 997 |

外接显示与音频的开关无法同时放进一个条目（1047 字符），分成两个即可。

基础串：

```
-v vc-text=1 cpus=12 sheng-smp=1 rootauth=0 amfi_get_out_of_my_way=1 lp-sip0=2050 droidvm-display-hz=120 droidvm-timebase-hz=24000000 ca-free-wakeup=1 ca-triple-buffer=1 x1e-panic-wait=25 k27-deny-exec=/usr/libexec/mobileactivationd,/usr/libexec/ospredictiond,/usr/libexec/dasd x1e-native-metal=1 x1e-fb-bgra=1 x1e-panel-w=2880 x1e-panel-h=1800 x1e-dpu-flip=2 x1e-scale=1 x1e-gpu-irq=1 x1e-gpu-dcvs=1 x1e-dpu-irq=1 x1e-gpu-va-gib=7 x1e-relbuf-info=1 x1e-surface-fence=1 x1e-gpu-preempt=3 x1e-hid-irq=2 x1e-cpufreq=3 x1e-memlat=1 x1e-batt=1 x1e-backlight=1 x1e-touch-native=2 x1e-gpu-cboost=11 x1e-input-boost=1 x1e-gpu-2m-pages=1 x1e-ddr-bw-floor=1 x1e-gpu-slumber=0 x1e-gpu-dcvs-min=2 x1e-gpu-dcvs-swap-opp=6 x1e-gpu-bw-fix=1 x1e-gpu-llcc=1 x1e-gpu-pt-wb=1 x1e-gpu-actlr=0x303 x1e-awdl=1 x1e-bt-coex=1 x1e-awdl-dp=4 x1e-gpu-anim-opp=10 x1e-bt=4 x1e-bt-irq=1 x1e-bt-vsc-shim=1 x1e-bt-lemask=1 x1e-window-high=1 x1e-wifi-dma-flush=1 x1e-bt-dma-flush=1
```

若确认 `x1e-panel-w/h` 可以去掉，还能再省 34 字符。

---

## 6. 适配路线图

原则：**一次只动一个变量；每个阶段都有明确的完成判据和回滚方式；先搭取证手段，再碰会死机的东西。**

### 阶段 0：基线与安全网（不改任何功能）

| 步骤 | 操作 | 完成判据 |
| --- | --- | --- |
| 0.1 固化现状 | 在 Linux 里把 ESP 上的 `EFI/UniXNU/` 整个目录备份到别处，含 `unixnu.toml`、两个 EFI 程序和 `Payloads/` | 备份可读，记下日期 |
| 0.2 打通死机取证 | 在 Linux 里跑一次 `sudo tools/fetch-xnu-log.sh` | 能解出内核日志；解不出就先修 `machine.env` 里的 `X1E_NVME_LOG_RING_LBA` |
| 0.3 重组启动菜单 | 现有条目原样保留并改名 `t14s-main`；按第 5.3 节新增条目 | 菜单里能选到各条目，`t14s-main` 启动如常 |
| 0.4 电源设置 | `sudo pmset -a sleep 0` | `pmset -g custom` 里 sleep 为 0，避免开睡眠后空闲一分钟就睡 |
| 0.5 确认自定义开关 | 在你的内核源码里查 6 个自定义开关的含义 | 列出哪些必须保留 |

第 0.4 步要在阶段 1 的睡眠测试**之前**做：现在 `sleep` 是 1 分钟，只是因为内核禁止睡眠才没生效。

### 阶段 1：不改代码

**1.1 Type-C 外接显示**

| 项 | 内容 |
| --- | --- |
| 依据 | 两个口的 PS8830 型号、总线、地址、复位脚、PHY、DP 控制器全部与 Yoga 的前两个口一致 |
| 操作 | 启动 `t14s-dp` 条目。显示器接**靠近屏幕**的那个口（端口表第 0 项，上游只在它上面做过实机验证） |
| 验证 | `sysctl -n debug.x1e_typec_status` 里 `en=1`；`debug.x1e_dp0_status` 不再是 `unprobed`；`debug.x1e_dp0_port` 非零；屏幕出图 |
| 风险 | 接线一致，风险低。`x1e-boot-wdog=300` 会在桌面 5 分钟不健康时自动重启，`x1e-display-ready` 确认正常后解除 |
| 回滚 | 开机选回 `t14s-main` |

第二个口（靠用户）接线同样一致，大概率可用，但在第一个口成功之前不要同时试。HDMI 不在此列。

**1.2 睡眠与合盖**

| 项 | 内容 |
| --- | --- |
| 依据 | 睡眠驱动用的引脚（合盖 GPIO 92、键盘中断 GPIO 67、触控板中断 GPIO 3）与 T14s 一致；开关可运行时写，不需要重启 |
| 操作 | 先按"定时唤醒"流程做运行时测试，通过后再用 `t14s-sleep` 条目 |
| 验证 | `sysctl machdep.x1e_sleep`：`count` 增加，`last_reason` 为 `timer` 或 `lid` |
| 风险 | 上游标为"待验证"。睡眠期间有看门狗，内核在睡眠循环里停止响应时最迟约 90 秒硬重置；T14s 上没人验证过 |
| 回滚 | **只能重启。** 第一次尝试睡眠后内核会永久清除"禁止睡眠"标志，再写 0 回不到现状 |

运行时测试流程：

```sh
caffeinate -i &                                # 防止空闲睡眠，只由你触发
sysctl -w debug.x1e_sleep_max=20               # 20 秒后定时唤醒
sysctl -w debug.x1e_sleep_enable=1             # 开启；合盖上报同时生效
# 苹果菜单 → 睡眠。预期 20 秒后自动醒来
sysctl machdep.x1e_sleep                       # 查看结果
```

唤醒后即使成功，Wi-Fi、显卡也可能需要重启才完全恢复。

**1.3 蓝牙**

| 项 | 内容 |
| --- | --- |
| 依据 | 内核侧已完成固件下载和芯片初始化（版本 `BTFW.HAMILTON.2.0`）；缺的只是用户态的传输守护进程 |
| 操作 | 把 `/Library/LaunchDaemons/org.x1e.bluetool.plist.disabled` 改回 `.plist`，`sudo launchctl bootstrap system` 加载 |
| 验证 | `sysctl -b debug.x1e_bt_stats` 里 tty 的 `open=1`，`h4:` 的 `tx_cmd` 大于 0；系统设置里蓝牙可开启并发现设备 |
| 风险 | **按高风险对待。** 该守护进程在 12 月 16 日 16:36 被禁用；日志脚本注释记录过一次登录后约 18 秒的死机，启动参数里还有专门针对 `bluetoothd` 的采样。死机是否由蓝牙引起、当初为何禁用，需要你确认 |
| 回滚 | `sudo launchctl bootout system/org.x1e.bluetool`，再把 plist 改回 `.disabled` |

建议顺序：先完成阶段 0.2，确认死机后能取到内核日志，再启用；启用前保存所有工作。`sample-name=WindowServer,bluetoothd sample-period=60` 这两个诊断参数就是为这个问题加的，排查期间应保留在专用条目里。

**1.4 DSP 只读探测（为音频做准备）**

`sysctl -w debug.x1e_adsp_pas=1` 是上游标注的只读探测加 PAS 查询，不需要 root。结果看 `sysctl -n debug.x1e_adsp_pas_status`。写 2 才会真正加载 DSP 固件，那一步留到阶段 3。

### 阶段 2：小改动（每步独立编译、独立验证）

| 步骤 | 改动位置 | 内容 | 完成判据 |
| --- | --- | --- | --- |
| 2.1 电池容量单位 | `X1EBattery.h` | 把发布到 `AppleSmartBattery` 的容量换算成 mWh | 系统显示的最大容量约 98%，不再提示"建议维修" |
| 2.2 幽灵 USB 口 | `X1EUsbXhci.cpp` 的 `kControllers[]` | 去掉 `0x0A000000` 一项，或关闭其超速端口 | 总线 1 消失，链路失败计数不再增长；两个 Type-C 口与 USB-A 不受影响 |
| 2.3 `usb_2` 的去向 | 同上 | 先在 Linux 里查清 `usb@a200000` 上挂的设备 | 明确是否需要支持 |
| 2.4 设备树身份 | `build_x1e_adt.py` | 根节点 `compatible` 增加 `lenovo,thinkpad-t14s` | 仅为后续按机型分支做准备 |
| 2.5 板级配置表 | 新增 | 把 5 处差异收进一张按机型选择的常量表，取代分散的写死值 | Yoga 与 T14s 各自的常量互不影响 |

第 2.5 步是让后续改动能持续与上游合并的关键：不做的话，每次上游更新都要重新套补丁。

### 阶段 3：音频移植

T14s 与 Yoga 的编解码器同族（WCD9385 加 WSA8845），SoC 级地址相同，差异在拓扑：

| 项 | Yoga（驱动现状） | T14s |
| --- | --- | --- |
| 扬声器 | 4 个，分布在 SoundWire 0 和 3 | 2 个，只在 SoundWire 0，复位脚相同 |
| 耳机 | 无 | 有，走 WCD9385 |
| 麦克风 | 数字麦克风 | 模拟麦克风一路加数字麦克风两路 |
| 拓扑文件 | `X1E80100-LENOVO-Yoga-Slim7x-tplg.bin` | 本机自己的拓扑文件，子图编号不同 |

驱动的子图编号和端口映射是从 Yoga 的拓扑文件里读出来的，所以这一阶段必须拿到 T14s 的拓扑文件。

| 步骤 | 操作 | 完成判据 |
| --- | --- | --- |
| 3.1 确认固件来源 | 在 Linux 里对 `/lib/firmware/qcom/x1e80100/LENOVO/` 下本机型号目录算 MD5，与附录 B 对比 | 明确已装固件是 T14s 的还是 Yoga 的 |
| 3.2 补齐 DSP 文件系统 | 从本机的 Linux 发行版拷贝 `LENOVO/<型号>/sensors`、`dsp`、`generic` 目录，`/usr/local/lib/dsp`，`/etc/sensors/config`。这六项目前全部缺失 | 路径存在，文件齐全 |
| 3.3 启动 DSP | `x1e-adsp-pas=2` 或运行时写 2 | `debug.x1e_adsp_pas_status` 显示 `run=1`、stage 到 12；电池与充电仍正常 |
| 3.4 改音频引擎 | `X1EAudioEngine.h`：去掉 WSA2 相关逻辑，改为单总线两个扬声器；增加耳机输出通路；核对话筒偏置和复位脚 | 扬声器出声，耳机切换正常 |
| 3.5 改 HAL 插件 | `native-audio/hal/`：去掉写死的 Yoga 名称 | `system_profiler SPAudioDataType` 列出设备 |
| 3.6 回归 | 上游的 `tools/perf-suite/audio_route_check.py` | 通过 |

### 阶段 4：HDMI

Yoga 没有 HDMI，上游完全没有这段代码。T14s 的 HDMI 走第三组 PHY 的 DP 模式，再经一颗 Realtek RTD2171 桥。需要：在 `X1ETypecDp.h` 的端口表里增加第四项（PHY `0xFDF000`、对应的 DP 控制器）；实现桥的初始化；处理 GPIO 126 的热插拔。工作量与外接显示的原始移植相当，建议排在音频之后。

### 阶段 5：传感器类

| 设备 | 前提 | 说明 |
| --- | --- | --- |
| 光线传感器 | 完成阶段 3.2；`x1e-qrtr-probe=1` | 走 DSP 的传感器框架，T14s 的传感器配置文件到位后，把 `X1EAmbientLight` 的固定值换成真实读数 |
| 摄像头 | 从 Linux 取 ACPI 表，确认传感器型号 | 上游只支持 Yoga 的 OV02C10，型号不同就要重新做寄存器序列，工作量最大 |
| 指纹 | 同上 | macOS 的 Touch ID 依赖安全隔区，第三方指纹没有现成通路，不建议投入 |
| NPU | `x1e-cdsp` 开关、CDSP 固件与 DSP 模块 | 固件 `qccdsp8380.mbn` 已在机器上；上游在 Yoga 上也标为"调试中" |

### 阶段 6：维护

- 上游更新很频繁，每次合并前先在 `t14s-main` 上跑一遍本报告第 4 节的状态检查。
- 板级配置表（步骤 2.5）完成后，把 T14s 的条目和两处设备树改动整理成补丁提给上游，降低后续维护成本。

---

## 7. 风险与回滚

| 风险 | 触发条件 | 后果 | 对策 |
| --- | --- | --- | --- |
| 启动失败 | 新条目参数有误 | 进不了系统 | 菜单选回 `t14s-main`。实验启动走一次性的 `BootNext`，重启后会自动回到原系统 |
| 睡眠卡死 | 阶段 1.2 | 需要硬重置 | 睡眠循环内有看门狗；先做定时唤醒测试；保存工作 |
| 蓝牙死机 | 阶段 1.3 | 需要硬重置 | 先打通内核日志环取回；用专用条目，带采样参数 |
| 睡眠开关关不回去 | 运行时开启后写 0 | 空闲睡眠走未验证路径 | 重启 |
| 误写其他分区 | 任何时候 | 数据丢失 | NVMe 驱动有写入白名单，只允许写 macOS 与 iSC 分区；不要改 `machine.env` 里的区间 |
| DSP 加载影响电池 | 阶段 3.3 | 电量与充电信息消失 | 驱动有 GLINK 暂停与恢复的回调；异常就重启 |
| 时钟错乱 | 每次开机 | 开机阶段的日志时间戳无效 | 联网后自动校正；分析日志时注意 |

---

## 附录 A：诊断命令速查

| 目的 | 命令 |
| --- | --- |
| 设备树全量 | `ioreg -p IODeviceTree -w0 -l` |
| 已加载的原生 kext | `kmutil showloaded --list-only` |
| 所有驱动自诊断开关 | `sysctl -a \| grep '^debug\.x1e_'` |
| 合盖读数 | `sysctl -n debug.x1e_lid_open` |
| 睡眠状态 | `sysctl machdep.x1e_sleep` |
| 蓝牙内核侧 | `sysctl -b debug.x1e_bt_stats` |
| 音频与 DSP | `sysctl -n debug.x1e_audio_status debug.x1e_adsp_pas_status debug.x1e_fastrpc_status` |
| 外接显示 | `sysctl -n debug.x1e_typec_status debug.x1e_dp0_status debug.x1e_dp0_port` |
| 温度 | `sysctl -n debug.x1e_tsens`（上限 95°C，`thr=1` 表示正在温控） |
| 系统日志 | `/usr/bin/log show ...`，必须写绝对路径，zsh 的内建 `log` 会吞掉输出 |
| 内核日志环 | 在 Linux 里：`sudo tools/fetch-xnu-log.sh` |

## 附录 B：已安装固件的校验和

用于在 Linux 里确认这些文件来自哪台机器。

| 文件 | 大小（字节） | MD5 |
| --- | --- | --- |
| `qcadsp8380.mbn` | 22043064 | `02d0d01c64d884cfce23c467ed002f52` |
| `qcav1e8380.mbn` | 4607848 | `811f65e02d6be6dc54eb1e1099767397` |
| `qccdsp8380.mbn` | 3072424 | `ad1fe9ab127d050798e2947a878496e1` |
| `qcdxkmsuc8380.mbn` | 12088 | `1686923fb8fb22592337b68e98a0afc3` |
| `qcvss8380.mbn` | 2314856 | `1aae0831e9f9e912d5b4e503c7c55b4f` |
| `adsp_dtbs.elf` | 73528 | `e5a2ebe1be20ddad373aa5f2b1cda72a` |
| `cdsp_dtbs.elf` | 40760 | `3feaa780395de7aa78e57d97a2d2aa23` |

## 附录 C：需要从你的 Linux 里补充的信息

在用原厂固件直接引导的 Linux 里执行，把文本输出贴回来即可：

```sh
ls -la /lib/firmware/qcom/x1e80100/LENOVO/ && md5sum /lib/firmware/qcom/x1e80100/LENOVO/*/*
ls /sys/bus/usb/devices/*/idVendor 2>/dev/null; for d in /sys/bus/usb/devices/*; do [ -f "$d/idVendor" ] && echo "$d $(cat $d/idVendor):$(cat $d/idProduct) $(cat $d/product 2>/dev/null)"; done
sudo cp -r /sys/firmware/acpi/tables /tmp/acpi && ls -la /tmp/acpi
sudo dmesg | grep -iE "camera|csi|imx|ov[0-9]|als|ambient|fingerprint|goodix|fan"
cat /proc/device-tree/model 2>/dev/null
```

第 2 条用来查清 `usb@a200000` 上挂的是什么，第 3 条是摄像头、光线传感器、指纹接线的唯一来源。
