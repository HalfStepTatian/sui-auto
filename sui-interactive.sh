#!/usr/bin/env bash
# S-UI v1.7.1 | Alpine + OpenRC / Debian / Ubuntu | bash sui-interactive.sh
# 首次运行交互安装，已有一键版或交互版则管理原节点。通过 /dev/tty 读取输入。
# bash sui-interactive.sh --refresh-domain  重新筛选已安装节点的域名
# bash sui-interactive.sh --uninstall       停止并卸载，备份至 /root
# 先读完整个命令块，防止管道传输中断后执行残缺脚本。
{
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive SUI_LANG=en LC_ALL=C.UTF-8
unset SUI_DB_FOLDER SUI_DEBUG BASH_ENV
umask 077
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || die '需要 root 权限，请用 sudo bash sui-interactive.sh。'
case "${1:-}" in
    ''|--install) export SUI_ACTION=install ;;
    refresh|--refresh-domain) export SUI_ACTION=refresh ;;
    uninstall|--uninstall) export SUI_ACTION=uninstall ;;
    *) die '用法：bash sui-interactive.sh [--install|--refresh-domain|--uninstall]' ;;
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
export SUI_STATE_DIR=/root/.sui-interactive
for dir in /root/.sui-auto /root/.sui-interactive; do
    [[ ! -L "$dir" && ! -L "$dir/state.json" ]] || die '状态路径不能是符号链接。'
done
if [[ -f /root/.sui-auto/state.json ]]; then
    [[ ! -f /root/.sui-interactive/state.json ]] || die '存在两份安装记录，请先确认当前面板所属。'
    export SUI_STATE_DIR=/root/.sui-auto
fi
if [[ "$SUI_ACTION" != install ]]; then
    [[ -f "$SUI_STATE_DIR/state.json" ]] || die '找不到一键版或交互版的安装记录。'
fi
mkdir -p "$SUI_STATE_DIR"
chmod 700 "$SUI_STATE_DIR"
if [[ ! -f "$SUI_STATE_DIR/state.json" && ! -f "$SUI_STATE_DIR/installer.log" ]]; then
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
import contextlib, hashlib, http.cookiejar, ipaddress, json, os, re, secrets
import socket, ssl, subprocess, sys, time, urllib.parse as url, urllib.request as web
import http.client, html.parser, unicodedata
import uuid, functools
from pathlib import Path

BASE = Path(os.environ.get('SUI_STATE_DIR','/root/.sui-interactive'))
STATE, LOG, RESULT = (BASE / n for n in ('state.json', 'installer.log', 'result.txt'))
ADMIN_MD = Path('/root/sui-admin.md')
PANEL = 'http://127.0.0.1:2095'
BINARY = Path('/usr/local/s-ui/sui')
VERSION = 'v1.7.1'
INSTALL_SHA = 'dd006096233be273514f476fcc804b17c158d9133de5192f86a61c80415abcdb'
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

def admin_markdown(s):
    return ('# S-UI 面板登录信息\n\n'
            '- 面板地址 '+panel_url(s)+'\n'
            '- 管理账号 `' + s['username'] + '`\n'
            '- 管理密码 `' + s['password'] + '`\n\n'
            '默认 HTTP 未加密，请通过可信网络访问，限制管理端口来源。\n'
            '请妥善保管此文件。手动修改密码后，此处记录不会自动更新。\n').encode('utf-8')

def legacy_admin_markdown(s):
    content = ('# S-UI 面板登录信息\n\n'
               '- 面板地址（通过 SSH 隧道） ' + PANEL + '/app/\n'
               '- 管理账号 `' + s['username'] + '`\n'
               '- 管理密码 `' + s['password'] + '`\n\n'
               '在本地电脑运行以下命令，并保持连接。\n\n'
               '```bash\nssh -N -L 2095:127.0.0.1:2095 root@' + s['ip'] + '\n```\n\n'
               '请妥善保管此文件。手动修改密码后，此处记录不会自动更新。\n')
    return content.encode('utf-8')

def save_admin_md(s):
    # 仅迁移与旧版模板和当前凭据完全一致的文档。
    payload = admin_markdown(s)
    legacy = legacy_admin_markdown(s)
    for path in (ADMIN_MD, ADMIN_MD.with_name('sui-admin-auto.md')):
        try:
            with path.open('xb') as f:
                path.chmod(0o600)
                f.write(payload)
        except FileExistsError:
            if (path.is_symlink() or not path.is_file() or path.stat().st_nlink != 1
                    or path.stat().st_size not in (len(payload),len(legacy))):
                continue
            old = path.read_bytes()
            if old == legacy:
                import tempfile
                with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:
                    f.write(payload)
                os.replace(f.name,path)
            elif old != payload:
                continue
            path.chmod(0o600)
        print('面板登录信息已保存到 '+str(path)+'（600，仅 root 可读写）。')
        return
    raise RuntimeError('登录信息文件重名，已保留原文件。请检查 /root/sui-admin*.md。')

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
    a = ipaddress.ip_address(addr)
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

