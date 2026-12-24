# 特斯拉工程工具箱 · 自定义工坊 (`Custom Studio`) 与 `.tbpack.json` 完全指南

> 适用版本：**`tesla.toolbox v1.2.0+`**（搭配 **`PlaidBox v2.9.7+`** 可启用「钉入车机顶栏快捷开关中心」子开关能力）

**自定义工坊（Custom Studio）** 是内置于「特斯拉工程工具箱」的模块化卡片与脚本工作台——你可以把它理解为**车载版的「iOS 捷径 + 油猴脚本 + 模块化控制台」**。

不需要从零编写完整的 `.tpkg` WebApp，也不需要每次重启后 SSH 手敲命令：只需一份轻量的 JSON（单个功能或整套多卡片合集 `.tbpack.json`），就能在车机大屏上渲染出带**动态状态徽章、内嵌输入框 / 多档位分段开关、多动作按钮、实时终端输出台、可选自动维持、顶栏快捷开关**的完整功能卡片，并通过链接或手机扫码一键分享给所有车友。

---

## 一、 什么时候用「自定义工坊」vs 独立 `.tpkg` 应用？

| 对比维度 | 🧩 自定义工坊 (`.tbpack.json`) | 📦 独立 `.tpkg` WebApp |
| :--- | :--- | :--- |
| **开发成本** | 1 分钟写 1 份 JSON，甚至在 DataValue 探针里**零代码 1 键生成** | 需要编写 HTML/JS、打包图标与 `tpkg.json` |
| **适合场景** | DataValue 开关 / 多档位切换、隐藏菜单解锁、`socat` / `tcpdump` / 转发等后台守护、快捷诊断脚本、车友小工具合集 | 复杂全屏交互界面（如 CarPlay、文件管理器、视频播放器、自定义地图） |
| **权限能力** | 满血宿主机 `UID 0 Root` + 全域无限制 DataValue 跨总线双通道读写 + `$TB_LIB` 后台进程托管 | 按 `L1–L4` 分级授权 |
| **分享分发** | 粘贴 GitHub Raw / Gist 链接（支持订阅一键更新）、手机扫码推送、微信群发 `.json`、U 盘互拷 | 托管静态软件源或 `.tpkg.tar.gz` 离线包 |

---

## 二、 4 种导入、编辑与分享方式

### 1. 📱 手机扫码工作台（最推荐，告别车屏打字）
在工具箱 `🧩 自定义工坊` 点击 **`📱 手机扫码导入/编辑`**：
- 工具箱会通过内置零依赖 C11 守护进程 `toolbox-paird` 临时开启 `180 秒` 局域网端口 `:49522`（带 128 位随机一次性令牌，动态放行 `wlan+ / zt+ / tailscale+` 防火墙，关闭或超时自动回收端口与规则）；
- 二维码下方会自动列出所有可用局域网网卡（自动过滤车内不可达的 `192.168.90.x`），支持一键切换手机热点 Wi-Fi / ZeroTier / Tailscale；
- 手机扫码打开的移动工作台支持 **3 大高频场景**：
  1. **手机 5G 自动代拉链接**：粘贴 GitHub Raw / Gist / Cloudflare 链接后，优先由手机浏览器用 5G 流量拉取 JSON（即使车机当前离线或连不上外网也能秒导入！），预览勾选其中 1 个或全部卡片推送给车机；
  2. **微信群 `.json` 选文件导入 / 手机端可视化搓卡片**：直接上传车友发来的 `.tbpack.json`，或者用手机键盘舒服地新建/修改卡片与脚本，保存后车屏自动实时刷新；
  3. **一键导出分享**：勾选车机上自己调好的卡片，一键下载 `.tbpack.json` 或复制 JSON 发微信车友群。

### 2. 🔗 车机直接输入链接 & 远程功能包订阅
- 点击 **`🔗 链接导入/订阅`**，输入任意 `http(s)://` JSON 链接（单卡或合集包均可）-> **解析预览** -> 自由勾选需要的卡片导入；
- 勾选 **`同时订阅该链接`** 后，卡片工坊顶部会显示订阅标签：当作者更新脚本适配新车机固件时，车主点一下 **`同步更新`** 即可一键拉取最新版脚本。

