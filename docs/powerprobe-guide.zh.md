# T14s 黑苹果发热检测说明（给 macOS 里的智能体）

目的：查清这台机器在 macOS 下发热大、风扇一直满转的原因。方法是只读采样：读驱动自己暴露的温度、CPU 频率、
内存总线、Wi-Fi 中断、电池和 CPU 占用，对比几种场景。全部命令不需要 sudo。

## 约束

- 只读。除了下面第 5、6 步明确列出的两个运行时开关，不改任何设置；这两个开关各自有还原命令，做完必须还原。
- 不开睡眠，不加载 `org.x1e.bluetool`，不改启动参数，不跑长时间的 `log show`。
- 整个过程控制在 20 分钟以内。
- 终端用 `bash` 跑脚本（不要用 zsh 直接跑）。系统自带的 `log` 要写绝对路径 `/usr/bin/log`，脚本里已经这样写了。

## 准备

1. 接上充电器，记下充电器铭牌上的功率（瓦）。
2. 退出所有应用（微信、浏览器等），只留终端。
3. 屏幕亮度固定在一个中间值（比如 50%），全程不再改。
4. 桌面上不要有任何在动的东西：没有视频、没有滚动的窗口、没有屏保。
5. 先静置 2 分钟，让温度稳定。
6. 把 `x1e-powerprobe.sh` 放到一个可写的目录（比如桌面），下面所有命令都在那个目录里执行。

## 采样步骤

每一步开始和结束时，记录一下风扇的声音（满速 / 中等 / 安静）。

| 步 | 场景 | 命令 | 期间做什么 |
| --- | --- | --- | --- |
| 1 | 空闲基线 | `bash x1e-powerprobe.sh idle 120` | 手完全不碰电脑 |
| 2 | 界面活动 | `bash x1e-powerprobe.sh mouse 90` | 命令一开始就持续画圈移动鼠标（触控板也行），直到结束 |
| 3 | 关掉 Wi-Fi | `bash x1e-powerprobe.sh wifioff 120` | 命令一开始就从菜单栏关掉 Wi-Fi，结束后再打开 |
| 4 | 重新联网 | `bash x1e-powerprobe.sh wifion 90` | Wi-Fi 已打开并连上，手不碰电脑 |

第 5、6 步会改运行时设置，各自可还原，放在最后做。哪一步让屏幕异常或机器不稳，立刻执行还原命令并跳过。

| 步 | 场景 | 操作 |
| --- | --- | --- |
| 5 | 换调频策略 | `sysctl -w debug.x1e_cpufreq_gov=1`，等 60 秒，`bash x1e-powerprobe.sh gov1 120`，然后 `sysctl -w debug.x1e_cpufreq_gov=3` 还原 |
| 6 | 降到 90 Hz | `sysctl -w debug.x1e_dpu_90hz=1`，等 60 秒，`bash x1e-powerprobe.sh hz90 120`，然后 `sysctl -w debug.x1e_dpu_90hz=0` 还原 |

如果第 5 步之后温度和空闲基线差别明显，把结果记下来；第 6 步同理。

## 结束时再采一次

```sh
sysctl -a 2>/dev/null | grep -E '^(debug|machdep|hw|kern)\.[a-z0-9_.]*x1e' > x1e-powerprobe-sysctl.txt
{ pmset -g batt; pmset -g adapter; pmset -g custom; } > x1e-powerprobe-power.txt 2>&1
system_profiler SPPowerDataType > x1e-powerprobe-power-profiler.txt 2>&1
```

## 带回 Linux 的文件

当前目录下所有 `x1e-powerprobe-*.txt`。

另外用文字记下这几项：

- 充电器功率（铭牌）。
- 亮度百分比。
- 每一步开始和结束时的风扇声音。
- 第 3 步关掉 Wi-Fi 之后，风扇有没有在两分钟内降下来。
- 采样的全过程中，桌面是不是真的完全静止。

## 关机前

先退出所有应用再点关机。这台机器上一次关机卡死，是关机时大量写盘触发了 NVMe 驱动的缺陷；先退出应用能减少写盘量。
