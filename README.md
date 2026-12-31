# sui-auto

在 Linux VPS 上自动拉取 [S-UI](https://github.com/alireza0/s-ui) 最新正式版，通过本机 API 一键创建 **VLESS + REALITY + Vision** 节点。节点名称按公网 IP 归属地自动生成，管理员账号和密码由官方安装程序随机生成并保存在 `/root/sui-admin.md`。

> 使用 `root` 登录 VPS，确保已安装 `bash` 和 `curl`。Alpine 默认使用 `ash`，请先执行 `bash` 再粘贴下方命令。

---

## 一键版本（推荐）

### 一键安装 / 重新测速

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh)
```

> 可选环境变量：`SUI_IP=<公网IP>`、`SUI_PORT=<空闲端口>`（例如 `SUI_PORT=8443 bash <(curl -fsSL ...)`）。  
> 重复运行会保留原账号、密码、UUID、密钥与合规指纹，重新测速选站；**域名或指纹变化后请重新导入最新 `vless://` 链接**。

### 更换域名

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh) refresh
```

### 一键卸载（永久删除整个面板，不备份）

> [!CAUTION]
> **执行后立即停止并永久删除整个 S-UI 面板、所有节点、账号和数据库，无需二次确认且不创建备份。** 请确认没有其他用户依赖该面板后再执行。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh) uninstall
```

---

## 查看登录信息与节点链接

| 查看内容 | 在 VPS 上执行 |
| --- | --- |
| 面板 SSH 隧道命令、管理账号与密码（权限 `600`） | `cat /root/sui-admin.md` |
| 一键版安装结果与 `vless://` 导入链接 | `cat /root/.sui-auto/result.txt` |
| 交互版安装结果与导入链接 | `cat /root/.sui-interactive/result.txt` |

一键版会自动将面板端口 `2095` 和订阅端口 `2096` 绑定到 **`127.0.0.1`**（不暴露公网，公网扫描不到登录页）。需要进入面板维护时，在本地电脑执行以下命令保持连接，然后浏览器打开 `http://127.0.0.1:2095/app/`：

```bash
ssh -N -L 2095:127.0.0.1:2095 root@<VPS公网IP>
```

若 `/root/sui-admin.md` 与已有文档冲突，脚本会保留原文件并写入备用路径 `/root/sui-admin-auto.md`。手动修改面板密码后，该文件不会自动更新。

> [!WARNING]
> 脚本**不会修改防火墙**，请在云安全组及主机防火墙中放行实际节点端口（`2095`/`2096` 仅监听本机，无需对外放行）。脚本核验覆盖本机配置、sing-box 内核、分享链接和端口监听，不包含公网安全组连通性与真实客户端流量测试。登录文件和节点链接含敏感凭据，请勿公开。

---

## 环境要求与安全边界

- **系统与架构**：支持 Alpine Linux（OpenRC）、Debian、Ubuntu（systemd），架构为 `x86_64` 或 `arm64`，需要 Python 3.8+（缺失时自动安装 `python3`、`curl`、`ca-certificates`）。
- **端口与监听**：首次安装需确保 `2095`、`2096` 空闲；节点端口默认按 `443 → 8443 → 2053 → 2083` 顺序选取首个空闲端口（支持绕过卸载后的 `TIME_WAIT` 立即重装）。节点入站按实际出口 IP 精准监听（IPv4 听 `0.0.0.0`，IPv6 听 `::`）；面板与订阅默认锁定 `127.0.0.1`（若已在面板手动配置 HTTPS 证书或指定监听地址则保留用户设置）。
- **官方最新版安装与防误伤**：首次安装直接拉取 S-UI 官方 `master/install.sh`（5 分钟超时保护）自动安装最新正式版（记录脚本 SHA-256 供卸载核对，兼容已有 `v1.7.1` 老节点）；本机 API 仅访问 `127.0.0.1` 且禁用代理与重定向，并通过 `/proc` 校验端口归属进程与仅本机监听状态。检测到已有 S-UI / sing-box、人工改过 TLS/用户配置、或共用 TLS 时会立即停止，不覆盖原有配置。
- **网络外联说明**：安装/换站过程会按需访问 Cloudflare trace / `ipify`（识别出口 IP）、`ipwho.is`（查询中文归属地名）、GitHub（拉取 S-UI 安装器与 GFWList）、NetAPI（内置域名不可用时拉取地区榜单）及目标候选站点 `443` 端口；不向任何第三方上传面板账号或节点密钥。
- **断线恢复与互斥锁**：修改域名前先落盘意图并回读核对面板、sing-box 内核与分享链接；使用独立锁 `/run/sui-auto.lock` 防止并发冲突。

