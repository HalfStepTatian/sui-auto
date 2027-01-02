#!/usr/bin/env bash
# S-UI 最新版 | Alpine + OpenRC / Debian / Ubuntu | bash sui-up.sh
# 可选：SUI_IP=公网IP SUI_PORT=8443 bash sui-up.sh
# bash sui-up.sh --refresh-domain  重新筛选已安装节点的域名
# bash sui-up.sh --uninstall       永久删除整个面板及数据，不备份
# 先读完整个命令块，防止管道传输中断后执行残缺脚本。
{
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive SUI_LANG=en LC_ALL=C.UTF-8
unset SUI_DB_FOLDER SUI_DEBUG BASH_ENV
umask 077
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || die '需要 root 权限，请用 sudo bash sui-up.sh。'
case "${1:-}" in
    ''|--install) export SUI_ACTION=install ;;
    refresh|--refresh-domain) export SUI_ACTION=refresh ;;
    uninstall|--uninstall) export SUI_ACTION=uninstall ;;
    *) die '用法：bash sui-up.sh [--install|--refresh-domain|--uninstall]' ;;
esac
[[ $# -le 1 ]] || die '只接受一个操作参数。'
if [[ -r /etc/os-release ]]; then
    . /etc/os-release
elif [[ -r /usr/lib/os-release ]]; then
    . /usr/lib/os-release
else
    die '缺少 os-release，无法识别 Linux 发行版。'
fi
case "${ID:-}" in
    alpine) manager=apk ;;
    debian|ubuntu) manager=apt-get ;;
    *) die "未支持的发行版：${ID:-未知}。支持 Alpine、Debian 和 Ubuntu。" ;;
esac
command -v "$manager" >/dev/null || die "找不到系统包管理器 $manager。"
if [[ "$ID" != alpine && -d /run/systemd/system ]] && command -v systemctl >/dev/null; then
    export SUI_INIT=systemd
elif [[ -d /run/openrc ]] && command -v rc-service >/dev/null && command -v rc-update >/dev/null; then
    export SUI_INIT=openrc
else
    die "检测到 $ID，但未找到可用的 OpenRC 或 systemd。请检查 VPS 的启动环境。"
fi
printf '检测到 %s | %s | %s\n' "${PRETTY_NAME:-$ID}" "$(uname -m)" "$SUI_INIT"
case "$(uname -m)" in x86_64|aarch64|arm64) ;; *) die '仅支持 amd64 和 arm64。';; esac
cd /root
[[ ! -L /root/.sui-auto ]] || die '状态目录不能是符号链接。'
if [[ "$SUI_ACTION" != install ]]; then
    [[ -f .sui-auto/state.json && ! -L .sui-auto/state.json ]] || die '找不到本脚本的安装记录，未改动现有服务。'
fi
mkdir -p /root/.sui-auto
chmod 700 /root/.sui-auto
if [[ ! -f .sui-auto/state.json && ! -f .sui-auto/installer.log ]]; then
    for file in /usr/local/s-ui /usr/bin/s-ui /etc/systemd/system/{s-ui,sing-box}.service /etc/init.d/s-ui; do
        [[ ! -e "$file" && ! -L "$file" ]] || die "已存在 $file，为保护原配置已停止。"
    done
    if [[ "$SUI_INIT" == systemd ]]; then
        if systemctl cat s-ui.service >/dev/null 2>&1 || systemctl is-active --quiet sing-box; then
            die '发现已安装的 S-UI 或运行中的 sing-box。'
        fi
    elif rc-service sing-box status >/dev/null 2>&1; then
        die '发现正在运行的 sing-box。'
    fi
fi
if [[ "$SUI_ACTION" == uninstall ]]; then
    command -v python3 >/dev/null || die '卸载前需要恢复 python3。'
elif ! command -v python3 >/dev/null || ! command -v curl >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    if [[ "$manager" == apk ]]; then
        (umask 022; apk add --no-cache python3 curl ca-certificates)
    else
        (umask 022; apt-get update -qq && apt-get install -y -qq python3 curl ca-certificates)
    fi
fi
exec python3 -I -u - <<'PY'
import concurrent.futures as futures
import csv, io
import contextlib, hashlib, http.cookiejar, ipaddress, json, os, re, secrets
import socket, ssl, subprocess, sys, time, urllib.parse as url, urllib.request as web
import http.client
import uuid, functools
from pathlib import Path

BASE = Path('/root/.sui-auto')
STATE, LOG = (BASE / n for n in ('state.json', 'installer.log'))
INFO_MD = Path('/root/S-UI.md')
LEGACY_ADMIN_MD = Path('/root/sui-admin.md')
PANEL = 'http://127.0.0.1:2095'
BINARY = Path('/usr/local/s-ui/sui')
INSTALL_URL = 'https://raw.githubusercontent.com/alireza0/s-ui/master/install.sh'
LEGACY_INSTALL_SHA = 'dd006096233be273514f476fcc804b17c158d9133de5192f86a61c80415abcdb'
FLOW = 'xtls-rprx-vision'
ENV = os.environ.get
ACTION = ENV('SUI_ACTION','install')
OPENRC = ENV('SUI_INIT') == 'openrc'
STATUS = ['rc-service','s-ui','status'] if OPENRC else ['systemctl','is-active','--quiet','s-ui']
SERVICE_HINT = ('rc-service s-ui status 和 /var/log/s-ui.log' if OPENRC
                else 'systemctl status s-ui 和 journalctl -u s-ui -n 40')
stage = '启动'

def step(msg):
    global stage
    stage = msg
    print(' ·', msg, flush=True)

def check(ok, message):
    if not ok:
        raise RuntimeError(message)

def write(path, data):
    tmp = path.with_suffix('.tmp')
    tmp.write_text(data, encoding='utf-8')
    tmp.chmod(0o600)
    tmp.replace(path)

def commit(s):
    write(STATE, json.dumps(s, indent=2) + '\n')

def panel_url(s):
    ip = ipaddress.ip_address(s['ip'])
    host = '['+str(ip)+']' if ip.version==6 else str(ip)
    return 'http://'+host+':2095/app/'

def detect_ssh_port():
    parts = ENV('SSH_CONNECTION','').split()
    if len(parts)==4 and parts[3].isdecimal() and 1<=int(parts[3])<=65535:
        return int(parts[3])
    return 22

def ssh_tunnel_cmd(s, include_port=True):
    port = s.get('ssh_port') if include_port else 22
    pflag = (' -p '+str(port)) if port and port!=22 else ''
    return 'ssh -N'+pflag+' -L 2095:127.0.0.1:2095 root@'+s['ip']