# NetAPI 区域排名 https://netapi.com/ (CC BY 4.0)，按地区截取前 20 并筛选。
# 仅使用无地区后缀的常见通用域名。主站和同站跳转共享一个地区排名。
ROOT_RE = re.compile(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.(?:com|org|net|store|games?|shop|online|app|tech|global|info|xyz|media|news|cloud|digital|world|live|video)')
REGIONAL = re.compile(r'hongkong|taiwan|china|japan|tokyo|singapore|korea|london|america|australia|canada|europe|germany|france|malaysia|brazil|india|russia|thailand|vietnam|indonesia|newyork|shanghai|beijing|macau|macao|asia|(?:^|-)(?:[a-z]{2}|usa|uk|nyc|hkg|aus|eng|emea|apac)(?:-|$)|^(?:hk|tw|jp|sg|kr|cn|nyc)(?=[a-z0-9])')
UNSUITABLE = re.compile(r'apple|icloud|itunes|macintosh|^me$|^mac$|iphone|ipad|intel|samsung|porn|xxx|xhamster|xvideos|xnxx|hentai|onlyfans|casino|betting|gambl|paypal|bank|crypto|wallet|^xn--')
def root_of(host):
    return '.'.join(host.split('.')[-2:])

def site_ok(host):
    base = root_of(host)
    label = base.split('.')[0]
    return (ROOT_RE.fullmatch(base) and not REGIONAL.search(label) and
            not UNSUITABLE.search(label) and host in (base,'www.'+base,'store.'+base,'shop.'+base,
                                                     'play.'+base,'games.'+base,'download.'+base))

def ranked_sites(country):
    check(re.fullmatch('[A-Z]{2}',country or ''),'无法识别 VPS 所属地区，未使用全球榜代替。')
    address = 'https://netapi.com/top-websites/'+country.lower()+'/download/'
    print('   地区综合前 20 名 · '+country+' · NetAPI https://netapi.com/ (CC BY 4.0)')
    try:
        lines = fetch(address,262144,18).decode('utf-8-sig').splitlines()
        if lines[0]!='NetAPI_Rank_'+country+',Domain' or len(lines)<21:
            raise ValueError()
        ranks = {}
        for i,line in enumerate(lines[1:21],1):
            n,h = line.lower().split(',')
            if n!=str(i) or h in ranks or not re.fullmatch(r'[a-z0-9.-]{3,253}',h):
                raise ValueError()
            ranks[h] = i
    except Exception as e:
        raise RuntimeError(country+' 地区榜下载或校验失败，不使用其他地区或固定名单。') from e
    return ranks

# 名称只影响检查次序，实际类别由首页正文和链接决定。
GAME_HINT = re.compile(r'game|gaming|steam|playstation|xbox|nintendo|blizzard|roblox|minecraft|epic|gog$|itch$|ubisoft|battle|fortnite|netease|hoyoverse|garena|^ea$')
OTHER_HINT = re.compile(r'shop|store|mall|market|auto|motor|cars?|amazon|ebay|etsy|alibaba|taobao|walmart|huawei|bestbuy|target|rakuten|shopee')
# 每次运行下载一次。清单只作为数据处理，下载失败时不放宽筛选。
@functools.lru_cache(maxsize=1)
def blocked_domains():
    address = 'https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/gfw.txt'
    try:
        data = fetch(address,2097152,18).decode('ascii').lower().splitlines()
        entries = frozenset(line.strip() for line in data if line.strip())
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
    hosts = [h for h in ranks if h==root_of(h) and site_ok(h)
             and h!=root_of(exclude) and not listed(h)]
    print('   排除品牌、地区标识和 GFWList 命中项后剩余 %d 个候选。' % len(hosts))
    check(hosts,'地区前 20 名中没有符合域名规则的网站。')
    def priority(h):
        label = h.split('.')[0]
        return 0 if GAME_HINT.search(label) else 1 if OTHER_HINT.search(label) else 2
    return sorted(hosts,key=priority),ranks

# 只读 HTML 正文，不执行网页脚本，不请求页面内的图片或其他资源。
class Homepage(html.parser.HTMLParser):
    ignored = {'script','style','template','noscript','svg','iframe','canvas','head'}
    def __init__(self):
        super().__init__()
        self.skip = []
        self.title = []
        self.body = []
        self.in_title = self.in_body = self.redirect = False
        self.links = self.features = 0
        self.actions = []
        self.scripts = []
        self.primary_urls = []
        self.action = None

    def handle_starttag(self,tag,attrs):
        if tag=='meta' and (dict(attrs).get('http-equiv') or '').lower()=='refresh':
            self.redirect = True
        if tag in ('link','meta'):
            a = dict(attrs)
            if tag=='link' and 'canonical' in (a.get('rel') or '').lower().split():
                self.primary_urls.append(a.get('href') or '')
            if tag=='meta' and (a.get('property') or '').lower()=='og:url':
                self.primary_urls.append(a.get('content') or '')
        if tag=='title' and not self.in_body:
            self.in_title = True
        if tag in self.ignored:
            self.skip.append(tag)
        if tag=='body':
            self.in_body = True
        if self.in_body and not self.skip:
            if tag=='a' and dict(attrs).get('href'):
                self.links += 1
            if tag in ('a','button'):
                self.action = []
                attrs = dict(attrs)
                if tag=='button' or attrs.get('href'):
                    self.actions.append(self.action)
                    self.action.extend([attrs.get('aria-label') or '',attrs.get('title') or ''])
            if tag in ('img','picture','h1','h2','article','video','main','button'):
                self.features += 1

    def handle_endtag(self,tag):
        if tag=='title':
            self.in_title = False
        if tag in ('a','button'):
            self.action = None
        if tag=='body':
            self.in_body = False
        if self.skip and tag==self.skip[-1]:
            self.skip.pop()

    def handle_data(self,data):
        if self.skip and self.skip[-1]=='script':
            self.scripts.append(data)
        if self.in_title:
            self.title.append(data)
        elif self.in_body and not self.skip:
            self.body.append(data)
            if self.action is not None:
                self.action.append(data)

GAME = r'\b(?:video games?|games?|gaming|gameplay|multiplayer|playstation|xbox|nintendo|gamers?|jeux|spiele|juegos|jogos|videogiochi|игры)\b|游戏|遊戲|ゲーム|게임'
DOWNLOAD = r'\b(?:download|install|preload|télécharger|descargar|herunterladen|baixar|скачать)\b|下载|下載|安装|安裝|ダウンロード|インストール|다운로드|설치'
SHOP = r'\b(?:shopping cart|add to (?:cart|bag|basket)|checkout|buy now|shop now|best sellers|free shipping|shopping bag)\b|购物车|購物車|立即购买|立即購買|カート|장바구니'
CAR = r'\b(?:cars?|automotive|automobiles?|supercars?|hypercars?|megacars?|vehicles?|roadsters?|horsepower|sedan|suv|automobili)\b|汽车|汽車|跑车|跑車|自動車'
ORDER = ('游戏下载','游戏','购物','汽车介绍','其他内容站')
BAD_TITLE = (r'index of|directory listing|parent directory|apache2? (?:test|default)|welcome to nginx|'
             r'just a moment|attention required|access denied|forbidden|captcha|are you (?:a )?(?:human|robot)|'
             r'robot check|verif(?:y|ication)|checking your browser|security check|enable javascript|'
             r'not found|error|bad gateway|request blocked|unavailable|coming soon|domain for sale|'
             r'parking page|parked domain|sign in|log in|login|验证码|人机验证|拒绝访问|域名出售|目录索引|'
             r'\b(?:401|403|404|429|500|502|503)\b')

def classify(html,host=''):
    parsed = Homepage()
    parsed.feed(html)
    # 不执行页面脚本。保守排除内联导航和指向地区页的主链接。
    for js in parsed.scripts:
        if re.search(r'\blocation\s*(?:\.\s*(?:href|pathname)\s*)?=(?!=)|'
                     r'\blocation\s*\.\s*(?:assign|replace)\s*\(|'
                     r'(?:geo|country|locale|region)[_-]?redirect|redirect[_-]?(?:byip|country|locale|region)',js,re.I):
            return None
    if host:
        for link in parsed.primary_urls:
            target = url.urlsplit(url.urljoin('https://'+host+'/',link))
            if (not target.hostname or root_of(target.hostname)!=root_of(host) or
                    not site_ok(target.hostname) or target.path not in ('','/') or target.query):
                return None
    title = ' '.join(''.join(parsed.title).split())
    title = ''.join(c for c in title if not unicodedata.category(c).startswith('C'))
    text = ' '.join(' '.join(parsed.body).split())
    if (parsed.redirect or not 2<=len(title)<=240 or len(text)<180 or
            parsed.links<2 or parsed.features<1 or re.search(BAD_TITLE,title,re.I)):
        return None
    if re.search(r'parent directory|verify (?:that )?you are human|enable javascript and cookies|'
                 r'checking (?:your )?browser|domain (?:name )?(?:is )?for sale|buy this domain|'
                 r'unusual traffic|please complete the security check|人机验证|域名出售',text[:1800],re.I):
        return None
    if re.search(r'\b(?:casino|porn|xxx|betting|adult videos|gambling|sportsbook)\b|博彩|色情|赌场|賭場',title+' '+text[:1600],re.I):
        return None
    # 只有游戏主题和可见安装/下载操作同时存在才列为首选。
    strong = re.search(GAME,title,re.I) or len(re.findall(GAME,text,re.I))>=2
    if strong and any(re.search(DOWNLOAD,' '.join(a),re.I) and
                      not re.search(r'wallpaper|press kit|pdf|browser|extension|manual|catalog|壁纸|手册', ' '.join(a),re.I)
                      for a in parsed.actions):
        category = ORDER[0]
    elif re.search(SHOP,text,re.I):
        category = '购物'
    elif strong:
        category = '游戏'
    elif re.search(CAR,title+' '+text,re.I):
        category = '汽车介绍'
    else:
        category = '其他内容站'
    return category,title[:88]

def redirect_target(base,host,path,location):
    u = url.urlsplit(url.urljoin('https://'+host+path,location))
    if (u.scheme!='https' or not u.hostname or u.username is not None or u.port not in (None,443)
            or root_of(u.hostname)!=base or not site_ok(u.hostname) or u.query or u.fragment
            or u.path not in ('','/') or host!=base or u.hostname==host
            or not re.fullmatch(r'(?:https:)?//[a-zA-Z0-9.-]+(?::443)?/?',location)):
        return None
    return u.hostname,'/'

def read_homepage(host,addr,ctx,path):
    # 仅允许主域名一次跳到同站通用子域的根路径，最终首页必须直接返回 200。
    with socket.create_connection((addr,443),timeout=4) as sock:
        with ctx.wrap_socket(sock,server_hostname=host) as tls:
            tls.sendall(('GET '+path+' HTTP/1.1\r\nHost: '+host+'\r\nAccept: text/html\r\n'
                         'Accept-Encoding: identity\r\nUser-Agent: sui-interactive/1.0 (homepage check)\r\n'
                         'Connection: close\r\n\r\n').encode('ascii'))
            with http.client.HTTPResponse(tls) as response:
                response.begin()
                if response.status in (301,302,303,307,308):
                    return None,response.getheader('Location')
                if (response.status!=200 or response.headers.get_content_type()!='text/html' or
                        response.getheader('Content-Encoding','identity').lower()!='identity' or
                        response.getheader('Refresh') is not None):
                    return None,None
                data = bytearray()
                deadline = time.monotonic()+5
                while len(data)<512*1024:
                    remaining = deadline-time.monotonic()
                    if remaining<=0:
                        break
                    tls.settimeout(remaining)
                    chunk = response.read1(min(32768,512*1024-len(data)))
                    if not chunk:
                        break
                    data.extend(chunk)
                return classify(data.decode('utf-8','replace'),host),None

def fastest(hosts,visit,sample):
    with futures.ThreadPoolExecutor(max_workers=4) as pool:
        valid = []
        # 首轮优先核对游戏候选。游戏下载站通过复测即可提前结束。
        def choose(priority):
            group = sorted(v for v in valid if v[0]==priority)
            for i in range(0,len(group),3):
                checks = group[i:i+3]
                scores = []
                for (_,ms,h,title,path),again in zip(checks,pool.map(sample,[v[2] for v in checks])):
                    if again:
                        scores.append(((ms+again[0])/2,h,title,path))
                if scores:
                    avg,h,title,path = min(scores)
                    print('   TLS 1.3 + h2，两次平均握手 %.1f ms' % avg)
                    return h,ORDER[priority],title,path
        for offset in range(0,len(hosts),4):
            batch = hosts[offset:offset+4]
            print('   核对首页 %d–%d / %d' % (offset+1,offset+len(batch),len(hosts)))
            valid.extend(filter(None,pool.map(visit,batch)))
            winner = choose(0)
            if winner:
                return winner
            valid = [v for v in valid if v[0]!=0]
        for priority in range(1,len(ORDER)):
            winner = choose(priority)
            if winner:
                return winner
    raise RuntimeError('本次当地前 20 名候选均未通过网页和握手复测，未修改配置。请稍后重试。')

def select_domain(ip,exclude='',country='',manual=''):
    if not manual and not country:
        country,_ = node_location(ip,'')
        if not country:
            current,cc = locate()
            if current==ip:
                country = cc
    if not manual:
        hosts,ranks = candidates(country,exclude)
    ctx = ssl.create_default_context()
    ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(['h2'])
    webctx = ssl.create_default_context()
    webctx.minimum_version = ssl.TLSVersion.TLSv1_2
    webctx.set_alpn_protocols(['http/1.1'])
    def resolve(h):
        addrs = socket.getaddrinfo(h,443,type=socket.SOCK_STREAM)
        if not addrs or any(not public(a[4][0]) or a[4][0] == ip for a in addrs):
            raise ValueError('address')
        return next(a[4][0] for a in addrs if (':' in a[4][0]) == (':' in ip))
    def sample(h,dest=None):
        try:
            dest = dest or resolve(h)
            t = time.monotonic()
            with socket.create_connection((dest,443),timeout=3) as conn:
                with ctx.wrap_socket(conn,server_hostname=h) as tls:
                    if tls.selected_alpn_protocol() == 'h2':
                        return round(1000*(time.monotonic()-t),1),h,dest
        except (OSError,ValueError,StopIteration):
            pass
    if manual:
        check(valid_hostname(manual),'请输入完整域名，不含协议、端口或路径。')
        check(manual!=exclude,'请填写与当前域名不同的域名。')
        first = sample(manual)
        check(first and sample(manual),'域名未通过公网地址、证书、TLS 1.3 和 HTTP/2 检查。')
        return manual,'手动指定 · https://'+manual+'/'
    def visit(base):
        h,path = base,'/'
        seen = set()
        try:
            for _ in range(3):
                if (h,path) in seen or listed(h):
                    return None
                seen.add((h,path))
                addr = resolve(h)
                page,location = read_homepage(h,addr,webctx,path)
                if page:
                    first = sample(h,addr)
                    if not first:
                        return None
                    category,title = page
                    return ORDER.index(category),first[0],h,title,path
                target = redirect_target(base,h,path,location) if location else None
                if not target:
                    return None
                h,path = target
        except (OSError,ValueError,StopIteration,http.client.HTTPException,AssertionError):
            return None
    h,category,title,path = fastest(hosts,visit,sample)
    mode = '%s | %s | NetAPI %s 综合第 %d 名（%s） | https://%s%s' % (
        category,title,country,ranks[root_of(h)],root_of(h),h,path)
    print('   '+mode)
    return h,mode

def free_port(p, ipv6=False):
    try:
        with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET) as sock:
            sock.bind(('::' if ipv6 else '0.0.0.0',p))
        return True
    except OSError:
        return False

