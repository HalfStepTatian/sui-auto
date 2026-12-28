# sui-auto

用 `root` 登录 VPS，确保已安装 `bash` 和 `curl`。请在 Bash 中按需选择一条命令执行。Alpine 默认使用 ash，先输入 `bash` 再粘贴命令。一键版安装后可直接用下方命令重新测速或更换域名，保留面板账号和密码。

## 一键版本

### 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh)
```

### 更换域名

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh) refresh
```

### 一键卸载（永久删除整个面板，不备份）

**执行后立即删除所有节点、账号和数据库，无需再次确认，无法通过脚本恢复。**

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh) uninstall
```

## 交互版本

> 交互版仍按 Chrome 指纹校验 REALITY 节点。新版一键安装的随机指纹节点请继续用一键版管理。

请在 SSH 终端执行。首次安装时连续按三次回车，即可用 **VLESS + REALITY + Vision**、**443** 和**自动筛选域名**。输入 `q` 可取消。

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

修改前会列出新旧值。输入 `y` 确认，其余输入取消。**修改可能短暂中断连接，成功后请重新导入最新链接。** 修改端口前请放行新端口。仅 REALITY 和 ShadowTLS 支持自动选站。直接运行交互版的 `refresh` 命令时，域名留空表示自动筛选。

交互版使用原安装目录和面板 API，仅管理本仓库脚本创建的独立节点。如果安装记录缺失、手动修改了协议配置、共用客户端或 TLS 配置，脚本会停止操作。请勿在操作期间同时编辑面板。写入失败时脚本会尝试回退，中途断线后请重新运行交互版本。请勿删除安装记录。切换到非默认协议后请用交互版本管理和卸载。

### 交互版协议编号

按 [S-UI v1.7.1 的入站类型](https://github.com/alireza0/s-ui-frontend/blob/b7937740c2a679c8779f965072387403a9a8b50f/src/types/inbounds.ts) 分类，14 种可关联客户端的入站提供 18 个选项。首次安装直接选编号。已有节点先选主菜单 **1** 或 **4**，再选协议编号。

| 编号 | 协议 | 网络 | 需要设置 |
| --- | --- | --- | --- |
| 1–4 | 1 VLESS + REALITY + Vision（默认）、2 VLESS + REALITY、3 Trojan + REALITY、4 AnyTLS + REALITY | TCP | 自动筛选或手填握手域名 |
| 5 | Hysteria2 | UDP | TLS 证书 |
| 6 | TUIC v5 | UDP | TLS 证书、BBR / Cubic / New Reno |
| 7 | Shadowsocks | TCP + UDP | chacha20-ietf-poly1305、aes-256-gcm 或 2022-blake3-aes-256-gcm，无需域名 |
| 8 | Hysteria v1 | UDP | TLS 证书、上行和下行带宽 |
| 9–12 | 9 VMess、10 Trojan、11 VLESS、12 AnyTLS | TCP | TLS 证书 |
| 13 | Naive + HTTPS | TCP | 受信任的域名证书 |
| 14 | Snell | TCP | v6 或 v5，按输出手动配置客户端 |
| 15 | ShadowTLS v3 | TCP | 握手域名，另需在面板配置内层协议和路由 |
| 16–18 | 16 SOCKS5、17 HTTP、18 Mixed | TCP | 账号密码认证，传输未加密。默认仅监听本机，输入 `PUBLIC` 才对公网监听 |

首次安装默认使用 443，可选 1–65535 的空闲端口，保留 2095 和 2096。切换后请按上表放行对应网络的端口，并更新客户端。请确认客户端支持所选组合。

**证书**　可填写自己的域名、完整证书链和私钥的 PEM 绝对路径。脚本会验证信任链和域名。除 Naive 外，需要证书的选项也可用面板生成的自签证书。自签时请使用支持固定证书公钥的客户端，导入链接未保留指纹时使用输出的 sing-box 出站配置，勿关闭证书验证。为方便恢复，旧 TLS 记录可能保留在面板中。

**独立网络入站**　安装主节点后再次运行脚本，主菜单选 **7**，可额外新增 Direct、TUN、Redirect、TProxy 或 Cloudflared。默认停用，后续请在面板管理。Direct、Redirect 和 TProxy 监听本机。TUN 和透明代理需自行设置系统权限和路由，脚本不修改防火墙。Cloudflared 需提供隧道令牌。独立入站不生成客户端链接，也不参与主节点回退。

手动域名会检查公网解析、证书、TLS 1.3 和 HTTP/2，不使用自动模式的排名、品牌、封锁清单和网页内容过滤。请自行确认所填域名可用。目标站点的 HTTPS 端口固定为 443，与节点监听端口相互独立。


## 项目简介

在 Linux VPS 上自动安装 [S-UI](https://github.com/alireza0/s-ui)，通过本机 API 创建所选节点，一键版本默认使用 REALITY。入站和客户端显示名按公网 IP 归属地生成，管理员账号和密码由官方安装程序随机生成。

## 安装说明

命令从 `main` 分支拉取最新的[一键版本](./sui-auto.sh)或[交互版本](./sui-interactive.sh)。当前脚本安装的 S-UI 版本为 `v1.7.1`。

- 支持 Alpine Linux（OpenRC）、Debian 和 Ubuntu（systemd），架构为 x86_64 或 ARM64，需 Python 3.8 或更高版本。缺少 Python 时脚本会尝试安装。
- 首次安装需确保 TCP 端口 `2095` 和 `2096` 空闲。一键版本依次尝试 `443`、`8443`、`2053`、`2083`，使用第一个可用端口。
- 重复运行一键版本会保留本脚本创建的账号和节点密钥，重新筛选握手域名，可能沿用原域名。**域名变化后，请重新导入新的 `vless://` 链接。**

