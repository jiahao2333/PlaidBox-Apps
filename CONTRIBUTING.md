# PlaidBox-Apps 贡献与实车测试规范

感谢你为 **PlaidBox-Apps** 贡献代码或新应用！车机运行环境直接关系到车辆稳定性与座舱交互体验，所有 Pull Request（PR）均需严格遵守以下合规红线、工程规范与**强制实车测试要求**。

---

## 1. 合规红线（Tesla Root Access Program 前置声明）

1. **官方合法授权前提**：所有贡献者必须确保自己**已通过特斯拉官方 Tesla Root Access Program 获得对应测试车辆的合法授权证书**，且仅在自有授权车辆或离线研发台架上进行开发与验证。
2. **严禁越狱与绕过内容**：本仓库**坚决拒绝**任何涉及越狱漏洞（Jailbreak / Exploit）、权限提升、`dm-verity` / `XPin` / AppArmor 绕过、或修改只读根分区 `/` 的代码、文档与 Issue。
3. **严禁触碰行车安全控制域**：禁止任何向 CAN 动力/制动/转向/Autopilot 域发送控制帧、屏蔽安全告警或绕过 P 档 UI 刷新安全联锁的改动。
4. **严禁泄露敏感数据**：严禁提交任何 `.key` 私钥、车辆 VIN、Wi-Fi/热点密码、ZeroTier/Tailscale AuthKey、个人服务器凭据或本机绝对路径（如 `/Users/...`）。

---

## 2. 强制实车硬件测试要求（Mandatory Real-Vehicle Testing）

> [!CAUTION]
> **未经真实车辆硬件实机验证的功能修改、新应用或二进制变更 PR 将不会被合并。**
> 仅在桌面浏览器、Docker 或 QEMU 中通过预览不足以证明车机兼容性（实车存在 AppArmor `usr.bin.jq` 限制、`/opt/games/usr` `noexec`/`nosymfollow`、`XPin` 继承、S3 休眠恢复与真实 USB/Wi-Fi/蓝牙驱动差异）。

提交 PR 时，**必须**在 PR 描述中完整填写以下实车测试清单：

1. **实车硬件与固件环境**：车型（Model 3 / Y / S / X / Cybertruck）、MCU 平台（`INFOZ` AMD Ryzen / `ICE` Intel Atom）、精确固件版本号（例如 `2025.45.32.1` 或 `2026.26.200.11`）、PlaidBox 商店版本号。
2. **安装与运行态验证**：
   - 使用 `tesla_app_sdk.py pack` 打包无告警，在实车商店或 LAN Drop 中完成安装并正常启动。
   - 若包含 `statusbar` 或 `switch` 形态，验证顶栏微胶囊无遮挡、无溢出，快捷开关可正常切换且重启后状态持久化。
3. **S3 休眠唤醒与硬重启验证**：
   - 验证车辆锁车休眠（S3）唤醒后后台伴生服务与前端连接可自动恢复。
   - 验证双滚轮硬重启后重新激活商店，已装应用与用户配置完整保留。
4. **零残留可逆卸载验证**：
   - 在商店中卸载应用后，验证伴生进程已彻底退出、顶栏胶囊/开关已清除、`/run/appstore` 无僵尸锁句柄。

---

## 3. 车机工程技术规范（合入前自查）

- **锁文件句柄隔离（防死锁铁律）**：所有 `backend/helper.sh` 顶部必须包含：
  ```bash
  exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true
  ```
  且拉起任何后台常驻守护进程时必须关闭标准输入并重定向输出（`</dev/null >/var/log/... 2>&1`），严禁继承商店的 `/run/appstore/state.lock` 或 `job-worker.lock`。
- **Tesla AppArmor `usr.bin.jq` 纯管道规范**：实车禁止 `/usr/bin/jq` 直接 `open()` 磁盘文件；必须使用 `/bin/cat file | /usr/bin/jq ...` 或纯管道 `jq()` 包装函数。
- **分区与存储规范**：
  - `/opt/games/usr` 带 `noexec,nosymfollow` 标志：包内**禁止任何符号链接**；二进制需先拷贝至 `/run/appstore/...` 后再 `chmod 755` 执行。
  - 用户持久化配置只能写入 `/opt/games/var/WebApp.<app_id>` 或 `/opt/games/var/Plugin.<app_id>`。
- **二进制 ABI 基线**：
  - C/C++：`-march=x86-64 -mtune=generic -fcf-protection=none`，审计确认最高符号 **`<= GLIBC_2.34`** 且零 `AVX/AVX2` 指令。
  - Go：`CGO_ENABLED=0 GOOS=linux GOARCH=amd64 GOAMD64=v1`。
  - Rust：`x86_64-unknown-linux-musl` + `-C target-cpu=x86-64 -C target-feature=+crt-static`。
- **提交信息规范**：推荐使用 Conventional Commits（如 `feat(toolbox): ...`、`fix(carplay): ...`、`docs: ...`）。