def info_markdown(s, link, local_panel=True):
    ip = s['ip']
    endpoint = ('['+ip+']' if ':' in ip else ip)+':'+str(s['port'])
    if local_panel:
        panel_block = ('- 面板地址：`'+PANEL+'/app/`（仅本机监听，不暴露公网）\n'
                       '- 管理账号：`'+s['username']+'`\n'
                       '- 管理密码：`'+s['password']+'`\n\n'
                       '面板（2095）与订阅（2096）默认仅监听 `127.0.0.1`，不暴露公网。\n'
                       '在本地电脑运行以下命令并保持连接，再打开上方面板地址：\n\n'
                       '```bash\n'+ssh_tunnel_cmd(s)+'\n```\n')
    else:
        panel_block = ('- 面板地址：'+panel_url(s)+'\n'
                       '- 管理账号：`'+s['username']+'`\n'
                       '- 管理密码：`'+s['password']+'`\n')
    return ('# S-UI 部署与连接信息\n\n'
            '## 面板登录\n\n'
            '- S-UI 版本：`'+s['version']+'`\n'
            +panel_block+'\n'
            '## 节点信息\n\n'
            '- 协议：`VLESS + REALITY + Vision`\n'
            '- 节点名称：`'+s['tag']+'`\n'
            '- 节点地址：`'+endpoint+'`（TCP）\n'
            '- 握手网站：`https://'+s['domain']+'/`\n'
            '- 域名选择：`'+s['mode']+'`\n'
            '- 浏览器指纹：`'+fingerprint(s)+'`\n\n'
            '## 客户端导入链接\n\n'
            '```text\n'+link+'\n```\n\n'
            '> 权限 600，仅 root 可读写，请妥善保管。手动修改面板密码后，此处记录不会自动更新。\n').encode('utf-8')

def legacy_admin_markdowns(s):
    public_md = ('# S-UI 面板登录信息\n\n'
                 '- 面板地址 '+panel_url(s)+'\n'
                 '- 管理账号 `' + s['username'] + '`\n'
                 '- 管理密码 `' + s['password'] + '`\n\n'
                 '默认 HTTP 未加密，请通过可信网络访问，限制管理端口来源。\n'
                 '请妥善保管此文件。手动修改密码后，此处记录不会自动更新。\n').encode('utf-8')
    old_ssh_md = ('# S-UI 面板登录信息\n\n'
                  '- 面板地址（通过 SSH 隧道） ' + PANEL + '/app/\n'
                  '- 管理账号 `' + s['username'] + '`\n'
                  '- 管理密码 `' + s['password'] + '`\n\n'
                  '在本地电脑运行以下命令，并保持连接。\n\n'
                  '```bash\nssh -N -L 2095:127.0.0.1:2095 root@' + s['ip'] + '\n```\n\n'
                  '请妥善保管此文件。手动修改密码后，此处记录不会自动更新。\n').encode('utf-8')
    no_port_md = ('# S-UI 面板登录信息\n\n'
                  '- 面板地址（通过 SSH 隧道） ' + PANEL + '/app/\n'
                  '- 管理账号 `' + s['username'] + '`\n'
                  '- 管理密码 `' + s['password'] + '`\n\n'
                  '面板（2095）与订阅（2096）默认仅监听 127.0.0.1，不暴露公网。\n'
                  '在本地电脑运行以下命令并保持连接，再打开上方面板地址：\n\n'
                  '```bash\n' + ssh_tunnel_cmd(s, include_port=False) + '\n```\n\n'
                  '请妥善保管此文件。手动修改密码后，此处记录不会自动更新。\n').encode('utf-8')
    with_port_md = ('# S-UI 面板登录信息\n\n'
                    '- 面板地址（通过 SSH 隧道） ' + PANEL + '/app/\n'
                    '- 管理账号 `' + s['username'] + '`\n'
                    '- 管理密码 `' + s['password'] + '`\n\n'
                    '面板（2095）与订阅（2096）默认仅监听 127.0.0.1，不暴露公网。\n'
                    '在本地电脑运行以下命令并保持连接，再打开上方面板地址：\n\n'
                    '```bash\n' + ssh_tunnel_cmd(s) + '\n```\n\n'
                    '请妥善保管此文件。手动修改密码后，此处记录不会自动更新。\n').encode('utf-8')
    return (public_md, old_ssh_md, no_port_md, with_port_md)

def cleanup_legacy_docs(s):
    if s.get('username') and s.get('password'):
        legacies = legacy_admin_markdowns(s)
        for md in (LEGACY_ADMIN_MD, LEGACY_ADMIN_MD.with_name('sui-admin-auto.md')):
            if not md.is_symlink() and md.is_file() and md.stat().st_size<4096 and md.read_bytes() in legacies:
                md.unlink()
    old_res = BASE/'result.txt'
    if not old_res.is_symlink() and old_res.is_file():
        old_res.unlink()

def save_info_md(s, link, local_panel=True):
    payload = info_markdown(s, link, local_panel)
    new_sha = hashlib.sha256(payload).hexdigest()
    prev_sha = s.get('doc_sha', '')
    for path in (INFO_MD, INFO_MD.with_name('S-UI-auto.md')):
        try:
            with path.open('xb') as f:
                path.chmod(0o600)
                f.write(payload)
        except FileExistsError:
            if path.is_symlink() or not path.is_file() or path.stat().st_nlink!=1 or path.stat().st_size>16384:
                continue
            old = path.read_bytes()
            old_sha = hashlib.sha256(old).hexdigest()
            if old_sha not in (new_sha, prev_sha):
                continue
            if old!=payload:
                import tempfile
                tmp_name = None
                try:
                    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:
                        tmp_name = f.name
                        f.write(payload)
                    os.replace(tmp_name,path)
                    tmp_name = None
                finally:
                    if tmp_name:
                        with contextlib.suppress(OSError):
                            os.unlink(tmp_name)
            path.chmod(0o600)
        s['doc_sha'] = new_sha
        cleanup_legacy_docs(s)
        return path
    raise RuntimeError('信息文件重名，已保留原文件。请检查 /root/S-UI*.md。')

def fetch(address, limit, timeout=20, family=''):
    cmd = ['curl', '-q', '-fsSL', '--proto', '=https', '--noproxy', '*',
           '--connect-timeout', '6', '--max-time', str(timeout),
           '--max-filesize', str(limit)]
    if family:
        cmd.append(family)
    data = subprocess.check_output(cmd + [address], stderr=subprocess.DEVNULL, timeout=timeout+3)
    check(0 < len(data) <= limit, '下载内容长度异常。')
    return data

def public(addr):
    try:
        a = ipaddress.ip_address(addr)
    except ValueError:
        return False
    return a.is_global and not a.is_multicast and not a.is_reserved and '%' not in addr