## 查看登录信息和节点链接

| 查看内容 | 在 VPS 上执行 |
| --- | --- |
| 公网面板地址、管理账号和密码 | `cat /root/sui-admin.md` |
| 原先用一键版本安装的结果和导入链接 | `cat /root/.sui-auto/result.txt` |
| 原先用交互版本安装的结果和导入链接 | `cat /root/.sui-interactive/result.txt` |

面板地址格式为 `http://<VPS公网IP>:2095/app/`。如果登录文件与已有文档重名，请查看脚本输出的实际路径，备用文件为 `/root/sui-admin-auto.md`。手动改密后请自行更新记录。

> [!WARNING]
> 默认面板使用明文 HTTP。建议通过 SSH 隧道或配置好 HTTPS 后登录，限制管理端口 `2095` 和订阅端口 `2096` 的访问来源。脚本不会修改防火墙，请在云安全组及主机防火墙中按协议放行实际节点的 TCP 或 UDP 端口。登录文件和节点链接含敏感信息，请勿公开。

## 自动域名筛选规则

### 一键版优先测速

- 并行测试 `addons.mozilla.org` 和 `tesla.com`，每个域名连接 443 端口 3 次。检查公网解析、证书、TLS 1.3 和 HTTP/2。至少成功一次即为可用，按成功次数计算平均 TCP 连接和 TLS 握手耗时，优先选择平均值较低的域名。
- 内置域名不检查地区榜单、品牌、GFWList 或网页内容。安装或重复运行时，两个都失败才启动下方自动抓取流程。测速反映 VPS 到目标站点的延迟。
- 单独执行 `refresh` 会排除当前主域名。如果另一个内置域名不可用，则自动抓取新域名。保留账号、密钥、节点端口和指纹。域名改变后请重新导入链接。
- 测速失败时按原因显示次数，包括 DNS 解析、地址类型、TCP 连接、TLS 1.3 握手、证书验证和 HTTP/2 协商。部分成功时也会列出失败原因。
- 首次安装从 Edge（`edge`）、QQ（`qq`）、360（`360`）和苹果 Safari（`safari`）中随机选择一种 uTLS 指纹。已有节点重新运行一键安装时会重新测速并检查指纹。优先保留面板中符合要求的值，其次采用安装记录中的有效值，两者均无效时重新随机选择。脚本会核对面板、安装记录与链接里的 `fp` 参数。**指纹或域名改变后请重新导入最新链接**，并确认客户端支持所选指纹。

### 地区榜单自动抓取


1. 根据 VPS 公网 IP 确定国家或地区，从 [NetAPI](https://netapi.com/) 的地区综合榜单中取前 20 名，过滤明显的地区标识和不合适的域名。排名数据采用 [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) 许可。
2. 优先检查名称与游戏相关的网站，每批最多 4 个。脚本读取首页标题、正文和可见的下载或安装入口，不下载游戏文件。
3. 找到通过 TLS 1.3 和 HTTP/2 复测的游戏下载站后提前结束，在该批通过复测的下载站中按平均握手延迟选择。
4. 若全部合规候选中都没找到合格的下载站，再依次考虑游戏、购物、汽车介绍和其他内容站。榜单获取失败或没有合格网站时，保留原节点配置。

脚本排除苹果、英特尔、三星相关域名。每次选站都会下载 [GFWList 域名清单](https://github.com/Loyalsoldier/v2ray-rules-dat/blob/release/gfw.txt)，按域名及其父域检查候选和跳转目标。未命中清单不代表中国大陆所有网络都可访问。清单下载或校验失败时停止选站，不扩大排名范围。

仅允许主域名一次跳转到同站通用子域的根路径。带地区路径、查询参数或地区子域的跳转会被拒绝。脚本还会检查页面主链接和常见内联跳转，但无法保证其他 IP、浏览器或外部脚本下的行为相同。

首页需要 JavaScript 才能显示内容、出现验证页或连接超时，都可能导致网站被跳过。握手延迟仅反映 VPS 到目标站点的连接情况。

## 卸载范围与备份

> [!CAUTION]
> 该操作会停止并移除本脚本安装的整个 S-UI 面板，面板上的其他节点也会停止服务。请先确认没有其他用户依赖它。

- **一键版**核对安装记录和数据库后，直接删除 `/usr/local/s-ui/` 和 `/root/.sui-auto/` 内的全部内容（包括自定义文件），移除服务、匹配的菜单脚本和登录文档，以及 OpenRC 的面板日志。不创建备份，不清理以前的备份或手动下载的 `/root/sui-auto.sh`。
- **交互版**仍将数据库、配置及登录记录等移至 `/root/sui-backup-*/`。具体目录见卸载输出。