PROFILES = {'1':'VLESS + REALITY + Vision','2':'VLESS + REALITY','3':'Trojan + REALITY','4':'AnyTLS + REALITY'}

def ask(prompt):
    try:
        with open('/dev/tty','r',encoding='utf-8') as tty:
            print(prompt,end='',flush=True)
            line = tty.readline()
    except OSError as e:
        raise RuntimeError('需要交互终端。请在 SSH 终端执行，远程命令可使用 ssh -t。') from e
    check(line!='','终端输入已关闭，操作取消。')
    value = line.strip()
    check(value.lower()!='q','已取消。')
    return value

def valid_hostname(h):
    return (len(h)<=253 and '.' in h and re.fullmatch(r'[a-z]{2,63}',h.split('.')[-1])
            and all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?',part)
                    for part in h.split('.')))

def protocol_user(s):
    profile = s['profile']
    if profile in ('3','4'):
        proto = 'trojan' if profile=='3' else 'anytls'
        return proto,dict(name=s['name'],password=s[proto+'_secret'])
    user = dict(name=s['name'],uuid=s['uuid'])
    if profile=='1':
        user['flow'] = FLOW
    return 'vless',user

def new_secret(s):
    for key,field in [('3','trojan_secret'),('4','anytls_secret')]:
        if s['profile']==key and field not in s:
            s[field] = secrets.token_hex(24)