def locate():
    ip, country = ENV('SUI_IP','').strip(), ''
    if ip:
        check(public(ip), 'SUI_IP 必须为公网 IP。')
    for family in (['-6' if ':' in ip else '-4'] if ip else ['-4','-6']):
        try:
            trace = fetch('https://www.cloudflare.com/cdn-cgi/trace', 8192, 9, family)
            fields = dict(x.split('=', 1) for x in trace.decode().splitlines() if '=' in x)
            if public(fields['ip']):
                ip = ip or fields['ip']
                if ipaddress.ip_address(ip) == ipaddress.ip_address(fields['ip']):
                    country = fields.get('loc', '')
                break
        except Exception:
            pass
    if not ip:
        for source in ['https://api.ipify.org', 'https://api64.ipify.org']:
            try:
                candidate = fetch(source, 256, 8).decode().strip()
                if public(candidate):
                    ip = candidate
                    break
            except Exception:
                pass
    check(ip, '无法识别出口 IP，请设置 SUI_IP。')
    return str(ipaddress.ip_address(ip)), country if re.fullmatch('[A-Z]{2}',country) else ''

def node_location(ip, country):
    # 按节点公网 IP 查询所属地区，使用中文地名，不上传面板信息。
    names = {'US':'美国','JP':'日本','HK':'香港','MO':'澳门','TW':'台湾','SG':'新加坡',
             'DE':'德国','GB':'英国','FR':'法国','NL':'荷兰','KR':'韩国','CA':'加拿大',
             'AU':'澳大利亚','IN':'印度','CN':'中国','RU':'俄罗斯','BR':'巴西',
             'TR':'土耳其','IT':'意大利','ES':'西班牙','CH':'瑞士','FI':'芬兰',
             'SE':'瑞典','VN':'越南','TH':'泰国','MY':'马来西亚','ID':'印度尼西亚'}
    def place(value):
        if not isinstance(value, str):
            return ''
        value = ' '.join(value.split())
        if not 1 <= len(value) <= 40 or value.lower() in ('unknown','null','none'):
            return ''
        return value if all(ch.isalpha() or ch in " -'·." for ch in value) else ''
    try:
        endpoint = 'https://ipwho.is/'+ip+'?lang=zh-CN&fields=success,ip,country_code,country,city'
        data = json.loads(fetch(endpoint, 16384, 6))
        if (data.get('success') is True and ipaddress.ip_address(data['ip']) == ipaddress.ip_address(ip)
                and re.fullmatch('[A-Z]{2}', data['country_code'])):
            country = data['country_code']
            region = names.get(country) or place(data.get('country')) or country
            city = place(data.get('city'))
            if country in ('HK','MO','SG') or city in (region,region+'市'):
                city = ''
            return country, region + ('·'+city if city else '')
    except (OSError, ValueError, TypeError, KeyError, AttributeError, subprocess.SubprocessError, RuntimeError):
        pass
    return country, names.get(country, country) or 'VLESS-Reality-'+secrets.token_hex(3)