---

## 一键版域名筛选与指纹规则

### 1. 内置域名优先测速

- 并行探测 `addons.mozilla.org` 和 `www.tesla.com`，每站连接 443 端口 3 次，严格校验公网解析、证书信任链、TLS 1.3 和 HTTP/2（`h2`）。
- 支持多地址轮换，并按本机实际协议栈过滤地址族（纯 IPv4 机不浪费探测次数在不可用的 IPv6 上）。
- 至少成功 1 次即视为可用：**优先选择握手成功次数更多的域名，成功次数相同时选择平均握手耗时更低的域名**；失败时按原因归类展示次数。
- 内置域名不检查地区榜单、GFWList 或网页正文；仅当可选内置域名全部不可用时，才启动下方地区榜单抓取。
- 执行 `refresh` 时会直接跳过当前主域名；若另一内置域名不可用，则自动进入地区榜单抓取。

### 2. 随机 uTLS 指纹

- 首次安装从 Edge（`edge`）、QQ（`qq`）、360（`360`）和 Safari（`safari`）中随机选择一种 uTLS 指纹。
- 重复运行或 `refresh` 时优先保留面板中已合规的指纹，其次沿用安装记录中的有效值，均无效时重新随机，并确保面板、记录与 `vless://` 链接中的 `fp` 参数完全一致。

### 3. 地区榜单自动回退