def choose_profile(current):
    for key,title in PROFILES.items():
        print('  '+key+'. '+title+('  ← 当前选择' if key==current else ''))
    print('  1、2 使用 VLESS，3、4 使用独立的节点密码。请确认客户端支持所选 REALITY 组合。')
    while True:
        profile = ask('协议编号 ['+current+']：') or current
        if profile in PROFILES:
            return profile
        print('请输入菜单中的编号。')

def choose_port(ip,current=None):
    default = str(current or 443)
    while True:
        raw = ask('节点 TCP 端口 ['+default+']：') or default
        if re.fullmatch('[0-9]{1,5}',raw):
            port = int(raw)
            if port==current or (1<=port<=65535 and port not in (2095,2096) and free_port(port,':' in ip)):
                return port
        print('端口不可用。请输入 1–65535 的空闲端口，避开 2095 和 2096。')

def settings(ip):
    print('\nS-UI 交互安装 · 回车使用默认值，q 退出')
    return choose_profile('1'),choose_port(ip)

def node_settings(s):
    return {k:s[k] for k in ('profile','port','domain','mode')}

def describe(s):
    return '%s  |  TCP %d  |  %s' % (PROFILES[s['profile']],s['port'],s['domain'])

def choose_changes(s):
    print('\n当前节点  '+s['tag']+'  '+s['ip'])
    print('当前配置  '+describe(s))
    if ACTION=='refresh':
        option = '3'
    else:
        print('\n  1. 切换协议     2. 修改端口     3. 更换域名')
        print('  4. 同时修改     5. 查看当前导入链接')
        if 'previous' in s:
            print('  6. 恢复上次配置  '+describe(s['previous']))
        print('  0. 退出         修改时回车保留原值，q 取消')
        while True:
            option = ask('选择操作 [0]：') or '0'
            if option in ('0','1','2','3','4','5') or (option=='6' and 'previous' in s):
                break
            print('请输入菜单中的编号。')
    if option=='0':
        return None
    new = dict(s)
    if option=='5':
        return new
    if option=='6':
        new.update(s['previous'])
    if option in ('1','4'):
        new['profile'] = choose_profile(s['profile'])
    if option in ('2','4'):
        new['port'] = choose_port(s['ip'],s['port'])
    if option in ('3','4'):
        if ACTION=='refresh':
            new['domain'],new['mode'] = pick_domain(s['ip'],exclude=s['domain'])
        else:
            while True:
                h = ask('握手域名 [回车保留，a 自动筛选，或直接输入域名]：').lower()
                if not h or h==s['domain']:
                    break
                try:
                    new['domain'],new['mode'] = select_domain(s['ip'],s['domain'],manual='' if h=='a' else h)
                    break
                except RuntimeError as e:
                    print(str(e))
    if node_settings(new)==node_settings(s):
        print('配置未变。')
        return None
    print('\n修改前  '+describe(s)+'\n修改后  '+describe(new))
    if new['port']!=s['port']:
        print('请先在安全组和防火墙放行新端口。')
    print('节点连接可能短暂中断，修改后请重新导入链接。面板账号和密码保持不变。')
    if ask('确认应用？[y/N]：').lower() not in ('y','yes'):
        print('已取消，未写入面板。')
        return None
    new_secret(new)
    return new