# NetAPI 区域排名 https://netapi.com/ (CC BY 4.0)，优先取中腰部（51–300 名）去大厂后按连接性实测选站。
FINGERPRINTS = ('edge','firefox','safari','qq')
ROOT_RE = re.compile(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.(?:com|org|net|store|games?|shop|online|app|tech|global|info|media|cloud|digital|world|live|video|io)')
REGIONAL = re.compile(r'hongkong|taiwan|china|japan|tokyo|singapore|korea|london|america|australia|canada|europe|germany|france|malaysia|brazil|india|russia|thailand|vietnam|indonesia|newyork|shanghai|beijing|macau|macao|asia|(?:^|-)(?:hk|tw|jp|sg|kr|cn|us|de|fr|gb|in|au|ca|br|ru|th|vn|id|mo|eu|usa|uk|nyc|hkg|aus|eng|emea|apac)(?:-|$)|^(?:hk|tw|jp|sg|kr|cn|nyc)(?=[0-9])')
EXCLUDED = re.compile(
    # 超级大厂、云/CDN、常见科技巨头与国内大站
    r'google|youtube|youtu|gmail|gstatic|googleapis|apple|icloud|itunes|macintosh|^me$|^mac$|iphone|ipad|'
    r'microsoft|windows|office|live|msn|bing|azure|xbox|linkedin|github|skype|'
    r'amazon|aws|alexa|twitch|imdb|meta|facebook|instagram|whatsapp|threads|messenger|snapchat|'
    r'cloudflare|akamai|fastly|cloudfront|vercel|netlify|heroku|digitalocean|'
    r'tesla|mozilla|firefox|intel|samsung|nvidia|amd|oracle|adobe|cisco|ibm|qualcomm|vmware|redhat|'
    r'netflix|spotify|disney|hulu|tiktok|bytedance|openai|chatgpt|claude|anthropic|xai|twitter|^x$|reddit|discord|telegram|zoom|slack|dropbox|paypal|stripe|ebay|shopify|walmart|yahoo|aol|'
    r'baidu|qq|weixin|wechat|tencent|weibo|bilibili|taobao|tmall|alibaba|aliyun|jd|zhihu|douyin|xiaohongshu|feishu|netease|163|sina|sohu|csdn|^mi$|xiaomi|huawei|'
    # 成人、赌博与灰产
    r'porn|xxx|xhamster|xvideos|xnxx|hentai|onlyfans|chaturbate|stripchat|redtube|youporn|brazzers|listcrawler|escort|'
    r'casino|betting|gambl|poker|lottery|draftkings|fanduel|'
    # 银行、金融、支付、征信、加密、税务
    r'bank|chase|wellsfargo|citi|capitalone|fidelity|vanguard|schwab|amex|americanexpress|visa|mastercard|'
    r'^mtb$|^pnc$|truist|^ally$|^bmo$|hsbc|barclays|discover|synchrony|sofi|etrade|robinhood|experian|equifax|transunion|intuit|turbotax|creditkarma|venmo|zelle|'
    r'crypto|binance|coinbase|kraken|wallet|'
    # 政治/综合新闻、宗教、政府邮务与短链
    r'news|times|post|guardian|cnn|bbc|fox|nbc|cbs|abc|reuters|apnews|bloomberg|wsj|forbes|huffpost|politico|atlantic|dailymail|independent|'
    r'thehill|breitbart|npr|pbs|vox|slate|salon|drudge|axios|propublica|dailywire|newsmax|oann|motherjones|nationalreview|usatoday|msnbc|cnbc|sfgate|dailybeast|'
    r'bible|church|usps|^irs$|gov|^bit$|tinyurl|linktr|^xn--'
)

def root_of(host):
    return '.'.join(host.split('.')[-2:])

def site_ok(host):
    base = root_of(host)
    label = base.split('.')[0]
    return (ROOT_RE.fullmatch(base) and not REGIONAL.search(label) and
            not EXCLUDED.search(label) and host in (base,'www.'+base,'store.'+base,'shop.'+base,
                                                    'play.'+base,'games.'+base,'download.'+base))

def ranked_sites(country):
    check(re.fullmatch('[A-Z]{2}',country or ''),'无法识别 VPS 所属地区，未使用全球榜代替。')
    address = 'https://netapi.com/top-websites/'+country.lower()+'/download/'
    print('   地区中腰部选站 · '+country+' · NetAPI https://netapi.com/ (CC BY 4.0)')
    try:
        data = fetch(address,262144,18).decode('utf-8-sig')
        rows = (row for row in csv.reader(io.StringIO(data),skipinitialspace=True,strict=True)
                if any(field.strip() for field in row))
        header = [field.strip().lower() for field in next(rows)]
        rank_col = header.index('netapi_rank_'+country.lower())
        host_col = header.index('domain')
        if header.count(header[rank_col])!=1 or header.count('domain')!=1:
            raise ValueError()
        ranks = {}
        for i,row in enumerate(rows,1):
            if i>500:
                break
            n,h = row[rank_col].strip(),row[host_col].strip().lower()
            if n!=str(i) or h in ranks or not re.fullmatch(r'[a-z0-9.-]{3,253}',h):
                raise ValueError()
            ranks[h] = i
        if len(ranks)<100:
            raise ValueError()
    except Exception as e:
        raise RuntimeError(country+' 地区榜下载或校验失败，未修改配置。请稍后重试。') from e
    return ranks

# 每次运行下载一次。清单只作为数据处理，下载失败时不放宽筛选。
@functools.lru_cache(maxsize=1)
def blocked_domains():
    address = 'https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/gfw.txt'
    try:
        data = fetch(address,2097152,18).decode('utf-8-sig').lower().splitlines()
        entries = frozenset(line.strip() for line in data if line.strip() and not line.lstrip().startswith(('#','!','//')))
        if (len(entries)<2000 or not {'google.com','youtube.com','facebook.com'}<=entries
                or not all(re.fullmatch(r'[a-z0-9-]+(?:\.[a-z0-9-]+)*',h) and len(h)<=253 for h in entries)):
            raise ValueError()
        return entries
    except Exception as e:
        raise RuntimeError('无法下载或验证 GFWList 域名清单，已停止选站，请稍后重试。') from e

def listed(host):
    entries = blocked_domains()
    labels = host.lower().rstrip('.').split('.')
    return any('.'.join(labels[i:]) in entries for i in range(len(labels)))

def candidates(country,exclude=''):
    ranks = ranked_sites(country)
    blocked_domains()
    def pick_band(low, high):
        return [h for h,r in ranks.items() if low<=r<=high and h==root_of(h)
                and site_ok(h) and h!=root_of(exclude) and not listed(h)]
    # 优先 51–300 中腰部避开超级大厂；小众地区候选偏少时依次补充 301–500 和 21–50。
    hosts = pick_band(51, 300)
    if len(hosts)<12:
        hosts.extend(pick_band(301, 500))
    if len(hosts)<6:
        hosts.extend(pick_band(21, 50))
    check(hosts,'当地中腰部榜单中没有符合规则的候选域名。')
    secrets.SystemRandom().shuffle(hosts)
    print('   排除大厂、敏感站、地区标识和 GFWList 后剩余 %d 个中腰部候选，随机抽批测速。' % len(hosts))
    return hosts,ranks

def redirect_target(base,host,location):
    if not location:
        return None
    loc = location.strip()
    if not re.fullmatch(r'(?:https:)?//[a-zA-Z0-9.-]+(?::443)?/?',loc):
        return None
    u = url.urlsplit(url.urljoin('https://'+host+'/',loc))
    if (u.scheme!='https' or not u.hostname or u.username is not None or u.port not in (None,443)
            or root_of(u.hostname)!=base or not site_ok(u.hostname) or u.query or u.fragment
            or u.path not in ('','/') or host!=base or u.hostname==host):
        return None
    return u.hostname

def head_status(host,addr,ctx):
    # 仅检查 HTTPS 响应头确认非跳转 200 落地站，不下载网页正文。
    for method in ('HEAD','GET'):
        with socket.create_connection((addr,443),timeout=3) as sock:
            with ctx.wrap_socket(sock,server_hostname=host) as tls:
                tls.sendall((method+' / HTTP/1.1\r\nHost: '+host+'\r\nAccept: text/html\r\n'
                             'User-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n').encode('ascii'))
                with http.client.HTTPResponse(tls) as resp:
                    resp.begin()
                    if method=='HEAD' and resp.status in (405,501):
                        continue
                    return resp.status,resp.getheader('Location'),resp.getheader('Refresh')
    return 0,None,None

@functools.lru_cache(maxsize=1)
def has_ipv4():
    try:
        with socket.socket(socket.AF_INET) as sock:
            sock.bind(('0.0.0.0',0))
        return True
    except OSError:
        return False

@functools.lru_cache(maxsize=1)
def has_ipv6():
    try:
        with socket.socket(socket.AF_INET6) as sock:
            sock.bind(('::',0))
        return True
    except OSError:
        return False

def select_domain(ip,exclude='',country='',state=None):
    ctx = ssl.create_default_context()
    ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(['h2'])
    webctx = ssl.create_default_context()
    webctx.minimum_version = ssl.TLSVersion.TLSv1_2
    webctx.set_alpn_protocols(['http/1.1'])
    own = ipaddress.ip_address(ip)
    if not country and state is not None and state.get('ip')==ip:
        country = state.get('country','')
    if not country:
        country,_ = node_location(ip,'')
        if not country:
            current,cc = locate()
            if ipaddress.ip_address(current)==own:
                country = cc
    hosts,ranks = candidates(country,exclude)
    if state is not None and state.get('ip')==ip:
        state['country'] = country

    @functools.lru_cache(maxsize=256)
    def resolve(h):
        try:
            records = socket.getaddrinfo(h,443,type=socket.SOCK_STREAM)
        except socket.gaierror:
            time.sleep(0.3)
            records = socket.getaddrinfo(h,443,type=socket.SOCK_STREAM)
        if not records:
            raise ValueError('DNS 未返回地址')
        families = {4:[],6:[]}
        for record in records:
            raw = record[4][0]
            addr = ipaddress.ip_address(raw)
            if not public(raw):
                raise ValueError('DNS 返回非公网地址')
            if addr==own or getattr(addr,'ipv4_mapped',None)==own or getattr(own,'ipv4_mapped',None)==addr:
                raise ValueError('DNS 指向 VPS 自身')
            if str(addr) not in families[addr.version]:
                families[addr.version].append(str(addr))
        same,other = families[own.version],families[6 if own.version==4 else 4]
        other_supported = has_ipv6() if own.version==4 else has_ipv4()
        chosen = (same[:2]+other[:1]+same[2:]+other[1:]) if other_supported else same
        if not chosen:
            raise ValueError('无本机可用地址族')
        return chosen[:3]

    def sample_once(h,dest):
        t = time.monotonic()
        with socket.create_connection((dest,443),timeout=3) as conn:
            with ctx.wrap_socket(conn,server_hostname=h) as tls:
                if tls.selected_alpn_protocol()=='h2':
                    return round(1000*(time.monotonic()-t),1)
        return None

    def probe(base):
        h = base
        try:
            for hop in range(2):
                if listed(h):
                    return None
                addrs = resolve(h)
                status,loc,refresh = head_status(h,addrs[0],webctx)
                if status in (301,302,303,307,308) and hop==0:
                    nxt = redirect_target(base,h,loc)
                    if not nxt:
                        return None
                    h = nxt
                    continue
                if status!=200 or refresh is not None:
                    return None
                times = []
                idx = 0
                for _ in range(3):
                    try:
                        ms = sample_once(h,addrs[idx])
                        if ms is not None:
                            times.append(ms)
                        else:
                            idx = (idx+1)%len(addrs)
                    except (OSError,ValueError):
                        idx = (idx+1)%len(addrs)
                if len(times)>=2:
                    return (-len(times),round(sum(times)/len(times),1),h,ranks[base])
                return None
        except (OSError,ValueError,http.client.HTTPException):
            return None

    found = []
    with futures.ThreadPoolExecutor(max_workers=6) as pool:
        for offset in range(0,min(len(hosts),48),8):
            batch = hosts[offset:offset+8]
            print('   测速候选 %d–%d / %d' % (offset+1,offset+len(batch),len(hosts)))
            found.extend(filter(None,pool.map(probe,batch)))
            perfect = [x for x in found if x[0]==-3]
            if len(perfect)>=3:
                break
    check(found,'本次抽测的中腰部候选均未通过 TLS 1.3 + h2 连通性验证，未修改配置。请稍后重试。')
    found.sort()
    best_neg,best_ms,_,_ = found[0]
    same_tier = [x for x in found if x[0]==best_neg]
    # 从延迟相近的前 3 个优质站中随机选 1 个，兼顾低延迟与多机防撞车。
    top_tier = [x for x in same_tier[:3] if x[1]<=max(best_ms*1.5,15.0)]
    neg_ok,avg_ms,winner,rank = secrets.choice(top_tier)
    ok_count = -neg_ok
    for item in same_tier[:5]:
        mark = '  ← 已选' if item[2]==winner else ''
        print('   %-28s  #%d  %d/3 次成功，平均 %.1f ms%s' % (item[2],item[3],-item[0],item[1],mark))
    mode = 'NetAPI %s #%d（%s） · TLS 1.3 + h2 (%d/3) · 平均握手 %.1f ms' % (
        country,rank,root_of(winner),ok_count,avg_ms)
    return winner,mode

def free_port(p, ipv6=None):
    families = ([socket.AF_INET6] if ipv6 is True else
                [socket.AF_INET] if ipv6 is False else
                ([socket.AF_INET] if has_ipv4() else []) + ([socket.AF_INET6] if has_ipv6() else []))
    for family in families:
        try:
            with socket.socket(family) as sock:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                if family == socket.AF_INET6:
                    with contextlib.suppress(OSError):
                        sock.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                    sock.bind(('::',p))
                else:
                    sock.bind(('0.0.0.0',p))
        except OSError:
            return False
    return bool(families)

def prepare():
    step('检查端口和出口 IP')
    check(all(free_port(p) for p in (2095,2096)), '默认端口 2095 或 2096 已占用。')
    ip, country = locate()
    country, tag = node_location(ip, country)
    raw_port = ENV('SUI_PORT','').strip()
    if raw_port:
        check(raw_port.isdecimal() and 1<=int(raw_port)<=65535 and int(raw_port) not in (2095,2096),
              'SUI_PORT 必须为 1–65535 的整数，且不能使用 2095 或 2096。')
        ports = [int(raw_port)]
    else:
        ports = [443,8443,2053,2083]
    port = next((p for p in ports if free_port(p, ':' in ip)),None)
    check(port, '无可用节点端口，请指定空闲的 SUI_PORT。')
    print('   服务器 %s  节点名称 %s  TCP %d' % (ip,tag,port))
    step('选择 REALITY 握手域名')
    s = dict(version='latest', ip=ip, country=country, port=port, ranking=4,
             ssh_port=detect_ssh_port(),
             fingerprint=secrets.choice(FINGERPRINTS),
             tag=tag, tls_name='VLESS-Reality-'+secrets.token_hex(3), name='u'+secrets.token_hex(12),
             uuid=str(uuid.uuid4()), sid=secrets.token_hex(8))
    s['domain'],s['mode'] = select_domain(ip,'',country,state=s)
    step('下载官方安装脚本并采用默认设置安装最新版 S-UI')
    code = fetch(INSTALL_URL, 200000)
    check(code.startswith(b'#!/') and b's-ui' in code, '官方安装脚本内容异常，已停止。')
    s['install_sha'] = hashlib.sha256(code).hexdigest()
    installer = BASE/'install.sh'
    installer.write_bytes(code)
    commit(s)
    with LOG.open('xb') as log:
        # 私有目录和日志保持 0700/0600，系统软件包使用常规 umask。
        try:
            proc = subprocess.run(['bash','-c','umask 022; exec bash "$@"','sui',str(installer)],
                                  input=b'n\n', stdout=log, stderr=subprocess.STDOUT, timeout=300)
        except subprocess.TimeoutExpired as exc:
            LOG.replace(BASE/'failed.log')
            STATE.unlink()
            raise RuntimeError('官方安装脚本超时（>300s），查看 /root/.sui-auto/failed.log 后重试。') from exc
    if proc.returncode != 0 or not BINARY.exists():
        LOG.replace(BASE/'failed.log')
        STATE.unlink()
        raise RuntimeError('安装失败（退出码 '+str(proc.returncode)+'），查看 /root/.sui-auto/failed.log 后重试。')
    try:
        out = subprocess.check_output([str(BINARY), '-v'], stderr=subprocess.DEVNULL, text=True, timeout=5)
        m = re.search(r'v?[0-9]+\.[0-9]+\.[0-9]+', out)
        if m:
            s['version'] = m.group(0) if m.group(0).startswith('v') else 'v'+m.group(0)
            commit(s)
    except (OSError, subprocess.SubprocessError):
        pass
    return s

def credentials(s):
    text = re.sub(rb'\x1b\[[0-9;]*m', b'', LOG.read_bytes()).decode('utf-8','replace')
    for k,n in [('username',8),('password',24)]:
        matches = re.findall(r'(?m)^'+k+r':([a-zA-Z0-9+/]{'+str(n)+r'})\r?$',text)
        check(len(matches)==1, '未找到唯一的首次安装凭据，请检查 /root/.sui-auto/installer.log。')
        s[k] = matches[0]
    check('reset admin credentials success' in text, '官方安装程序未确认设置账号成功，请检查私有日志。')
    commit(s)
    LOG.unlink()

class NoRedirect(web.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None

class Panel:
    def __init__(self):
        self.http = web.build_opener(web.ProxyHandler({}), NoRedirect(),
                                     web.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    def api(self,path,fields=None):
        data = url.urlencode(fields).encode() if fields is not None else None
        req = web.Request(PANEL+'/app/api/'+path, data=data,
                          headers={'X-Requested-With':'XMLHttpRequest','Origin':PANEL})
        try:
            with self.http.open(req,timeout=18) as r:
                body = json.load(r)
        except web.HTTPError as exc:
            raise RuntimeError('S-UI 接口 '+path+' 返回 HTTP '+str(exc.code)+'，请检查 '+SERVICE_HINT+'。') from exc
        except (web.URLError, TimeoutError, socket.timeout, OSError, ValueError) as exc:
            raise RuntimeError('无法连接或解析 S-UI 本机接口 '+path+'，请检查 '+SERVICE_HINT+'。') from exc
        if path == 'singbox-config':
            return body
        check(body.get('success') is True, 'S-UI 接口 '+path+' 返回失败，请检查 '+SERVICE_HINT+'。')
        return body.get('obj')

    def ensure(self,kind,fields,users=''):
        field = 'tag' if kind == 'inbounds' else 'name'
        def find():
            rows = self.api(kind)[kind] or []
            return [r for r in rows if r[field]==fields[field]]
        items = find()
        if not items:
            check(not self.verify_only, kind+' 记录已删除，保留面板中的人工修改。')
            self.api('save',{'object':kind,'action':'new','data':json.dumps(fields),'initUsers':users})
            items = find()
        check(len(items)==1,kind+' 回读失败或名称重复。')
        return items[0]

def fingerprint(s):
    fp = s.get('fingerprint')
    check(fp in FINGERPRINTS,'浏览器指纹必须为 edge、firefox、safari 或 qq。')
    return fp

def tls_data(s,h):
    reality = dict(enabled=True, handshake=dict(server=h,server_port=443),
                   private_key=s['private'],short_id=[s['sid']])
    server = dict(enabled=True,server_name=h,reality=reality)
    client = dict(utls=dict(enabled=True,fingerprint=fingerprint(s)),reality=dict(public_key=s['pub']))
    return dict(name=s.get('tls_name',s['tag']),server=server,client=client)

def refresh_domain(panel,s):
    api = panel.api
    name = s.get('tls_name',s['tag'])
    def current():
        rows = [t for t in api('tls')['tls'] or [] if t['name']==name]
        check(len(rows)<=1,'TLS 配置重名，未修改。')
        return rows[0] if rows else None
    row = current()
    check(row or not s.get('completed'),'找不到原 TLS 配置，未修改。')
    saved_fp = s.get('fingerprint')
    panel_fp = None
    if row:
        users = [x['tag'] for x in api('inbounds')['inbounds'] or [] if x['tls_id']==row['id']]
        shared = any(x.get('tls_id')==row['id'] for x in api('services')['services'] or [])
        check(not shared and (users==[s['tag']] or (not users and not s.get('completed'))),
              '该 TLS 配置正在被其他入站或服务使用，已停止。')
        client = row.get('client') or {}
        utls = client.get('utls') or {}
        panel_fp = utls.get('fingerprint')
    # 优先沿用面板中已合规的指纹，避免重跑时改变有效链接。
    fp = panel_fp if panel_fp in FINGERPRINTS else saved_fp
    if fp not in FINGERPRINTS:
        fp = secrets.choice(FINGERPRINTS)
    s['fingerprint'] = fp
    if row:
        # 只允许修复指纹差异，仍严格核对密钥、域名和其他 TLS 参数。
        normalized = dict(row,client=dict(client,utls=dict(utls,enabled=True,fingerprint=fp)))
        old = dict(tls_data(s,s['domain']),id=row['id'])
        check(normalized==old or ('pending' in s and normalized==dict(tls_data(s,s['pending'][0]),id=row['id'])),
              '原 TLS 配置已手动修改，已停止。')
    # 旧版本更新中断，先核对面板，再按新版规则重选。
    if 'pending' in s and (s.get('pending_local')!=4 or not site_ok(s['pending'][0]) or listed(s['pending'][0])):
        pending = s.pop('pending')
        if row and normalized!=old:
            s['domain'],s['mode'] = pending
        commit(s)
    # 在写 API 前保存意图，断线后可以通过回读判断更新是否生效。
    if 'pending' not in s:
        s['pending'] = list(select_domain(s['ip'],s['domain'],state=s))
        s['pending_local'] = 4
        commit(s)
    new,mode = s['pending']
    check(site_ok(new),'新域名不符合名称规则。')
    if row:
        updated = dict(tls_data(s,new),id=row['id'])
        if row!=updated:
            api('save',dict(object='tls',action='edit',data=json.dumps(updated)))
            check(current()==updated,'域名或指纹回读失败，重新运行可核对实际配置。')
    changed = new!=s['domain']
    s.update(domain=new,mode=mode,ranking=4)
    s.pop('pending_local',None)
    del s['pending']
    commit(s)
    if saved_fp!=fp or (row and (panel_fp!=fp or not utls.get('enabled'))):
        print('   已同步浏览器指纹为 '+fp+'，请重新导入最新链接。')
    print('   已更换握手域名，请重新导入最新链接。' if changed else '   继续使用原握手域名。')

def configure(panel,s):
    api = panel.api
    panel.verify_only = s.get('completed',False)
    step('生成 REALITY 密钥并创建 TLS 配置')
    if 'private' not in s:
        keys = dict(x.split(': ',1) for x in api('keypairs?k=reality'))
        s['private'],s['pub'] = keys['PrivateKey'],keys['PublicKey']
        check(all(re.fullmatch('[A-Za-z0-9_-]{43}',v) for v in (s['private'],s['pub'])), '密钥生成失败。')
        commit(s)
    h, port, ip = s['domain'],s['port'],s['ip']
    wanted = tls_data(s,h)
    server = wanted['server']
    tls = panel.ensure('tls',wanted)
    check(tls['server']==server and tls['client']==wanted['client'],'TLS 配置已改变，停止以保护已有设置。')
    step('创建 VLESS 用户和 TCP 入站，绑定 Vision')
    user = dict(name=s['name'],uuid=s['uuid'],flow=FLOW)
    c = panel.ensure('clients',dict(name=s['name'],enable=True,config={'vless':user},inbounds=[],links=[]))
    def detail():
        return api('clients?id='+str(c['id']))['clients'][0]
    check(c['enable'] and detail()['config']['vless']==user, '用户配置已更改。')
    # 按实际出口 IP 决定监听地址；已有入站只读，沿用面板中的监听地址。
    inbound = dict(type='vless',enable=True,tag=s['tag'],listen='::' if ':' in ip else '0.0.0.0',listen_port=port,
                   tls_id=tls['id'],addrs=[dict(server=ip,server_port=port,remark='')],out_json={})
    row = panel.ensure('inbounds',inbound,str(c['id']))
    step('核对面板分享链接与 sing-box 配置')
    actual = detail()
    check(row['id'] in actual['inbounds'] and row['enable'] and row['tls_id']==tls['id'], '入站绑定异常。')
    configs = api('singbox-config').get('inbounds') or []
    item = next((x for x in configs if x['tag']==s['tag']),{})
    check(item.get('type')=='vless' and item.get('listen_port')==port and item.get('listen')==row.get('listen')
          and item.get('tls')==server and user in (item.get('users') or []), '内核配置与预期不一致。')
    link = next((v['uri'] for v in actual['links'] if v.get('type')=='local' and v.get('remark')==s['tag']),'')
    u = url.urlsplit(link)
    q = url.parse_qs(u.query)
    required = dict(type='tcp',security='reality',pbk=s['pub'],sid=s['sid'],flow=FLOW,sni=h,fp=fingerprint(s))
    check(u.scheme=='vless' and u.hostname==ip and u.port==port and u.username==s['uuid']
          and all(q.get(k)==[v] for k,v in required.items()), '分享链接参数校验失败。')
    check(url.unquote(u.fragment)==s['tag'], '客户端显示名与入站名称不一致。')
    q.setdefault('encryption',['none'])
    return url.urlunsplit(u._replace(query=url.urlencode(q,doseq=True),fragment=url.quote(s['tag'],safe='')))

def service_processes():
    if OPENRC:
        # supervise-daemon 的 PID 可能是监督进程。下方逐一核对实际程序和监听套接字。
        yield from Path('/proc').glob('[0-9]*')
    else:
        pid = subprocess.check_output(['systemctl','show','-p','MainPID','--value','s-ui'],text=True).strip()
        if pid.isdecimal() and int(pid)>0:
            yield Path('/proc')/pid

def is_loopback_hex(name, addr_hex):
    if name == 'tcp':
        return int(addr_hex, 16).to_bytes(4, sys.byteorder) == b'\x7f\x00\x00\x01'
    words = [int(addr_hex[i:i+8], 16).to_bytes(4, sys.byteorder) for i in range(0, 32, 8)]
    raw = b''.join(words)
    return raw in (b'\x00'*15 + b'\x01', b'\x00'*10 + b'\xff\xff\x7f\x00\x00\x01')

def process_owns_port(proc,port,local_only=False):
    try:
        if not (proc/'exe').samefile(BINARY):
            return False
        sockets = set()
        for f in (proc/'fd').iterdir():
            with contextlib.suppress(FileNotFoundError):
                sockets.add(os.readlink(f))
        found = False
        for name in ('tcp','tcp6'):
            table = proc/'net'/name
            if table.exists():
                for line in table.read_text().splitlines()[1:]:
                    cols = line.split()
                    addr_hex, port_hex = cols[1].split(':')
                    if cols[3]=='0A' and int(port_hex,16)==port and 'socket:['+cols[9]+']' in sockets:
                        if local_only and not is_loopback_hex(name, addr_hex):
                            return False
                        found = True
        return found
    except OSError:
        pass
    return False

def wait_port(port,local_only=False):
    for _ in range(40):
        if any(process_owns_port(p,port,local_only) for p in service_processes()):
            return
        time.sleep(0.5)
    hint = '本机 127.0.0.1 TCP ' if local_only else 'TCP '
    raise RuntimeError('S-UI 未按预期监听 '+hint+str(port)+'，请检查 '+SERVICE_HINT+'。')

def lock_panel_local(panel, s):
    cfg = panel.api('settings') or {}
    updates = {}
    # 仅在未配置 HTTPS 证书且监听为空（公网全网卡）时收敛到 127.0.0.1，保留用户手动设置。
    if not cfg.get('webListen') and not (cfg.get('webCertFile') and cfg.get('webKeyFile')):
        updates['webListen'] = '127.0.0.1'
    if not cfg.get('subListen') and not (cfg.get('subCertFile') and cfg.get('subKeyFile')):
        updates['subListen'] = '127.0.0.1'
    if updates:
        step('限制面板 2095 与订阅 2096 仅本机监听（127.0.0.1）')
        panel.api('save', {'object': 'settings', 'action': 'set', 'data': json.dumps(updates)})
        with contextlib.suppress(Exception):
            panel.api('logout')
        cmd = ['rc-service', 's-ui', 'restart'] if OPENRC else ['systemctl', 'restart', 's-ui']
        check(subprocess.run(cmd, stdout=subprocess.DEVNULL).returncode == 0,
              '重启 S-UI 失败，请检查 ' + SERVICE_HINT + '。')
        wait_port(2095, local_only='webListen' in updates or cfg.get('webListen') == '127.0.0.1')
        panel.api('login', {'user': s['username'], 'pass': s['password']})
        cfg = panel.api('settings') or {}
    if cfg.get('webListen') == '127.0.0.1':
        wait_port(2095, local_only=True)
    if cfg.get('subListen') == '127.0.0.1':
        sub_port = int(cfg.get('subPort') or 2096) if str(cfg.get('subPort') or '2096').isdecimal() else 2096
        wait_port(sub_port, local_only=True)
    return cfg.get('webListen') == '127.0.0.1'

def uninstall():
    import shutil, sqlite3
    step('核对本脚本的安装记录、服务和数据库')
    app = BINARY.parent
    db = app/'db'/'s-ui.db'
    unit = Path('/etc/init.d/s-ui' if OPENRC else '/etc/systemd/system/s-ui.service')
    menu = Path('/usr/bin/s-ui')
    for path in (BASE,STATE,app,BINARY,app/'db',db,unit,menu,BASE/'install.sh'):
        check(not path.is_symlink() and path.resolve()==path,'路径已重定向，停止卸载：'+str(path))
    check(STATE.is_file() and BINARY.is_file() and db.is_file() and unit.is_file(),
          '缺少安装记录、程序、数据库或服务文件，未执行卸载。')
    s = json.loads(STATE.read_text())
    expected_sha = s.get('install_sha') or (LEGACY_INSTALL_SHA if s.get('version')=='v1.7.1' else '')
    check(s.get('version') and s.get('uuid') and s.get('name') and
          expected_sha and hashlib.sha256((BASE/'install.sh').read_bytes()).hexdigest()==expected_sha and
          str(BINARY) in unit.read_text(),'服务与本脚本的安装记录不匹配。')
    with contextlib.closing(sqlite3.connect(db.as_uri()+'?mode=ro',uri=True)) as con:
        row = con.execute('SELECT config FROM clients WHERE name=?',(s['name'],)).fetchone()
        if s.get('completed'):
            check(row and json.loads(row[0]).get('vless',{}).get('uuid')==s['uuid'],
                  '数据库与本脚本创建的节点不匹配，已停止卸载。')
        else:
            check(s.get('username') and con.execute('SELECT 1 FROM users WHERE username=?',
                  (s['username'],)).fetchone(),'无法核对安装中的面板身份。')
    check(not app.is_mount() and not (app/'db').is_mount() and not BASE.is_mount(),
          '安装路径为挂载点，停止自动卸载。')
    def check_mounts():
        # 递归删除前排除子挂载和同一文件系统的绑定挂载。
        roots = tuple(str(p) for p in (app,BASE))
        for line in Path('/proc/self/mountinfo').read_bytes().splitlines():
            target = os.fsdecode(line.split()[4])
            check(not any(target==root or target.startswith(root+'/') for root in roots),
                  '安装目录内存在挂载点，停止卸载。')
    check_mounts()
    print('   将永久删除整个 S-UI 面板、所有节点和安装记录，不创建备份。')
    step('停止 S-UI 并取消开机启动')
    def run(*args):
        check(subprocess.run(args).returncode==0,'命令失败：'+' '.join(args))
    if OPENRC:
        if subprocess.run(STATUS,stdout=subprocess.DEVNULL).returncode==0:
            run('rc-service','s-ui','stop')
        if (Path('/etc/runlevels/default/s-ui').is_symlink() or Path('/etc/runlevels/default/s-ui').exists()):
            run('rc-update','del','s-ui','default')
    else:
        run('systemctl','disable','--now','s-ui.service')
    def running():
        for exe in Path('/proc').glob('[0-9]*/exe'):
            with contextlib.suppress(OSError):
                if exe.samefile(BINARY):
                    return True
        return False
    for _ in range(20):
        if not running():
            break
        time.sleep(0.5)
    check(not running(),'S-UI 进程未退出，未删除数据库。')
    check_mounts()
    step('永久删除面板数据、登录信息和安装记录')
    script = app/'s-ui.sh'
    if menu.is_file() and not script.is_symlink() and script.is_file() and menu.read_bytes()==script.read_bytes():
        menu.unlink()
    if OPENRC:
        log = Path('/var/log/s-ui.log')
        if not log.is_symlink() and log.is_file():
            log.unlink()
    if s.get('doc_sha'):
        for md in (INFO_MD,INFO_MD.with_name('S-UI-auto.md')):
            if (not md.is_symlink() and md.is_file() and md.stat().st_size<16384
                    and hashlib.sha256(md.read_bytes()).hexdigest()==s['doc_sha']):
                md.unlink()
    cleanup_legacy_docs(s)
    shutil.rmtree(app)
    unit.unlink()
    if not OPENRC:
        run('systemctl','daemon-reload')
        subprocess.run(['systemctl','reset-failed','s-ui.service'],
                       stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    shutil.rmtree(BASE)
    print('S-UI 已卸载，未创建备份。')

def main():
    check(sys.version_info >= (3,8), '需要 Python 3.8 或更新版本。')
    if STATE.is_file():
        saved = json.loads(STATE.read_text())
        check('editing' not in saved and saved.get('profile','1')=='1',
              '该节点已切换协议或修改尚未完成，请使用仓库中的交互版本管理。')
    if ACTION=='uninstall':
        return uninstall()
    check(ACTION=='install' or STATE.exists(),'没有可供更新的节点。')
    if STATE.exists():
        s = json.loads(STATE.read_text())
        check(s.get('version') and BINARY.is_file(),
              '上次安装未完成，请检查 /root/.sui-auto/ 和服务状态。')
        detected_ssh = detect_ssh_port()
        if detected_ssh!=22 or 'ssh_port' not in s:
            s['ssh_port'] = detected_ssh
        print('检测到安装记录。保留账号、密钥和指纹，核对面板与节点状态。')
    else:
        check(not LOG.exists(), '存在未处理的安装日志，已停止。')
        s = prepare()
    if 'username' not in s:
        credentials(s)
    step('确认服务归属，通过本机 API 登录')
    check(subprocess.run(STATUS,stdout=subprocess.DEVNULL).returncode==0,
          '服务未启动，请检查 '+SERVICE_HINT+'。')
    wait_port(2095)
    panel = Panel()
    panel.api('login',{'user':s['username'],'pass':s['password']})
    try:
        local_panel = lock_panel_local(panel, s)
        if (ACTION=='refresh' or 'pending' in s or s.get('ranking')!=4
                or s.get('fingerprint') not in FINGERPRINTS):
            step('重新筛选握手域名并更新原节点')
            refresh_domain(panel,s)
        link = configure(panel,s)
        wait_port(s['port'])
    finally:
        with contextlib.suppress(Exception):
            panel.api('logout')
    step('保存全部面板与节点信息')
    doc_path = save_info_md(s, link, local_panel)
    s['completed'] = True
    commit(s)
    print('\n本机配置和监听检查通过。全部信息已保存到 '+str(doc_path)+'（600，仅 root 可读写）。')
    if sys.stdout.isatty() or ENV('SSH_CONNECTION') or ENV('SUI_SHOW')=='1':
        print('\n'+doc_path.read_text(encoding='utf-8'))
    if local_panel:
        print('请在云安全组和主机防火墙放行节点 TCP '+str(s['port'])+
              '（2095/2096 仅监听 127.0.0.1，无需对外放行）。未修改防火墙，公网连通性需从客户端验证。')
    else:
        print('请在云安全组和主机防火墙放行节点 TCP '+str(s['port'])+
              '，限制管理端口 2095 和订阅端口 2096。未修改防火墙，公网连通性需从客户端验证。')

if __name__=='__main__':
    try:
        import fcntl
        lock_path = Path('/run/sui-auto.lock') if Path('/run').is_dir() else Path('/tmp/sui-auto.lock')
        check(not lock_path.is_symlink(),'锁文件路径异常。')
        with lock_path.open('a') as lock:
            try:
                fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError('另一个安装任务正在运行。')
            main()
    except Exception as e:
        msg = str(e) if isinstance(e,RuntimeError) else type(e).__name__
        print('失败（'+stage+'）：'+msg, file=sys.stderr)
        if STATE.exists():
            print('已保留 /root/.sui-auto/ 下的私有记录。请勿公开日志或状态文件。',file=sys.stderr)
        sys.exit(1)
PY
}