### 3. 💾 U 盘离线导入与整包备份
- 将 `.json` / `.tbpack.json` 放入手套箱 U 盘的 `/mnt/usb/PlaidBox_Toolbox/` 目录（同时兼容 `/media/.../PlaidBox_Toolbox/`）；
- 点击 **`💾 U 盘导入/备份`** 即可无网离线导入，或一键把当前车机所有自定义卡片整包备份到 U 盘。

### 4. 📡 从「DataValue 探针」零代码一键转卡片
- 切换到 **`📡 DataValue 探针`**（`v1.2.0` 已彻底解除 `GUI_*` 只读白名单限制，开放全部总线与 `FEATURE_* / VAPI_* / MEDIA_* / BMS_* / DAS_*` 等所有信号）；
- 搜索目标信号（或点击 **`✍️ 直接读写任意键`** 强查隐藏内部信号），点 **`改值`** 测试有效后，直接点该行右侧 **`➕ 转卡片`**，即可零代码生成预填好双通道读写脚本与状态回显的自定义卡片！

---

## 三、 `.tbpack.json` 完整数据协议规范

支持两种合法顶层结构（导入器自动识别）：
- **合集包格式（推荐，适合分享多个功能）**：`{ "schema": "plaidbox-tbpack/v1", "name": "功能包名称", "cards": [ { ... }, { ... } ] }`
- **单卡格式（极简，适合分享单个功能）**：直接是一个卡片对象 `{ "id": "...", "title": "...", "actions": [ ... ] }`

### 1. 卡片对象 (`card`) 字段一览

| 字段 | 类型 | 必填 | 说明 |
| :--- | :--- | :---: | :--- |
| `id` | `string` | 否 | 卡片唯一标识，规范为 `^[a-z0-9][a-z0-9_-]{0,29}$`（≤30 字符，确保拼接 `tesla.toolbox__<id>` 合法）；留空自动生成。同 `id` 再次导入会平滑覆盖更新。 |
| `title` | `string` | **是** | 卡片主标题（如 `停止模式与自动换挡`）。 |
| `group` | `string` | 否 | 分组标签（默认 `自定义功能`），工坊顶部自动按此生成分组筛选胶囊。 |
| `description` | `string` | 否 | 卡片简短说明文字。 |
| `require_park` | `boolean` | 否 | 默认 `false`。设为 `true` 时，挂出 P 档后卡片所有按钮与顶栏子开关自动加锁防误触。 |
| `status_cmd` | `string` | 否 | 实时状态探针 Shell 脚本（每次打开/刷新工坊并发执行，`timeout 2s`）。输出协议见下方。 |
| `show_persist` | `boolean` | 否 | 默认 `false`。**由卡片自行决定是否在卡片底部显示 `⚡ 自动维持` 开关**：单次动作卡（如重启桌面）建议保持 `false` 保持界面清爽；状态开关/隐藏特性/后台守护卡建议设为 `true`。 |
| `persist_enabled` | `boolean` | 否 | 默认 `false`。仅当 `show_persist: true` 时生效；开启后由工具箱后台守护在重启激活、S3 休眠唤醒、QtCar 重载、切挡及定时巡检时自动执行 `persist_cmd`。 |
| `persist_cmd` | `string` | 否 | 自动维持时执行的 Shell 命令（留空时自动回退使用 `switch_on_cmd` 或第一个按钮命令）。 |
| `pin_topbar_switch` | `boolean` | 否 | 默认 `false`。设为 `true` 时自动注册为车机原生顶栏「快捷开关中心」子开关（`tesla.toolbox__<id>`，需 PlaidBox `v2.9.7+`）。 |
| `switch_on_cmd` | `string` | 否 | 在顶栏开关中心点击「开启」时执行的命令（留空回退为 `actions[0].cmd`）。 |
| `switch_off_cmd` | `string` | 否 | 在顶栏开关中心点击「关闭」时执行的命令（留空回退为 `actions[1].cmd`）。 |
| `params` | `array` | 否 | 卡片内嵌参数控件数组（支持 `text` 文本框与 `select` 分段多档位，见下方）。 |
| `param_values` | `object` | 否 | 用户上次保存的内嵌参数值字典（点击执行或切换档位时自动持久化）。 |
| `actions` | `array` | **是** | 卡片动作按钮数组（1~4 个按钮）。 |