def edit_records(panel,old,new,listen,ids=None):
    # 只接管原脚本独占的入站、客户端和 TLS。中断恢复时也只接受已知的过渡状态。
    def rows(kind):
        return panel.api(kind)[kind] or []
    def one(items):
        check(len(items)==1,'找不到唯一的脚本记录，未覆盖面板中的修改。')
        return items[0]
    inbounds = rows('inbounds')
    inbound = one([r for r in inbounds if r['tag']==old['tag']])
    iid,tid = inbound['id'],inbound['tls_id']
    check([r['id'] for r in inbounds if r.get('tls_id')==tid]==[iid] and
          not any(r.get('tls_id')==tid for r in rows('services')),'TLS 正在被其他入站或服务使用。')
    client = one([c for c in rows('clients') if iid in (c.get('inbounds') or [])])
    cid = client['id']
    current = [iid,tid,cid]
    check(ids is None or ids==current,'面板记录 ID 已改变，停止写入。')
    detail = one(panel.api('clients?id='+str(cid))['clients'])
    check(detail['name']==old['name'] and detail['enable'] and detail['inbounds']==[iid],
          '客户端被禁用、改名或由多个入站共享。')
    tls = one([t for t in rows('tls') if t['id']==tid])
    row = one(panel.api('inbounds?id='+str(iid))['inbounds'])
    def inbound_data(s):
        return dict(id=iid,type=protocol_user(s)[0],enable=True,tag=s['tag'],listen=listen,
                    listen_port=s['port'],tls_id=tid,
                    addrs=[dict(server=s['ip'],server_port=s['port'],remark='')])
    choices = [old,new] if ids else [old]
    cfgs = [dict([protocol_user(v)]) for v in choices]
    check(detail['config'] in cfgs+[dict(cfgs[0],**cfgs[-1]),dict(cfgs[-1],**cfgs[0])],
          '客户端协议或凭据已在面板改动，停止写入。')
    check(tls in [dict(tls_data(v,v['domain']),id=tid) for v in choices],
          'TLS 配置与记录不符，停止写入。')
    check({k:v for k,v in row.items() if k!='out_json'} in [inbound_data(v) for v in choices],
          '入站包含其他设置，停止写入。')
    return current,detail,row,tls

