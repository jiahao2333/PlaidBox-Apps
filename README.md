<div align="center">

# PlaidBox-Apps

**PlaidBox 官方与极客社区车机应用套件源码仓库**

*纯 Chromium WebApp + L4 伴生守护进程 · 零系统根分区修改 · 跨 AMD Ryzen (INFOZ) & Intel Atom (MCU2)*

[![Platform](https://img.shields.io/badge/Platform-Tesla%20INFOZ%20%2F%20MCU2-0f172a?style=flat-square&logo=tesla&logoColor=white)](https://github.com/jiahao2333/PlaidBox)
[![Architecture](https://img.shields.io/badge/Patch-100%25%20Zero%20Rootfs%20Patch-10b981?style=flat-square)](https://github.com/jiahao2333/PlaidBox)
[![ABI](https://img.shields.io/badge/ABI-GLIBC%20%E2%89%A4%202.34%20%7C%20Static%20musl%20%7C%20Zero%20AVX2-3b82f6?style=flat-square)](.github/workflows/ci.yml)
[![License](https://img.shields.io/badge/License-AGPL--3.0-dc2626?style=flat-square)](LICENSE)

[PlaidBox 商店主仓库](https://github.com/jiahao2333/PlaidBox) · [应用列表](#-应用全景矩阵) · [工具箱自定义工坊指南](docs/TOOLBOX_CUSTOM_STUDIO_GUIDE_CN.md) · [构建与打包](#-构建与离线签名打包) · [贡献与实车测试规范](CONTRIBUTING.md)

</div>

---

> [!IMPORTANT]
> ### 合规前提：Tesla Root Access Program 授权声明
>
> 本仓库中的所有应用均基于 [PlaidBox](https://github.com/jiahao2333/PlaidBox) 零补丁纯内存挂载运行时开发，**仅面向已通过特斯拉官方 Tesla Root Access Program 合法申请并获得本车专属授权访问证书（Researcher / Developer Root Access Certificate）的车主与安全研究人员**。
>
> - 本仓库**不包含、不提供、也不讨论**任何车机越狱漏洞（Jailbreak / Exploit）、权限提升、`dm-verity` / `XPin` 绕过或硬件破解方案。
> - **安全红线**：严禁修改只读根分区 `/`、严禁干扰驾驶/制动/转向/动力网关控制域；所有应用卸载或重启车机后均应 100% 恢复原厂状态。
> - **强制实车验证**：向本仓库提交的任何 PR **必须经过真实车辆硬件测试**（详见 [CONTRIBUTING.md](CONTRIBUTING.md)）。

---

## 📦 应用全景矩阵

本仓库独立维护 PlaidBox 生态下的 **6 款实战级车机应用与原生伴生守护进程**，与商店客户端/SDK 主仓库 [jiahao2333/PlaidBox](https://github.com/jiahao2333/PlaidBox) 完全解耦：

| 应用 ID | 应用名称 | 权限等级 | 挂载形态 (`surfaces`) | 伴生引擎 / 运行时 | 核心能力简介 |
| :--- | :--- | :---: | :--- | :--- | :--- |
| **`tesla.toolbox`** | **特斯拉工程工具箱** | `L4` | Dock + 顶栏 + 开关 | 纯 Bash + 独立 `sshd` + 纯 C11 `toolbox-paird` | **模块化「自定义工坊」**（多按钮/内嵌参数/可选自动维持/顶栏子开关/手机扫码与链接及 U 盘导入 `.tbpack.json`）、**全域无限制 DataValue 跨总线读写**、OTA 三层拦截清包、车主独立 SSH、工程与工厂模式安全护栏 |
| **`carplay.native`** | **PlaidBox 原生 CarPlay** | `L4` | Dock + 顶栏 + 开关 | 静态 Rust `carplay-d` (`x86_64-musl`) | 纯软件离线 MFi 零盒子 Apple CarPlay：支持有线 USB（`nusb`）+ 车机自建 `ve-cp0` 5GHz/2.4GHz 并发热点 + 原车蓝牙零外设无线 CarPlay、H.264/AAC-LC 实时解码与滚轮切歌 |
| **`zerotier.one`** | **ZeroTier 车载异地组网** | `L4` | Dock + 顶栏 + 开关 | 官方原生 `zerotier-one` + `/dev/net/tun` | 100% 纯原生内置引擎异地虚拟局域网，支持触屏 16 进制键盘换网、S3 休眠唤醒自动续连、顶栏无边框实时 IP 胶囊 |
| **`tailscale.vpn`** | **Tailscale / Headscale 组网** | `L4` | Dock + 顶栏 + 开关 | 静态 Go `tailscaled` (`GOAMD64=v1`) | 单二进制 Multicall 静态引擎，支持车屏扫码登录、AuthKey、自建 Headscale、Tailscale SSH 与顶栏胶囊状态监控 |
| **`root.cockpit`** | **Root Cockpit 文件与终端台** | `L4` | Dock + 开关 | 纯 C11 `cockpit-d` (`GLIBC≤2.34`) | 四区三态车载触屏文件管理器 + 基于 `/dev/ptmx` 的持久真终端工作台，支持 U 盘 `/media` & `/mnt/usb` 与 `/opt/games` 管理 |
| **`sys.hud`** | **顶栏算力与网速微胶囊** | `L4` | 顶栏 *(免刷新热装)* | 纯 Bash 轻量采集 | 零底栏图标污染，`<0.5s` 免重启 `QtCar` 秒装，实时显示车机 CPU 负载、APU 温度与实时下行网速，支持点击切换视觉样式 |

---

### 可选社区应用

[Moonlight 2.5.2](src/moonlight/README.md)（`moonlight.stream`，L4，Dock）可在驻车时串流自己的 Sunshine 主机。面向 INFOZ 横屏，支持中英文、原生视频显示以及浏览器解码。默认打包列表保持不变。

---

## 🗂️ 目录结构

```text
PlaidBox-Apps/
├── apps/                        # 默认应用与可选社区应用的 tpkg 源码
│   ├── tesla.toolbox/           #   特斯拉工程工具箱 (L4)
│   ├── carplay.native/          #   纯软件原生 CarPlay (L4)
│   ├── zerotier.one/            #   ZeroTier 车载异地组网 (L4)
│   ├── tailscale.vpn/           #   Tailscale / Headscale 异地组网 (L4)
│   ├── moonlight.stream/        #   驻车游戏串流（L4，可选）
│   ├── root.cockpit/            #   Root Cockpit 文件管理器与真终端 (L4)
│   └── sys.hud/                 #   顶栏算力与网速微胶囊 (L4 无头插件)
├── docs/
│   └── TOOLBOX_CUSTOM_STUDIO_GUIDE_CN.md  # 工具箱「自定义工坊」与 .tbpack.json 功能包完全指南
├── src/
│   ├── moonlight/               # Moonlight 原生核心、伴生服务和测试
│   ├── cockpit_daemon.c         # root.cockpit 纯 C11 伴生守护源码
│   ├── toolbox_paird.c          # tesla.toolbox 手机扫码工作台纯 C11 临时配对守护源码
│   └── carplay-d/               # carplay.native 纯 Rust 静态 musl 引擎源码
├── scripts/
│   ├── build_cockpit_bin.sh     # 编译并审计 cockpit-d (GLIBC<=2.34, Zero-AVX2)
│   ├── build_toolbox_bin.sh     # 编译并审计 toolbox-paird (GLIBC<=2.34, Zero-AVX2)
│   ├── build_tailscale_bin.sh   # 交叉编译静态 Go multicall tailscaled (GOAMD64=v1)
│   ├── build_moonlight_bin.sh   # 构建可选的 moonlight-core 与 moonlightd
│   ├── build_carplay_bin.sh     # 编译静态 Rust musl carplay-d 并执行有线/无线回路自检
│   └── pack_all.sh              # 一键签名打包全部 6 款应用并可选构建静态软件源
├── sdk/
│   └── tesla_app_sdk.py         # 零外部依赖打包 / ECDSA P-256 签名 / 静态建源工具
├── CONTRIBUTING.md              # 贡献指南与强制实车测试规范
└── .github/workflows/ci.yml     # 零私钥审计、语法检查、多语言二进制构建与打包 CI
```

---

## 🛠️ 构建与离线签名打包

### 1. 编译各应用所需的伴生二进制

> 所有二进制均严格面向 **Linux `x86_64` 通用指令集（零 AVX2）**，确保同时兼容 AMD Ryzen (`infoz`) 与 Intel Atom (`ice`) 车机：

```bash
# 1) 编译 root.cockpit 与 tesla.toolbox 伴生 C11 守护进程（建议 Ubuntu 22.04 / glibc <= 2.34 环境）
bash scripts/build_cockpit_bin.sh
bash scripts/build_toolbox_bin.sh

# 2) 编译 tailscale.vpn 静态 Go Multicall 引擎（当前锁定 Tailscale v1.106.7，需要 Go 1.27.4+）
bash scripts/build_tailscale_bin.sh

# 3) 编译 carplay.native 静态 Rust musl 引擎（Linux x86_64 + musl-tools，或 macOS 下使用 tesla-builder Docker）
bash scripts/build_carplay_bin.sh

# 4) 下载官方 zerotier-one 1.16.2 amd64 二进制至 apps/zerotier.one/bin/zerotier-one
TMP=$(mktemp -d)
curl -fsSL "https://download.zerotier.com/debian/bookworm/pool/main/z/zerotier-one/zerotier-one_1.16.2_amd64.deb" -o "$TMP/zt.deb"
dpkg-deb -x "$TMP/zt.deb" "$TMP/root"
install -D -m 755 "$TMP/root/usr/sbin/zerotier-one" apps/zerotier.one/bin/zerotier-one
rm -rf "$TMP"
```

### 2. 一键打包为 `.tpkg.tar.gz` 并生成静态第三方源

```bash
# 生成离线签名密钥（切勿提交 .key 私钥到仓库！）
python3 sdk/tesla_app_sdk.py keygen -o ~/plaidbox-keys --name myapps

# 仅打包 6 款应用（输出至 dist/pkgs/*.tpkg.tar.gz）
SIGN_KEY=~/plaidbox-keys/myapps.key bash scripts/pack_all.sh dist

# 打包并一键生成可静态托管的 TeslaRepoIndex v2 软件源（输出至 dist/repo/）
SIGN_KEY=~/plaidbox-keys/myapps.key \
REPO_BASE_URL="https://your-org.github.io/plaidbox-apps-repo" \
bash scripts/pack_all.sh dist
```

详细的开发、自定义功能包编写与第三方源托管教程：
- **[特斯拉工程工具箱 · 自定义工坊与 `.tbpack.json` 完全指南](docs/TOOLBOX_CUSTOM_STUDIO_GUIDE_CN.md)**（零代码 / Shell / DataValue 卡片开发与手机扫码分享）
- [PlaidBox 车机软件开发完全指南](https://github.com/jiahao2333/PlaidBox/blob/main/docs/APP_DEVELOPMENT_GUIDE_CN.md)
- [5 分钟快速新建与托管第三方签名软件源](https://github.com/jiahao2333/PlaidBox/blob/main/docs/THIRD_PARTY_REPO_QUICKSTART_CN.md)

---

## 🤝 参与贡献

欢迎提交新功能、Bug 修复或更多优质车机应用！提交 PR 前请务必阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 并完整填写 PR 模板中的**实车测试报告**与 **Tesla Root Access Program 合规声明**。

---

## 📄 开源协议（GNU AGPL-3.0 强传染协议）

本仓库全部应用前端、后端脚本及伴生守护进程源码（含 `carplay-d`、`cockpit-d`、`tesla.toolbox`、`zerotier.one`、`tailscale.vpn`、`sys.hud` 等）均采用 **[GNU Affero General Public License v3.0 (AGPL-3.0)](LICENSE)** 强传染性开源协议。

任何基于本仓库代码进行修改、二次打包分发（含商业盒子/收费刷机包）或网络服务部署的衍生版本，**必须同样采用 AGPL-3.0 完整公开全部源代码**。