### 2. 状态探针 `status_cmd` 输出格式
`status_cmd` 第一行非空标准输出支持竖线三段式协议：
```text
<颜色>|<右上角徽章文字>|<卡片中部实时摘要>
```
- `<颜色>` 可选：`green`（绿，同时用于顶栏子开关判定为 **已开启**）、`blue`（蓝，顶栏子开关亦判定为 **已开启**）、`amber`（琥珀告警）、`red`（红错误）、`gray`（灰未开启）。
- 示例：`echo "green|运行中 PID 18070|目标 172.20.10.2:4445"`
- 若输出不含 `|`，则整行直接显示为摘要文本，退出码 `0` 显示绿点，非 `0` 显示灰点。

### 3. 内嵌参数控件 `params[]` 规范
每个参数执行时都会自动转为大写环境变量 **`$PARAM_<KEY>`** 注入到 `status_cmd`、`actions[].cmd`、`persist_cmd`、`on_change_cmd` 中（且自动持久化保存用户输入）：

1. **文本框 (`type: "text"`)** —— 适合 IP、端口、路径、自定义数值：
   ```json
   { "key": "IP", "label": "目标 IP", "type": "text", "default": "172.20.10.2", "placeholder": "输入电脑 IP" }
   ```
2. **分段多档位选择器 (`type: "select"`)** —— 适合 2~4 档模式切换，点选任意档位立刻触发 `on_change_cmd`：
   ```json
   {
     "key": "MODE",
     "label": "停止模式档位",
     "type": "select",
     "default": "Hold",
     "options": [
       { "value": "Creep", "label": "缓行" },
       { "value": "Hold", "label": "保持" },
       { "value": "Roll", "label": "转动" }
     ],
     "on_change_cmd": "tb_dv_set GUI_stoppingMode \"$PARAM_MODE\" && tb_popup \"停止模式已切换为 $PARAM_MODE\""
   }
   ```

### 4. 动作按钮 `actions[]` 规范
```json
{
  "id": "start",
  "label": "一键启动",
  "style": "primary",
  "confirm": "",
  "require_park": false,
  "cmd": "echo \"正在连接 $PARAM_IP:$PARAM_PORT\""
}
```
- `style`：`primary`（蓝色主按钮）、`default`（灰色副按钮）、`danger`（红色危险按钮）
- `confirm`：非空时点击先弹出确认提示，用户点确认才执行
- `require_park`：单按钮级 P 档安全锁（可与卡片级 `require_park` 独立配置）

---

## 四、 内置 `$TB_LIB` 运行时函数库与环境变量速查

所有自定义脚本均以**宿主机 `UID 0 Root`** 身份运行，自动关闭继承锁 FD、自动放松 XPin 拦截，并在执行前自动 `source $TB_LIB`，可直接调用以下环境变量与内置函数：

### 预置环境变量
- `$PARAM_<KEY>`：卡片所有内嵌参数值（键名自动转大写，如 `IP` -> `$PARAM_IP`）
- `$TB_CARD_ID`：当前卡片 ID
- `$TB_GEAR`：当前车辆档位（`P` / `R` / `N` / `D`）
- `$TB_DATA_DIR`：持久化数据目录（`/opt/games/var/WebApp.tesla.toolbox/custom_data`，重启不丢）
- `$TB_RUN_DIR`：临时运行目录（`/run/appstore/toolbox-custom`，重启自动清空）
- `$TB_BG_DIR`：托管后台进程 PID 与日志目录（`/run/appstore/toolbox-custom/bg`）

> [!TIP]
> **实车 `noexec` 分区提示**：特斯拉实车的 `/opt/games/usr` 与 `/opt/games/var`（含 `$TB_DATA_DIR`）均挂载了 `noexec` 标志。如果你的自定义卡片需要执行第三方 ELF 可执行程序，请先将其拷贝到内存盘 `$TB_RUN_DIR`（`/run/appstore/toolbox-custom`，具备可执行权限）并 `chmod 755` 后再运行（纯 Shell 命令/内置工具不受影响）。