def apply_records(panel,before,target,listen,ids):
    def save(kind,data):
        panel.api('save',dict(object=kind,action='edit',data=json.dumps(data)))
    (iid,tid,cid),client,row,tls = edit_records(panel,before,target,listen,ids)
    proto,user = protocol_user(target)
    # 先补齐目标凭据，再切换原入站，最后清理旧协议。
    config = dict(client['config'])
    if config.get(proto)!=user:
        config[proto] = user
        save('clients',dict(client,config=config))
    updated = dict(tls_data(target,target['domain']),id=tid)
    if tls!=updated:
        save('tls',updated)
    if row['type']!=proto or row['listen_port']!=target['port']:
        save('inbounds',dict(row,type=proto,listen_port=target['port'],out_json={},
                             addrs=[dict(server=target['ip'],server_port=target['port'],remark='')]))
    if len(config)>1:
        client = panel.api('clients?id='+str(cid))['clients'][0]
        check(client['config']==config and client['inbounds']==[iid],'切换期间客户端已变化。')
        save('clients',dict(client,config={proto:user}))
    link = configure(panel,target,listen)
    wait_port(target['port'])
    return link

def recover_edit(panel,s,listen):
    pending = s['editing']
    original = dict(s)
    del original['editing']
    expected = dict(original,**pending['target'])
    link = apply_records(panel,expected,original,listen,pending['ids'])
    commit(original)
    s.clear()
    s.update(original)
    print('已回读并恢复修改前的配置。')
    return link

def edit_node(panel,s,new,listen):
    if new['port']!=s['port']:
        check(free_port(new['port'],':' in s['ip']),'目标端口已被占用，保留原节点。')
    ids = edit_records(panel,s,new,listen)[0]
    for key in ('trojan_secret','anytls_secret'):
        if key in new:
            s[key] = new[key]
    new['previous'] = node_settings(s)
    s['editing'] = dict(target=node_settings(new),ids=ids)
    commit(s)
    try:
        link = apply_records(panel,s,new,listen,ids)
        commit(new)
    except (Exception,KeyboardInterrupt) as error:
        try:
            recover_edit(panel,s,listen)
        except (Exception,KeyboardInterrupt) as recovery:
            raise RuntimeError('更新未完成且未能确认回退。请重新运行交互版以恢复，勿卸载或删除状态文件。') from recovery
        raise RuntimeError('更新未完成，已恢复原配置。'+(str(error) if isinstance(error,RuntimeError) else type(error).__name__)) from error
    s.clear()
    s.update(new)
    print('已更新原节点，面板账号和密码未修改。请重新导入最新链接。')
    return link


def pick_domain(ip,country='',exclude=''):
    while True:
        h = ask('REALITY 握手域名 [回车自动筛选]：').lower()
        if h.endswith('.') and len(h)>1:
            h = h[:-1]
        try:
            return select_domain(ip,exclude,country,h)
        except RuntimeError as e:
            print(str(e))
            print('请填写域名、回车重试自动筛选，或输入 q 退出。')

def prepare():
    step('检查端口和出口 IP')
    check(all(free_port(p) for p in (2095,2096)), '默认端口 2095 或 2096 已占用。')
    ip, country = locate()
    country, tag = node_location(ip, country)
    profile,port = settings(ip)
    print('   服务器 %s  节点名称 %s  TCP %d  %s' % (ip,tag,port,PROFILES[profile]))
    step('选择 REALITY 握手域名')
    domain, mode = pick_domain(ip,country)
    print('   已选域名 '+domain)
    s = dict(version=VERSION, profile=profile, ip=ip, port=port, domain=domain, mode=mode, ranking=3,
             tag=tag, tls_name='Interactive-Reality-'+secrets.token_hex(3), name='u'+secrets.token_hex(12),
             uuid=str(uuid.uuid4()), sid=secrets.token_hex(8))
    new_secret(s)
    step('校验官方安装脚本并采用默认设置安装 S-UI '+VERSION)
    code = fetch('https://raw.githubusercontent.com/alireza0/s-ui/'+VERSION+'/install.sh', 200000)
    check(hashlib.sha256(code).hexdigest() == INSTALL_SHA, '安装脚本 SHA-256 不匹配，已停止。')
    installer = BASE/'install.sh'
    installer.write_bytes(code)
    commit(s)
    with LOG.open('xb') as log:
        # 私有目录和日志保持 0700/0600，系统软件包使用常规 umask。
        proc = subprocess.run(['bash','-c','umask 022; exec bash "$@"','sui',str(installer),VERSION],
                              input=b'n\n', stdout=log, stderr=subprocess.STDOUT)
    if not BINARY.exists():
        LOG.replace(BASE/'failed.log')
        STATE.unlink()
        raise RuntimeError('安装失败，查看 /root/.sui-interactive/failed.log 后重试。')
    return s

def credentials(s):
    text = re.sub(rb'\x1b\[[0-9;]*m', b'', LOG.read_bytes()).decode('utf-8','replace')
    for k,n in [('username',8),('password',24)]:
        matches = re.findall(r'(?m)^'+k+r':([a-zA-Z0-9+/]{'+str(n)+r'})\r?$',text)
        check(len(matches)==1, '未找到唯一的首次安装凭据，请检查 '+str(LOG)+'。')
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
        with self.http.open(req,timeout=18) as r:
            body = json.load(r)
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

