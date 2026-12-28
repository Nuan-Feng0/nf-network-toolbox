# NF网络工具箱模块

> 把手机常用的网络控制集中到一个 WebUI：WiFi、WLAN 热点、蓝牙与 USB 供网、无线 ADB 端口固定、运行状态与日志。

![version](https://img.shields.io/badge/version-v5.1-1a73e8)
![platform](https://img.shields.io/badge/platform-Magisk%20%7C%20KernelSU%20%7C%20APatch-2ea44f)
![module id](https://img.shields.io/badge/module%20id-wifi__tuner-6f42c1)
![author](https://img.shields.io/badge/author-Nuan__Feng-555555)

[在线交互预览](https://nuan-feng0.github.io/nf-network-toolbox/) · [功能特点](#功能特点) · [界面预览](#界面预览) · [安装](#安装) · [使用说明](#使用说明) · [注意事项](#注意事项)

## 简介

**NF网络工具箱模块**（模块 ID：`wifi_tuner`）是一个面向已 Root 安卓设备的 Magisk / KernelSU / APatch 模块。它把原本分散在系统设置、属性文件和命令行里的常用网络控制集中到一个页面里，适合需要经常开关网络、调热点、固定无线 ADB 端口或让设备保持联网的场景。

- **默认不干预系统**：所有档位默认都是「关闭 / 留空」，需要时再在页面里选择。
- **两种打开方式**：
  - KernelSU / APatch：直接使用模块自带的 **内核 WebUI**，不用启动网页服务。
  - Magisk：点击模块卡片的「操作」按钮，启动本地网页（`127.0.0.1` 随机端口，带一次性口令）。
- **低占用设计**：页面打开时每 2 秒刷新一次精简状态，非 WiFi 页每 15 秒补一次完整信息；页面关闭后，网页服务会在设定的空闲时间后自动回收。

## 功能特点

### WiFi

- **连接开关**：WiFi、移动数据的即时开关。
- **保持开启（真保持）**：WiFi / 移动数据被关闭或掉线后，自动重新打开。
- **开机自启**：WiFi、移动数据各自的「开机自启」开关（各页自启类统一排在最后）。
- **客户端省电调优**：放在 WiFi 控制卡片内（WiFi 开关上方），关闭 / 仅亮屏 / 始终三档位开关，减少手机省电导致 WiFi 打盹、视频卡顿；仅 WiFi 客户端生效。
- **无线 ADB 端口固定**：可填写 `1024~65535` 端口，留空表示不干预系统。保存后会写入 `service.adb.tcp.port` / `persist.adb.tcp.port` 并重启 `adbd`；支持一键「取消固定」还原默认。

### WLAN 热点

- **热点调优档位**（五档位开关）：
  - 关闭 / 均衡：5GHz / 80MHz / DTIM 2 / 上限 16
  - 低延迟：5GHz / 80MHz / DTIM 1 / 上限 8 / 关低速速率
  - 兼容 2.4G：2.4GHz / 20MHz / DTIM 1 / 上限 8
  - 自定义：点「自定义」弹出二级参数窗口，可单独调整频段、带宽、信道、DTIM、最大客户端数和低速速率；每项都有「系统默认（auto）」，不覆盖该项、由系统自动决定（例如带宽系统自动选 20/40/80MHz）。
- **写入配置**：只改配置文件，下次热点启动生效。
- **立即生效**：热重载 `hostapd`，已连接的客户端会断线重连一次。
- **还原原配置**：恢复系统原始热点配置。
- **热点启动时自动套用**：适合澎湃 / MIUI 等每次开热点都会重写配置的系统。
- **热点保持开启（真保持）** / **热点开机自启**：热点掉线或被手动关闭后自动重开；开机自动开热点。

### 其它连接

- **蓝牙开关**：等价于系统蓝牙总开关；关闭后蓝牙热点也会停止。
- **蓝牙热点（蓝牙共享网络）**：通过系统 Tethering 接口开关蓝牙 PAN；蓝牙未开时，开启蓝牙热点会自动先打开蓝牙。
- **已连接设备**：显示当前连接蓝牙热点的设备。
- **蓝牙热点保持开启（真保持）** / **蓝牙热点开机自启**。
- **USB 网络共享（RNDIS / NCM）**：通过系统 Tethering 接口开启或关闭 USB 供网，不修改系统默认 USB 配置。
- **USB 供网保持开启（真保持）** / **USB 供网开机自启**。
- 提供「打开系统热点设置」按钮，遇到机型限制时可跳到系统页面手动开启。

### 其它

「其它」页顶部是 4×4 功能入口，点击方块在下方切换对应面板（默认第一项「网络信息」）：

- **网络信息**：网络类型、本机 IP、WiFi MAC、网关、DNS、已接收流量。
- **网络优化 · 限制 B 站 PCDN**：屏蔽 B 站视频的 PCDN 节点，让它走普通 CDN。本机按 B 站 App 的 UID 拦 TCP 8082 / 8000（OUTPUT 链 `NF_BILI_PCDN`）；同一开关同时拦经本机热点 / USB / 蓝牙共享转发到这两个端口的下游流量（FORWARD 链 `NF_BILI_PCDN_FWD`，下游认不出 App，按端口拦）。`REJECT --reject-with tcp-reset` 让播放器立刻回退，不傻等超时；端口列表可在 `config.conf` 的 `bili_pcdn_ports` 修改，默认关闭。
- **网络测速**：
  - 公网测速：节点可选。默认「国内优选」自动探测并选当前下载最快的国内镜像（华为云 / 腾讯云 / 清华 TUNA，镜像只测下载与延迟 / 抖动）；也可手动选国内镜像，或选「Cloudflare 公共节点」测下载 + 上传 + 延迟 / 抖动（下载最多约 50MB，上传按下载速度自动选 2MB / 16MB 负载）。测速时实时显示当前速度，结果支持 Mbps / MB/s 切换，可随时停止。
  - 局域网测速：填对端 `IP:端口`（默认 5201），对端运行 `iperf3 -s`，测到局域网设备的下载/上传/延迟/抖动，实时显示速度。
  - 指定域名：填域名或完整 URL，测 DNS 解析、TCP 建连、TLS 握手、首包延迟和样本/文件下载速度（文件 URL 可测真实下载速度），实时显示下载速度。
- **运行状态**：模块版本、客户端档位、生效状态、本机 WiFi 状态、守护进程、热点配置与参数。
- **采集与回收参数**：轮询间隔、每 N 轮重下命令、网页空闲回收时间。
- **运行日志**：查看最近日志、手动刷新日志。
- **守护控制**：重启守护、检测命令、回收网页服务。

## 界面预览

按底部导航顺序排列（点击图片可查看大图）：

<table>
  <tr>
    <td align="center" width="25%">
      <a href="docs/images/01-wifi.jpg"><img src="docs/images/01-wifi.jpg" width="200" alt="WiFi 页"></a><br>
      <b>WiFi</b><br>
      <sub>连接开关、省电调优、无线 ADB 端口固定</sub>
    </td>
    <td align="center" width="25%">
      <a href="docs/images/02-hotspot.jpg"><img src="docs/images/02-hotspot.jpg" width="200" alt="WLAN 热点页"></a><br>
      <b>WLAN 热点</b><br>
      <sub>热点调优档位、自动套用、开机自启与保持</sub>
    </td>
    <td align="center" width="25%">
      <a href="docs/images/03-connections.jpg"><img src="docs/images/03-connections.jpg" width="200" alt="其它连接页"></a><br>
      <b>其它连接</b><br>
      <sub>蓝牙、蓝牙热点、USB 网络共享</sub>
    </td>
    <td align="center" width="25%">
      <a href="docs/images/04-other.jpg"><img src="docs/images/04-other.jpg" width="200" alt="其它页"></a><br>
      <b>其它</b><br>
      <sub>限制 B 站 PCDN、网络信息、运行状态、采集参数、运行日志</sub>
    </td>
  </tr>
</table>

**抽屉与运行模式**：左上角菜单打开，可查看设备与模块信息、设置、帮助、关于，以及当前控制通道和后台守护状态。

<p align="center">
  <a href="docs/images/05-drawer.jpg"><img src="docs/images/05-drawer.jpg" width="280" alt="抽屉与运行模式"></a>
</p>

## 在线交互预览

打开 GitHub Pages 静态演示页，可以直接点击开关、切换档位、查看日志，体验界面和交互：

**https://nuan-feng0.github.io/nf-network-toolbox/**

> 演示页使用模拟数据，所有操作只修改浏览器内存中的假状态，**不会连接或修改任何真实手机**。实际功能以安装模块后的页面为准。

## 安装

1. 从本仓库的 **Releases** 下载最新的模块 zip（当前版本对应 `NF网络工具箱-5.1.zip`）。
2. 在 Root 管理器中安装：
   - **Magisk**：模块 → 从本地安装 → 选择 zip → 重启设备。
   - **KernelSU / APatch**：模块 → 安装 → 选择 zip → 重启设备。
3. 重启后打开页面：
   - **KernelSU / APatch**：在模块卡片上打开 **WebUI**。
   - **Magisk**：点击模块卡片的 **操作** 按钮，会自动打开本地网页。
4. 按需打开各功能的开关或选择档位。

模块 ID 沿用 `wifi_tuner`，覆盖安装即可升级，原有配置会保留；数据目录为 `/data/adb/wifi_tuner`。

## 使用说明

- **先按需选择，默认不生效**：所有功能默认关闭或留空，不会主动修改系统。
- **WiFi 客户端省电调优**：在 WiFi 控制卡片内用三档位开关选择关闭 / 仅亮屏 / 始终；仅 WiFi 客户端生效，没连 WiFi 时自动跳过。
- **无线 ADB 端口固定**：保存后当前无线 ADB 连接会短暂断开，一般几秒内可自动重连，也可以用 `adb connect 手机IP:端口` 手动重连；重启后由守护自动恢复。输入框留空并保存即可取消固定。
- **热点调优**：「写入配置」不会影响当前连接，下次开热点才生效；「立即生效」会让所有热点客户端断线重连一次。澎湃 / MIUI 每次开热点会重写配置，想长期保持请打开「热点启动时自动套用」。
- **蓝牙热点**：需要另一台设备先通过蓝牙配对，再在对方蓝牙设置里选择「通过蓝牙共享网络」上网；第一次开启可能需要等待几秒钟。
- **USB 供网**：需要数据线连接电脑；部分机型插入 USB 后会自动开启共享，模块开关主要负责自身的自动恢复。
- **网页回收**：页面关闭后，网页服务会在设定的秒数后自动回收；需要再次操作时，从管理器重新打开页面即可。

## 注意事项

- 本模块需要 **Magisk / KernelSU / APatch** 等 Root 环境，未 Root 设备无法使用。
- 不同机型、系统版本和厂商定制（尤其是热点配置和蓝牙 / USB 共享）可能存在差异；如果系统拦截或超时，请使用页面里的系统设置入口或系统自带开关。
- 热点「立即生效」和无线 ADB 端口保存都有短暂断线风险，请勿在远程连接或关键任务期间操作。
- 修改前请确认自己了解各开关的作用；保持开启类开关会持续自动恢复对应连接。
- GitHub Pages 演示页仅用于展示界面和交互，数据全部为模拟值，不代表真实设备状态。

## 目录结构

```text
.
├─ module.prop                    # 模块信息（id=wifi_tuner，name=NF网络工具箱模块）
├─ customize.sh                   # 安装脚本
├─ service.sh / action.sh         # 开机服务、Magisk 操作入口
├─ ctl.sh / lib.sh / daemon.sh    # 控制命令、公共函数、常驻守护
├─ guard.sh / watchdog.sh         # 看护与守护进程
├─ stop.sh / uninstall.sh         # 停止与卸载脚本
├─ config.conf                    # 配置项
├─ bin/bthelper.dex               # 蓝牙辅助工具（预编译）
├─ toolsrc/com/nf/net/TetherCtl.java  # Tethering 方向 Java 源码
├─ webroot/
│  ├─ index.html                  # 模块真实 WebUI 页面
│  └─ cgi-bin/api                 # Magisk 浏览器 CGI 接口
├─ docs/
│  ├─ index.html                  # GitHub Pages 静态演示页（模拟数据）
│  └─ images/                     # README 界面截图
└─ README.md
```

`docs/` 仅用于 GitHub 展示和静态演示，不会进入模块 zip；`toolsrc/` 为编译 `bin/bthelper.dex` 的参考源码。

## 版本记录

- **v4.9**：其它页新增「限制 B 站 PCDN」开关（本机按 B 站 UID 拦 TCP 8082/8000，同时拦下游转发到这两个端口的流量，默认关闭）；各页开关顺序调整，开机自启类统一排最后。
- **v5.1**：网络测速改为异步任务并实时显示当前速度；新增 Mbps / MB/s 单位切换（本地记忆）；公网测速节点可自行选择，默认「国内优选」自动探测最快国内镜像（华为云 / 腾讯云 / 清华 TUNA），并保留 Cloudflare 节点支持上传测速；停止按钮立即结束后台测速。
- **v5.0**：底部首个页签改名「联网控制」，客户端省电调优三档并入 WiFi 控制卡片；热点调优改五档位开关，自定义参数改为二级弹窗并支持每项「系统默认」（auto）；其它页改 4×4 入口（网络信息 / 网络优化 / 网络测速），新增公网 / 局域网 / 指定域名真实测速。
- **v4.8**：修复 Magisk 使用 busybox `sh` 执行「操作」时二次打开网页拿到错误端口、前端打不开的问题；口令生成去掉 `tr` 报错；CGI 口令无效改为返回 403。
- **v4.7**：默认 USB=NCM 兼容，USB 共享判定增加 IPv4 路由校验。
- **v4.6**：守护 / 看护低占用优化，省电保持，开机自启加速，页面 2 秒精简刷新。

---

作者：Nuan_Feng · 模块 ID：`wifi_tuner` · 数据目录：`/data/adb/wifi_tuner`