### 预置核心函数
| 函数调用 | 作用说明 |
| :--- | :--- |
| **`tb_dv_get <key> [service]`** | 读取任意车辆 DataValue。省略 `service` 时自动依次探测 `CenterDisplay`、`VehicleService`、`CarServer`、`Media`、`Navigation`、`Connectivity` 与 `/usr/local/bin/lv`。 |
| **`tb_dv_set <key> <val> [service]`** | **双通道自由写入任意车辆 DataValue**：同时执行 `/usr/local/bin/sdv <key> <val>` 全局广播 + `/usr/local/bin/set-local-dv <svc> <key> <val>` 服务本地镜像写入；`service` 省略时按前缀智能路由（`GUI_*`/`FEATURE_*` -> `CenterDisplay`，`VAPI_*` -> `VehicleService`+`CenterDisplay`，`MEDIA_*` -> `CenterDisplay`+`Media` 等）。 |
| **`tb_popup <msg> [hex_color]`** | 发送特斯拉原厂中控屏左下角原生 D-Bus 提示弹窗（自动兼容 2025/2026 固件 2 参/3 参签名；默认颜色 `#34d399`）。 |
| **`tb_bg_start <name> <cmd...>`** | 一行托管后台常驻进程（自动 `setsid` 脱离会话、去重防多开、记录 PID、重定向日志至 `$TB_BG_DIR/<name>.log`），并输出启动后的 PID。 |
| **`tb_bg_stop <name>`** | 优雅终止指定托管后台进程的整个进程组（`SIGTERM` -> `SIGKILL`）并清理 PID 文件。 |
| **`tb_bg_running <name>`** | 检查托管后台进程是否存活；存活时打印 PID 并返回退出码 `0`，否则返回 `1`。 |
| **`tb_bg_log <name> [lines]`** | 输出托管后台进程日志尾部（默认最近 40 行），方便直接在底部「最近操作输出」排查。 |

---

## 五、 3 个可直接复制使用的实战 `.tbpack.json` 模板

### 模板 1：DataValue 开关卡（含可选自动维持 + 顶栏开关联动）
```json
{
  "id": "demo_feature_switch",
  "title": "隐藏特性开关示例",
  "group": "隐藏特性",
  "description": "演示双通道写入任意 DataValue，并支持自动维持与顶栏快捷开关。",
  "require_park": false,
  "show_persist": true,
  "persist_enabled": false,
  "pin_topbar_switch": true,
  "status_cmd": "v=$(tb_dv_get FEATURE_exampleFlag)\n[ \"$v\" = \"true\" ] && echo \"green|已激活|FEATURE_exampleFlag=$v\" || echo \"gray|未开启|FEATURE_exampleFlag=${v:-false}\"",
  "persist_cmd": "tb_dv_set FEATURE_exampleFlag true",
  "switch_on_cmd": "tb_dv_set FEATURE_exampleFlag true",
  "switch_off_cmd": "tb_dv_set FEATURE_exampleFlag false",
  "actions": [
    {
      "id": "enable",
      "label": "一键开启",
      "style": "primary",
      "cmd": "tb_dv_set FEATURE_exampleFlag true\ntb_popup '已开启隐藏特性'\necho \"当前值: $(tb_dv_get FEATURE_exampleFlag)\""
    },
    {
      "id": "disable",
      "label": "关闭还原",
      "style": "default",
      "cmd": "tb_dv_set FEATURE_exampleFlag false\ntb_popup '已还原默认状态'\necho \"当前值: $(tb_dv_get FEATURE_exampleFlag)\""
    }
  ]
}
```

### 模板 2：多档位分段切换卡（内嵌 `select` 档位按钮）
```json
{
  "id": "stopping_mode_selector",
  "title": "停止模式档位切换",
  "group": "隐藏特性",
  "description": "点选下方分段按钮直接写入对应档位值，免输命令。",
  "show_persist": true,
  "pin_topbar_switch": false,
  "status_cmd": "v=$(tb_dv_get GUI_stoppingMode)\necho \"blue|当前: ${v:-未知}|GUI_stoppingMode=${v:-未知}\"",
  "persist_cmd": "tb_dv_set GUI_stoppingMode \"${PARAM_MODE:-Hold}\"",
  "params": [
    {
      "key": "MODE",
      "label": "停止模式",
      "type": "select",
      "default": "Hold",
      "options": [
        { "value": "Creep", "label": "缓行" },
        { "value": "Hold", "label": "保持" },
        { "value": "Roll", "label": "转动" }
      ],
      "on_change_cmd": "tb_dv_set GUI_stoppingMode \"$PARAM_MODE\"\ntb_popup \"停止模式已设为 $PARAM_MODE\"\necho \"GUI_stoppingMode -> $PARAM_MODE\""
    }
  ],
  "actions": [
    {
      "id": "apply",
      "label": "重新下发当前档位",
      "style": "primary",
      "cmd": "tb_dv_set GUI_stoppingMode \"$PARAM_MODE\"\necho \"已下发: $PARAM_MODE\""
    }
  ]
}
```