1. 按 VPS 公网 IP 识别国家或地区（首次识别后缓存在本地状态中），从 [NetAPI](https://netapi.com/) 抓取当地综合榜前 20 名（数据采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 许可）。
2. 过滤地区化标识、Apple / Intel / Samsung 及不适宜站点，并拉取 [GFWList 域名清单](https://github.com/Loyalsoldier/v2ray-rules-dat/blob/release/gfw.txt) 排除命中项及其父域；清单或榜单校验失败时直接停止并保留原配置，不降级扩大范围。
3. 优先检查名称偏向游戏的站点（每批最多 4 个）：先测 TLS 1.3 + `h2`，若裸域仅支持旧协议则补查一次 HTTPS 3xx 跳转头（仅允许裸域一次跳往同站通用子域根路径，拒绝带地区路径/参数或异常自动跳转的站点）。
4. 首页解析支持限长及多成员 `gzip` 解压与常见字符集识别，静态排除了常见点击回调干扰，只保留真实 200 内容页，不执行页面脚本也不下载附件。
5. 优先选择带真实下载/安装入口的**游戏下载站**并通过二次握手复测按平均延迟择优；若无合格下载站，再依次退到游戏、购物、汽车介绍和其他内容站。

---

## 卸载范围说明

- **一键版**：核对安装记录、二进制、符号链接、挂载点（含子挂载）与 SQLite 数据库归属后，直接删除 `/usr/local/s-ui/`、`/root/.sui-auto/`、服务文件、匹配的菜单脚本、登录文档及 OpenRC 日志，并清理 systemd 失败缓存状态。**不创建备份**，不删除已有备份或手动下载的脚本文件。
- **交互版**：将数据库、配置及登录记录归档移至 `/root/sui-backup-*/` 后移除面板，具体路径见卸载输出。

---

## 交互版本（多协议 / 备用）

> **注意**：交互版当前停留在旧版 S-UI `v1.7.1` 与 Chrome 指纹，**不与新版一键安装的节点互通**。日常部署请直接使用上方一键版本。

<details>
<summary>展开查看交互版本命令、管理菜单与 18 种协议说明</summary>

请在 SSH 终端执行。首次安装时连续按三次回车，即可使用 **VLESS + REALITY + Vision**、`443` 端口和**自动筛选域名**，输入 `q` 可随时取消。

### 安装或管理已有节点

```bash
bash -o pipefail -c 'curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-interactive.sh | bash'
```

### 更换域名

```bash
bash -o pipefail -c 'curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-interactive.sh | bash -s refresh'
```

### 卸载（停止整个面板并备份）

```bash
bash -o pipefail -c 'curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-interactive.sh | bash -s uninstall'
```

### 已安装时的管理菜单

| 选择 | 操作 |
| --- | --- |
| 1 | 切换协议，优先保留端口，按新协议提示配置 |
| 2 | 修改节点端口，保留协议和域名 |
| 3 | 修改协议参数或证书。更换握手域名时输入 `a` 自动筛选，或填写完整域名 |
| 4 | 一起修改协议、端口和协议参数，按提示确认默认值 |
| 5 | 查看当前配置和连接信息 |
| 6 | 恢复上次配置，有历史记录时才显示 |
| 7 | 创建独立网络入站，不替换主节点 |
| 0 | 退出，不修改配置 |

修改前会列出新旧值，输入 `y` 确认。仅 REALITY 和 ShadowTLS 支持自动选站；写入失败时脚本会尝试回退。请勿在操作期间同时编辑面板或删除安装记录。

### 支持的协议编号

按 [S-UI v1.7.1 入站类型](https://github.com/alireza0/s-ui-frontend/blob/b7937740c2a679c8779f965072387403a9a8b50f/src/types/inbounds.ts) 分类，14 种可关联客户端的入站提供 18 个选项：

| 编号 | 协议 | 网络 | 需要设置 |
| --- | --- | --- | --- |
| 1–4 | 1 VLESS + REALITY + Vision（默认）、2 VLESS + REALITY、3 Trojan + REALITY、4 AnyTLS + REALITY | TCP | 自动筛选或手填握手域名 |
| 5 | Hysteria2 | UDP | TLS 证书 |
| 6 | TUIC v5 | UDP | TLS 证书、BBR / Cubic / New Reno |
| 7 | Shadowsocks | TCP + UDP | `chacha20-ietf-poly1305`、`aes-256-gcm` 或 `2022-blake3-aes-256-gcm` |
| 8 | Hysteria v1 | UDP | TLS 证书、上行和下行带宽 |
| 9–12 | 9 VMess、10 Trojan、11 VLESS、12 AnyTLS | TCP | TLS 证书 |
| 13 | Naive + HTTPS | TCP | 受信任的域名证书 |
| 14 | Snell | TCP | v6 或 v5，按输出手动配置客户端 |
| 15 | ShadowTLS v3 | TCP | 握手域名，另需在面板配置内层协议和路由 |
| 16–18 | 16 SOCKS5、17 HTTP、18 Mixed | TCP | 账号密码认证，传输未加密；默认仅监听本机，输入 `PUBLIC` 才监听公网 |

- **证书**：支持已有 PEM 证书链与私钥（会校验信任链与域名）；除 Naive 外也可由面板生成自签证书（客户端需支持固定公钥指纹，勿关闭验证）。
- **独立网络入站**：主菜单选 `7` 可新增 Direct、TUN、Redirect、TProxy 或 Cloudflared，默认停用，不参与主节点回退。
- **手动域名**：仅校验公网解析、证书、TLS 1.3 和 HTTP/2，不应用榜单与内容过滤。

</details>
