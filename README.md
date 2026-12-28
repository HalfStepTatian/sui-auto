# sui-auto

用 `root` 登录 VPS，确保已安装 `bash` 和 `curl`。**已安装一键版本？直接运行下方的[交互版本](#交互版本)即可修改原节点，无需卸载，面板账号和密码保持不变。**

## 一键版本

### 一键安装

```bash
bash -o pipefail -c 'curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh | bash'
```

### 更换域名

```bash
bash -o pipefail -c 'curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh | bash -s refresh'
```

### 一键卸载（停止整个面板并备份）

```bash
bash -o pipefail -c 'curl -fsSL https://raw.githubusercontent.com/HalfStepTatian/sui-auto/main/sui-auto.sh | bash -s uninstall'
```

## 交互版本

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
| 1 | 切换协议，保留端口和域名 |
| 2 | 修改节点 TCP 端口，保留协议和域名 |
| 3 | 更换域名。输入 `a` 自动筛选，或填写完整域名 |
| 4 | 依次修改协议、端口和域名，回车保留对应的现值 |
| 5 | 查看当前配置和导入链接 |
| 6 | 恢复上次配置，有历史记录时才显示 |
| 0 | 退出，不修改配置 |

修改前会列出新旧值。输入 `y` 确认，其余输入取消。**修改可能短暂中断连接，成功后请重新导入最新链接。** 修改端口前请放行新端口。直接运行交互版的 `refresh` 命令时，域名留空表示自动筛选。

交互版使用原安装目录和面板 API，仅管理本仓库脚本创建的独立节点。如果安装记录缺失、手动修改了协议配置、共用客户端或 TLS 配置，脚本会停止操作。请勿在操作期间同时编辑面板。写入失败时脚本会尝试回退，中途断线后请重新运行交互版本。请勿删除安装记录。切换到非默认协议后请用交互版本管理和卸载。

### 首次安装选项

| 提示 | 默认值 | 可选操作 |
| --- | --- | --- |
| 协议 | 1 · VLESS + REALITY + Vision | 2 · VLESS + REALITY（不启用 Vision），3 · Trojan + REALITY，4 · AnyTLS + REALITY |
| 节点 TCP 端口 | 443 | 输入 1–65535 的空闲端口，不能使用面板保留的 2095 和 2096 |
| REALITY 握手域名 | 自动筛选 | 输入完整主机名，不带协议、路径或端口 |

手动域名会检查公网解析、证书、TLS 1.3 和 HTTP/2，不使用自动模式的排名、品牌、封锁清单和网页内容过滤。请自行确认所填域名可用。目标站点的 HTTPS 端口固定为 443，与节点监听端口相互独立。

目前只列出脚本支持的四种 REALITY 组合。选用 Trojan 或 AnyTLS 前，请确认客户端支持对应的 REALITY 组合及其分享链接。

## 项目简介

在 Linux VPS 上自动安装 [S-UI](https://github.com/alireza0/s-ui)，通过本机 API 创建一个 REALITY 节点。入站和客户端显示名按公网 IP 归属地生成，管理员账号和密码由官方安装程序随机生成。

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
> 默认面板使用明文 HTTP。建议通过 SSH 隧道或配置好 HTTPS 后登录，限制管理端口 `2095` 和订阅端口 `2096` 的访问来源。脚本不会修改防火墙，请在云安全组及主机防火墙中放行实际节点的 TCP 端口。登录文件和节点链接含敏感信息，请勿公开。

## 自动域名筛选规则

自动更换域名时会排除当前主域名，保留账号、密钥和节点端口。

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

脚本核对安装记录和数据库后，将数据库、配置及登录记录等移至 `/root/sui-backup-*/`。具体目录见卸载输出，请妥善保管备份。