### 模板 3：带 IP/端口输入框的后台常驻守护卡（`tb_bg_start`）
```json
{
  "id": "tcpdump_capture",
  "title": "网络抓包控制台 (tcpdump)",
  "group": "网络与抓包",
  "description": "使用内置 tb_bg_start 托管后台抓包进程，实时查看状态与日志，支持安全总闸一键急停。",
  "show_persist": false,
  "pin_topbar_switch": true,
  "status_cmd": "p=$(tb_bg_running tb_cap)\nif [ -n \"$p\" ]; then sz=$(du -sh \"$TB_RUN_DIR/cap.pcap\" 2>/dev/null | awk '{print $1}'); echo \"green|抓包中 PID $p|网卡 $PARAM_IFACE · 文件大小 ${sz:-0K}\"; else echo \"gray|未运行|填写网卡与过滤表达式后启动\"; fi",
  "switch_on_cmd": "tb_bg_start tb_cap tcpdump -i \"${PARAM_IFACE:-wlan0}\" -w \"$TB_RUN_DIR/cap.pcap\" ${PARAM_FILTER:-}",
  "switch_off_cmd": "tb_bg_stop tb_cap",
  "params": [
    { "key": "IFACE", "label": "抓取网卡", "type": "text", "default": "wlan0", "placeholder": "wlan0 / eth0 / any" },
    { "key": "FILTER", "label": "BPF 过滤(可选)", "type": "text", "default": "", "placeholder": "例如 tcp port 443" }
  ],
  "actions": [
    {
      "id": "start",
      "label": "开始抓包",
      "style": "primary",
      "cmd": "pid=$(tb_bg_start tb_cap tcpdump -i \"${PARAM_IFACE:-wlan0}\" -w \"$TB_RUN_DIR/cap.pcap\" ${PARAM_FILTER:-})\necho \"抓包已启动 PID=$pid -> $TB_RUN_DIR/cap.pcap\""
    },
    {
      "id": "stop",
      "label": "停止抓包",
      "style": "danger",
      "cmd": "tb_bg_stop tb_cap\nls -lh \"$TB_RUN_DIR/cap.pcap\" 2>/dev/null || echo '已停止抓包'"
    },
    {
      "id": "log",
      "label": "查看日志",
      "style": "default",
      "cmd": "tb_bg_log tb_cap 30"
    }
  ]
}
```

---

## 六、 安全机制与兜底总闸

因为自定义工坊开放了完整的宿主机 `root` 权限与全量 DataValue 读写，我们设计了 **3 层兜底保护**，让你大胆折腾也不怕翻车：

1. **右上角红色「🛡️ 一键恢复原厂安全态」总闸**：
   - 点击后会**立刻终止**全部通过 `tb_bg_start` 启动的自定义后台进程、关闭 `:49522` 手机扫码端口、移除自定义顶栏子开关，并将自定义工坊切入**安全挂起态**（暂停所有卡片的 `自动维持` 自动执行）；
   - **绝不删除你的卡片配置**，排查修改完脚本后点工坊顶部黄色横幅中的 **`解除挂起并恢复`** 即可恢复正常运行。
2. **PlaidBox 安全模式 U 盘开机跳过**：
   - 若某个开启了「自动维持」的脚本在重启激活后出现异常，插入 PlaidBox 安全模式 U 盘开机即可自动跳过所有自定义卡片的自动维持执行。
3. **合规与零根分区红线**：
   - 切勿在自定义脚本中尝试 `mount -o remount,rw /` 破坏只读根分区或改写底层网关 EEPROM；保持纯内存运行或将用户数据写入 `$TB_DATA_DIR`（`/opt/games/var`），随时长按方向盘双滚轮重启即可 100% 回归原厂状态。
   - 请确保仅在已通过 **Tesla Root Access Program** 合法授权的车辆上开发与实测自定义功能包，切勿在行驶中测试未知脚本或修改涉及制动/转向/动力控制域的底层信号。