def tls_data(s,h):
    reality = dict(enabled=True, handshake=dict(server=h,server_port=443),
                   private_key=s['private'],short_id=[s['sid']])
    server = dict(enabled=True,server_name=h,reality=reality)
    client = dict(utls=dict(enabled=True,fingerprint='chrome'),reality=dict(public_key=s['pub']))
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
    if row:
        users = [x['tag'] for x in api('inbounds')['inbounds'] or [] if x['tls_id']==row['id']]
        shared = any(x.get('tls_id')==row['id'] for x in api('services')['services'] or [])
        check(not shared and (users==[s['tag']] or (not users and not s.get('completed'))),
              '该 TLS 配置正在被其他入站或服务使用，已停止。')
        old = dict(tls_data(s,s['domain']),id=row['id'])
        check(row==old or ('pending' in s and row==dict(tls_data(s,s['pending'][0]),id=row['id'])),
              '原 TLS 配置已手动修改，已停止。')
    # 在写 API 前保存意图，断线后可以通过回读判断更新是否生效。
    if 'pending' not in s:
        s['pending'] = list(pick_domain(s['ip'],exclude=s['domain']))
        commit(s)
    new,mode = s['pending']
    check(valid_hostname(new),'新域名不符合名称规则。')
    if row:
        updated = dict(tls_data(s,new),id=row['id'])
        if row!=updated:
            api('save',dict(object='tls',action='edit',data=json.dumps(updated)))
            check(current()==updated,'新域名回读失败，重新运行可核对实际配置。')
    changed = new!=s['domain']
    s.update(domain=new,mode=mode,ranking=3)
    del s['pending']
    commit(s)
    print('   已更换握手域名，请重新导入最新链接。' if changed else '   复测后继续使用原握手域名。')

def configure(panel,s,listen):
    api = panel.api
    panel.verify_only = s.get('completed',False)
    step('核对 REALITY 密钥和 TLS 配置' if panel.verify_only else '生成 REALITY 密钥并创建 TLS 配置')
    if 'private' not in s:
        check(not panel.verify_only,'原密钥记录缺失，停止修改。')
        keys = dict(x.split(': ',1) for x in api('keypairs?k=reality'))
        s['private'],s['pub'] = keys['PrivateKey'],keys['PublicKey']
        check(all(re.fullmatch('[A-Za-z0-9_-]{43}',v) for v in (s['private'],s['pub'])), '密钥生成失败。')
        commit(s)
    h, port, ip = s['domain'],s['port'],s['ip']
    wanted = tls_data(s,h)
    server = wanted['server']
    tls = panel.ensure('tls',wanted)
    check(tls['server']==server and tls['client']==wanted['client'],'TLS 配置已改变，停止以保护已有设置。')
    profile = s['profile']
    step('核对 '+PROFILES[profile]+' 用户和 TCP 入站')
    proto,user = protocol_user(s)
    identity = user.get('uuid') or user['password']
    c = panel.ensure('clients',dict(name=s['name'],enable=True,config={proto:user},inbounds=[],links=[]))
    def detail():
        return api('clients?id='+str(c['id']))['clients'][0]
    check(c['enable'] and detail()['config'][proto]==user, '用户配置已更改。')
    inbound = dict(type=proto,enable=True,tag=s['tag'],listen=listen,listen_port=port,
                   tls_id=tls['id'],addrs=[dict(server=ip,server_port=port,remark='')],out_json={})
    row = panel.ensure('inbounds',inbound,str(c['id']))
    step('核对面板分享链接与 sing-box 配置')
    actual = detail()
    check(row['id'] in actual['inbounds'] and row['enable'] and row['tls_id']==tls['id'], '入站绑定异常。')
    configs = api('singbox-config').get('inbounds') or []
    item = next((x for x in configs if x['tag']==s['tag']),{})
    check(item.get('type')==proto and item.get('listen_port')==port and item.get('listen')==listen
          and item.get('tls')==server and user in (item.get('users') or []), '内核配置与预期不一致。')
    link = next((v['uri'] for v in actual['links'] if v.get('type')=='local' and v.get('remark')==s['tag']),'')
    u = url.urlsplit(link)
    q = url.parse_qs(u.query)
    required = dict(type='tcp',security='reality',pbk=s['pub'],sid=s['sid'],sni=h,fp='chrome')
    if proto=='anytls':
        required.pop('type')
    if profile=='1':
        required['flow'] = FLOW
    else:
        check(not q.get('flow'),'分享链接中存在意外的 Vision 参数。')
    check(u.scheme==proto and u.hostname==ip and u.port==port and u.username==identity
          and all(q.get(k)==[v] for k,v in required.items()), '分享链接参数校验失败。')
    check(url.unquote(u.fragment)==s['tag'], '客户端显示名与入站名称不一致。')
    if proto=='vless':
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

def process_owns_port(proc,port):
    try:
        if not (proc/'exe').samefile(BINARY):
            return False
        sockets = set()
        for f in (proc/'fd').iterdir():
            with contextlib.suppress(FileNotFoundError):
                sockets.add(os.readlink(f))
        for name in ('tcp','tcp6'):
            table = proc/'net'/name
            if table.exists():
                for line in table.read_text().splitlines()[1:]:
                    cols = line.split()
                    if cols[3]=='0A' and int(cols[1].split(':')[1],16)==port and 'socket:['+cols[9]+']' in sockets:
                        return True
    except OSError:
        pass
    return False

def wait_port(port):
    for _ in range(40):
        if any(process_owns_port(p,port) for p in service_processes()):
            return
        time.sleep(0.5)
    raise RuntimeError('S-UI 未监听 TCP '+str(port)+'，请检查 '+SERVICE_HINT+'。')

def uninstall():
    import shutil, sqlite3, tempfile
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
    check(s.get('version')==VERSION and s.get('uuid') and s.get('name') and
          hashlib.sha256((BASE/'install.sh').read_bytes()).hexdigest()==INSTALL_SHA and
          str(BINARY) in unit.read_text(),'服务与本脚本的安装记录不匹配。')
    with contextlib.closing(sqlite3.connect(db.as_uri()+'?mode=ro',uri=True)) as con:
        row = con.execute('SELECT config FROM clients WHERE name=?',(s['name'],)).fetchone()
        if s.get('completed'):
            proto = {'3':'trojan','4':'anytls'}.get(s.get('profile'),'vless')
            field = 'uuid' if proto=='vless' else 'password'
            secret = s.get('uuid' if proto=='vless' else proto+'_secret')
            check(row and secret and json.loads(row[0]).get(proto,{}).get(field)==secret,
                  '数据库与本脚本创建的节点不匹配，已停止卸载。')
        else:
            check(s.get('username') and con.execute('SELECT 1 FROM users WHERE username=?',
                  (s['username'],)).fetchone(),'无法核对安装中的面板身份。')
    check(not app.is_mount() and not (app/'db').is_mount() and not BASE.is_mount(),
          '安装路径为挂载点，停止自动卸载。')
    backup = Path(tempfile.mkdtemp(prefix='sui-backup-'+time.strftime('%Y%m%d-%H%M%S-'),dir=str(BASE.parent)))
    backup.chmod(0o700)
    print('   备份目录：'+str(backup))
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
    check(not running(),'S-UI 进程未退出，未移动数据库。')
    step('归档面板数据、登录信息和安装记录')
    def archive(path,filename):
        shutil.move(str(path),str(backup/filename))
    # 保留数据库和自定义文件，仅移除官方可执行文件。
    archive(unit,'openrc-s-ui' if OPENRC else 's-ui.service')
    if not OPENRC:
        run('systemctl','daemon-reload')
    if menu.is_file() and (app/'s-ui.sh').is_file() and menu.read_bytes()==(app/'s-ui.sh').read_bytes():
        archive(menu,'s-ui-menu.sh')
    if OPENRC:
        log = Path('/var/log/s-ui.log')
        if not log.is_symlink() and log.is_file():
            archive(log,'s-ui.log')
    if s.get('username') and s.get('password'):
        for md in (ADMIN_MD,ADMIN_MD.with_name('sui-admin-auto.md')):
            if not md.is_symlink() and md.is_file() and md.stat().st_size<4096 and md.read_bytes() in (admin_markdown(s),legacy_admin_markdown(s)):
                archive(md,md.name)
    archive(app,'panel')
    archive(BASE,'installer')
    (backup/'panel'/'sui').unlink()
    print('S-UI 已卸载。数据库和凭据备份在 '+str(backup)+'（仅 root 可访问）。')

def main():
    check(sys.version_info >= (3,8), '需要 Python 3.8 或更新版本。')
    if ACTION=='uninstall':
        check('editing' not in json.loads(STATE.read_text()),'请先运行交互版恢复未完成的修改。')
        return uninstall()
    check(ACTION=='install' or STATE.exists(),'没有可供更新的节点。')
    if STATE.exists():
        s = json.loads(STATE.read_text())
        check(s['version']==VERSION and BINARY.is_file(), '上次安装未完成，请检查 '+str(BASE)+' 和服务状态。')
        s.setdefault('profile','1')
        check(s['profile'] in PROFILES,'不支持此安装记录中的协议。')
        print('已识别'+('一键版本' if BASE.name=='.sui-auto' else '交互版本')+'，使用现有面板和账号。')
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
        step('保存已验证的面板登录信息')
        save_admin_md(s)
        listen = '::' if ':' in s['ip'] else '0.0.0.0'
        if 'editing' in s:
            step('恢复被中断的修改')
            link = recover_edit(panel,s,listen)
        elif 'pending' in s or not s.get('completed'):
            if 'pending' in s:
                refresh_domain(panel,s)
            link = configure(panel,s,listen)
            wait_port(s['port'])
        else:
            check(s.get('private') and s.get('pub'),'原节点密钥缺失，已停止。')
            link = configure(panel,s,listen)
            new = choose_changes(s)
            if new is None:
                return
            if new!=s:
                step('更新原节点并验证')
                link = edit_node(panel,s,new,listen)
            else:
                wait_port(s['port'])
    finally:
        with contextlib.suppress(Exception):
            panel.api('logout')
    ip = s['ip']
    summary = ('S-UI '+VERSION+' | '+PROFILES[s['profile']]+'\n'
               '面板地址          '+panel_url(s)+'\n'
               '管理账号          '+s['username']+'\n管理密码          '+s['password']+'\n'
               '入站及客户端名称  '+s['tag']+'\n'
               '节点              '+('['+ip+']' if ':' in ip else ip)+':'+str(s['port'])+' TCP\n'
               '握手网站          https://'+s['domain']+'/\n'
               '网站内容          '+s['mode']+'\n'
               '客户端导入链接\n'+link+'\n')
    write(RESULT,summary)
    s['completed'] = True
    commit(s)
    print('\n本机配置和监听检查通过。凭据和链接保存在 '+str(RESULT)+'（600）。')
    if sys.stdout.isatty() or ENV('SSH_CONNECTION') or ENV('SUI_SHOW')=='1':
        print(summary)
    print('请在云安全组和主机防火墙放行节点 TCP '+str(s['port'])+
          '，限制管理端口 2095 和订阅端口 2096。未修改防火墙，公网连通性需从客户端验证。')

if __name__=='__main__':
    try:
        import fcntl
        with (BASE/'lock').open('a') as lock:
            try:
                fcntl.flock(lock,fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise RuntimeError('另一个安装任务正在运行。')
            main()
    except KeyboardInterrupt:
        sys.exit('已取消。')
    except Exception as e:
        msg = str(e) if isinstance(e,RuntimeError) else type(e).__name__
        print('失败（'+stage+'）：'+msg, file=sys.stderr)
        if STATE.exists():
            print('已保留 '+str(BASE)+' 下的私有记录。请勿公开日志或状态文件。',file=sys.stderr)
        sys.exit(1)
PY
}
