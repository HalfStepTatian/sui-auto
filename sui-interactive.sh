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

def free_port(p, ipv6=False, kind='tcp'):
    try:
        with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET,socket.SOCK_DGRAM if kind=='udp' else socket.SOCK_STREAM) as sock:
            sock.bind(('::' if ipv6 else '0.0.0.0',p))
        return True
    except OSError:
        return False

import base64
PROFILES = {
    '1':'VLESS + REALITY + Vision','2':'VLESS + REALITY','3':'Trojan + REALITY','4':'AnyTLS + REALITY',
    '5':'Hysteria2','6':'TUIC v5','7':'Shadowsocks','8':'Hysteria v1',
    '9':'VMess + TLS','10':'Trojan + TLS','11':'VLESS + TLS','12':'AnyTLS + TLS',
    '13':'Naive + HTTPS','14':'Snell','15':'ShadowTLS v3',
    '16':'SOCKS5','17':'HTTP','18':'Mixed (SOCKS5 + HTTP)',
}
TYPES = dict(zip(PROFILES,'vless vless trojan anytls hysteria2 tuic shadowsocks hysteria vmess trojan vless anytls naive snell shadowtls socks http mixed'.split()))
REAL = {'1','2','3','4'}
CERT = {'5','6','8','9','10','11','12','13'}
UDP = {'5','6','8'}
PLAIN = {'16','17','18'}
METHODS = ['chacha20-ietf-poly1305','aes-256-gcm','2022-blake3-aes-256-gcm']

def nets(profile):
    return ('udp',) if profile in UDP else (('tcp','udp') if profile=='7' else ('tcp',))

def network(profile):
    return '/'.join(nets(profile)).upper()

def available(ip,profile,port,old=None):
    for kind in nets(profile):
        if old and port==old['port'] and kind in nets(old['profile']):
            continue
        if not free_port(port,':' in ip,kind):
            return False
    return True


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
    proto = TYPES[s['profile']]
    name = s['name']
    if proto in ('vless','vmess'):
        user = dict(name=name,uuid=s['uuid'])
        if s['profile']=='1':
            user['flow'] = FLOW
    else:
        password = s[proto+'_secret']
        if proto in ('naive','http','socks','mixed'):
            user = dict(username=name,password=password)
        elif proto=='hysteria':
            user = dict(name=name,auth_str=password)
        elif proto=='snell':
            user = dict(name=name,userkey=password)
        elif proto=='tuic':
            user = dict(name=name,uuid=s['uuid'],password=password)
        else:
            user = dict(name=name,password=password)
    return proto,user

def client_config(s):
    proto,user = protocol_user(s)
    return {k:user for k in (('mixed','socks','http') if proto=='mixed' else (proto,))}

def new_secret(s):
    proto = TYPES[s['profile']]
    if proto not in ('vmess','vless'):
        if proto=='shadowsocks':
            for field in ('shadowsocks_secret','ss_master'):
                s.setdefault(field,base64.b64encode(secrets.token_bytes(32)).decode())
        else:
            s.setdefault(proto+'_secret',secrets.token_hex(16 if proto=='snell' else 24))
    if proto=='snell':
        s.setdefault('snell_psk',secrets.token_hex(16))

def options(s):
    p = s['profile']
    if p=='7':
        method = s['method']
        data = dict(method=method)
        if method.startswith('2022'):
            data['password'] = s['ss_master']
        return data
    if p=='6':
        return dict(congestion_control=s['congestion'])
    if p=='8':
        return dict(up_mbps=s['up'],down_mbps=s['down'])
    if p=='13':
        return dict(network='tcp')
    if p=='14':
        return dict(version=s['snell_version'],psk=s['snell_psk'])
    if p=='15':
        return dict(version=3,handshake=dict(server=s['domain'],server_port=443),strict_mode=True)
    return {}

def choose_profile(current):
    for key,title in PROFILES.items():
        if key in ('1','5','9','14','16'):
            print('\n'+{'1':'REALITY','5':'QUIC 与 Shadowsocks','9':'使用 TLS 证书','14':'专用客户端','16':'基础代理（账号密码认证，传输未加密）'}[key])
        print('  %2s. %-26s %s%s' % (key,title,network(key),'  ← 当前选择' if key==current else ''))
    while True:
        profile = ask('协议编号 ['+current+']：') or current
        if profile in PROFILES:
            return profile
        print('请输入菜单中的编号。')

def choose_port(ip,profile,old=None):
    default = str(old['port'] if old else 443)
    while True:
        raw = ask('节点 '+network(profile)+' 端口 ['+default+']：') or default
        if re.fullmatch('[0-9]{1,5}',raw):
            port = int(raw)
            if 1<=port<=65535 and port not in (2095,2096) and available(ip,profile,port,old):
                return port
        print('端口不可用。请输入 1–65535 的空闲端口，避开 2095 和 2096。')

def settings(ip):
    print('\nS-UI 交互安装 · 回车使用默认值，q 退出')
    profile = choose_profile('1')
    return profile,choose_port(ip,profile)

def number(prompt,default,limit=65535):
    while True:
        v = ask(prompt+' ['+str(default)+']：') or str(default)
        if re.fullmatch('[0-9]{1,7}',v) and 1<=int(v)<=limit:
            return int(v)
        print('请输入 1 到 '+str(limit)+' 之间的整数。')

def certificate(s):
    print('TLS 需要本机证书。1. 已有证书和私钥  2. 由 S-UI 生成自签证书（客户端需支持固定公钥）')
    kind = number('证书方式',1 if s['profile']=='13' else 2,2)
    check(kind==1 or s['profile']!='13','Naive 需要受信任的域名证书，请选择已有证书。')
    if kind==2:
        default = 'node-'+secrets.token_hex(4)+'.invalid'
        h = ask('自签证书名称，留空自动生成：').lower() or default
        check(valid_hostname(h),'证书名称无效。')
        s.update(domain=h,mode='自签 TLS · 请核对证书公钥指纹',cert={'self':True})
    else:
        h = ask('证书对应的完整域名：').lower()
        check(valid_hostname(h),'域名无效。')
        cert = ask('完整证书链 PEM 绝对路径：')
        key = ask('私钥 PEM 绝对路径：')
        for f in (cert,key):
            check(Path(f).is_absolute() and Path(f).is_file(),'证书或私钥文件不存在。')
        try:
            server=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            server.load_cert_chain(cert,key,password=lambda:b'')
            # 在内存中验证证书链、域名及有效期，不向外发送私钥。
            a,b = ssl.MemoryBIO(),ssl.MemoryBIO()
            cli=ssl.create_default_context().wrap_bio(a,b,server_hostname=h)
            srv=server.wrap_bio(b,a,server_side=True)
            for _ in range(10):
                try:
                    cli.do_handshake()
                    break
                except ssl.SSLWantReadError:
                    with contextlib.suppress(ssl.SSLWantReadError):
                        srv.do_handshake()
            else:
                raise ValueError()
        except (OSError,ValueError) as e:
            raise RuntimeError('证书、信任链、域名或私钥验证失败，请检查 PEM 文件。') from e
        s.update(domain=h,mode='已有 TLS 证书',cert=dict(certificate_path=cert,key_path=key))

def set_options(s,old=None,country='',change=False):
    p=s['profile']
    same=old and old['profile']==p
    if p in REAL or p=='15':
        if not old or old['profile'] not in REAL|{'15'}:
            s['domain'],s['mode']=pick_domain(s['ip'],country)
        elif change:
            if ACTION=='refresh':
                s['domain'],s['mode']=pick_domain(s['ip'],exclude=old['domain'])
            else:
                while True:
                    h=ask('握手域名 [回车保留，a 自动，或输入域名]：').lower()
                    if not h or h==old['domain']:
                        break
                    try:
                        s['domain'],s['mode']=select_domain(s['ip'],old['domain'],manual='' if h=='a' else h)
                        break
                    except RuntimeError as e:
                        print(str(e))
        if p=='15':
            print('ShadowTLS v3 仅提供外层握手，需要另配内层协议和匹配的路由。')
    elif p in CERT:
        if not old or old['profile'] not in CERT or change or (p=='13' and s['cert'].get('self')):
            certificate(s)
    else:
        s.update(domain='',mode='不需要域名')
    if not same or change:
        if p=='7':
            for i,method in enumerate(METHODS,1):
                print('  %d. %s' % (i,method))
            s['method']=METHODS[number('加密方式',METHODS.index(s.get('method',METHODS[0]))+1,3)-1]
        elif p=='6':
            modes=['bbr','cubic','new_reno']
            s['congestion']=modes[number('拥塞控制 1.BBR 2.Cubic 3.New Reno',modes.index(s.get('congestion','bbr'))+1,3)-1]
        elif p=='8':
            for k,label in [('up','服务端上行 Mbps'),('down','服务端下行 Mbps')]:
                s[k]=number(label,s.get(k,100),1000000)
        elif p=='14':
            s['snell_version']=[6,5][number('Snell 版本 1.v6 2.v5',1 if s.get('snell_version',6)==6 else 2,2)-1]
        elif p in PLAIN:
            print('此协议使用随机账号密码，但连接未加密，仅应通过可信网络访问。')
            s['scope']='public' if ask('默认只监听本机。输入 PUBLIC 允许公网连接：')=='PUBLIC' else 'local'

def node_settings(s):
    fields=('profile','port','domain','mode','tls_name','method','snell_version','congestion','up','down','cert','scope')
    return {k:s.get(k) for k in fields if k in s}

def describe(s):
    p=s['profile']
    desc=s.get('domain') or s['mode']
    if p=='7': desc=s['method']
    if p=='14': desc='v'+str(s['snell_version'])
    if p=='6': desc+=' · '+s['congestion']
    if p=='8': desc+=' · %d/%d Mbps'%(s['up'],s['down'])
    if p in CERT: desc+=' · '+s['mode']
    if p in PLAIN: desc='仅本机' if s['scope']=='local' else '公网监听'
    return '%s  |  %s %d  |  %s' % (PROFILES[p],network(p),s['port'],desc)

def choose_changes(s,panel=None):
    print('\n当前节点  '+s['tag']+'  '+s['ip'])
    print('当前配置  '+describe(s))
    if ACTION=='refresh':
        check(s['profile'] in REAL|{'15'},'当前协议无需握手选站。请在主菜单选择 3 设置协议参数或证书。')
        option='3'
    else:
        print('\n  1. 切换协议     2. 修改端口     3. 域名、证书或协议参数')
        print('  4. 同时修改     5. 查看连接信息  7. 独立网络入站')
        if 'previous' in s:
            print('  6. 恢复上次配置  '+describe(s['previous']))
        print('  0. 退出         q 取消')
        while True:
            option=ask('选择操作 [0]：') or '0'
            if option in ('0','1','2','3','4','5','7') or (option=='6' and 'previous' in s):
                break
            print('请输入菜单中的编号。')
    if option=='0': return None
    if option=='7':
        auxiliary(panel,s)
        return None
    new = dict(s)
    if option=='5': return new
    if option=='6': new.update(s['previous'])
    if option in ('1','4'):
        new['profile']=choose_profile(s['profile'])
    if option in ('2','4') or (option=='1' and not available(s['ip'],new['profile'],s['port'],s)):
        new['port']=choose_port(s['ip'],new['profile'],s)
    if option in ('1','3','4'):
        set_options(new,s,change=option!='1')
    if node_settings(new)==node_settings(s):
        print('配置未变。')
        return None
    print('\n修改前  '+describe(s)+'\n修改后  '+describe(new))
    print('请核对安全组和防火墙。切换可能短暂中断连接，完成后需更新客户端。面板账号密码不变。')
    if ask('确认应用？[y/N]：').lower() not in ('y','yes'):
        print('已取消，未写入面板。')
        return None
    new_secret(new)
    return new


def node_listen(s,listen):
    if s['profile'] in PLAIN and s.get('scope')!='public':
        return '::1' if ':' in s['ip'] else '127.0.0.1'
    return listen

def address(s):
    return node_listen(s,s['ip'])

def inbound_data(s,listen,tid):
    data=dict(type=TYPES[s['profile']],enable=True,tag=s['tag'],listen=node_listen(s,listen),
              listen_port=s['port'],tls_id=tid,addrs=[dict(server=address(s),server_port=s['port'],remark='')])
    data.update(options(s))
    return data

def expected_tls(s):
    p=s['profile']
    if p in REAL:
        return tls_data(s,s['domain'])
    if p not in CERT:
        return None
    server=dict(enabled=True,server_name=s['domain'])
    cert=s['cert']
    if cert.get('self'):
        server.update(certificate=cert['certificate'],key=cert['key'])
    else:
        server.update(cert)
    if p in UDP or p=='13':
        server['alpn']=['hysteria'] if p=='8' else ['h2'] if p=='13' else ['h3']
    digest=hashlib.sha256(json.dumps(server,sort_keys=True).encode()).hexdigest()[:16]
    return dict(name='TLS-'+s['name']+'-'+digest,server=server,client={})

def tls_matches(s,row):
    wanted=expected_tls(s)
    if not wanted:
        return row is None
    if not row or row['server']!=wanted['server'] or row['name']!=wanted['name']:
        return False
    if s['profile'] in CERT and s['cert'].get('self'):
        pins=row['client'].get('certificate_public_key_sha256',[])
        return set(row['client'])=={'certificate_public_key_sha256'} and len(pins)==1 and len(pins[0])>=43
    return row['client']==wanted['client']

def material(panel,s):
    p=s['profile']
    if p in REAL and 'private' not in s:
        keys=dict(x.split(': ',1) for x in panel.api('keypairs?k=reality'))
        s['private'],s['pub']=keys['PrivateKey'],keys['PublicKey']
        check(all(re.fullmatch('[A-Za-z0-9_-]{43}',v) for v in (s['private'],s['pub'])),'密钥生成失败。')
    if p in CERT and s['cert'].get('self') and 'key' not in s['cert']:
        pem='\n'.join(panel.api('keypairs?k=tls&o='+url.quote(s['domain'])))
        parts=re.findall(r'-----BEGIN ([A-Z ]+)-----[\s\S]+?-----END \1-----',pem)
        check(len(parts)==2 and 'CERTIFICATE' in parts and any('PRIVATE KEY' in a for a in parts),'面板生成证书失败。')
        s['cert']=dict(self=True)
        for name in parts:
            body=re.search('-----BEGIN '+name+'-----[\\s\\S]+?-----END '+name+'-----',pem).group()
            s['cert']['certificate' if name=='CERTIFICATE' else 'key']=body.splitlines()

def tls_row(panel,s,create=False):
    wanted=expected_tls(s)
    if not wanted:
        return None
    rows=[t for t in panel.api('tls')['tls'] or [] if t['name']==wanted['name']]
    if not rows and create:
        panel.api('save',dict(object='tls',action='new',data=json.dumps(wanted)))
        return tls_row(panel,s)
    check(len(rows)==1 and tls_matches(s,rows[0]),'TLS 记录缺失或被手工修改，已停止。')
    return rows[0]

def edit_records(panel,old,new,listen,ids=None):
    def rows(kind):
        return panel.api(kind)[kind] or []
    def one(items):
        check(len(items)==1,'没有找到唯一的独占记录，已停止。')
        return items[0]
    all_in=rows('inbounds')
    ib=one([r for r in all_in if r['tag']==old['tag']])
    iid,tid=ib['id'],ib['tls_id']
    if tid:
        check([r['id'] for r in all_in if r['tls_id']==tid]==[iid] and
              not any(r.get('tls_id')==tid for r in rows('services')),'TLS 正在被其他服务使用。')
    client=one([c for c in rows('clients') if iid in (c.get('inbounds') or [])])
    cid=client['id']
    check(not ids or (ids[0]==iid and ids[-1]==cid),'原记录 ID 已更改。')
    detail=one(panel.api('clients?id='+str(cid))['clients'])
    check(detail['name']==old['name'] and detail['enable'] and detail['inbounds']==[iid],'客户端已修改或共享。')
    row=one(panel.api('inbounds?id='+str(iid))['inbounds'])
    choices=[old,new] if ids else [old]
    configs=[client_config(v) for v in choices]
    check(detail['config'] in configs+[dict(configs[0],**configs[-1]),dict(configs[-1],**configs[0])],
          '客户端凭据与记录不符。')
    current=one([t for t in rows('tls') if t['id']==tid]) if tid else None
    clean={k:v for k,v in row.items() if k!='out_json'}
    check(any(clean==dict(inbound_data(v,listen,tid),id=iid) and tls_matches(v,current) for v in choices),
          '入站或 TLS 包含手动修改，停止写入。')
    return [iid,tid,cid],detail,clean

def apply_records(panel,before,target,listen,ids):
    def save(kind,data):
        panel.api('save',dict(object=kind,action='edit',data=json.dumps(data)))
    (iid,tid,cid),client,row=edit_records(panel,before,target,listen,ids)
    tls=tls_row(panel,target,True)
    target_id=tls['id'] if tls else 0
    if target_id and target_id!=tid:
        check(not any(r.get('tls_id')==target_id for k in ('inbounds','services')
                      for r in panel.api(k)[k] or []),'目标 TLS 配置已被其他服务占用。')
    wanted=client_config(target)
    config=dict(client['config'],**wanted)
    if config!=client['config']:
        save('clients',dict(client,config=config))
    next_row=dict(inbound_data(target,listen,target_id),id=iid)
    if row!=next_row:
        save('inbounds',dict(next_row,out_json={}))
    if config!=wanted:
        client=panel.api('clients?id='+str(cid))['clients'][0]
        check(client['config']==config and client['inbounds']==[iid],'切换期间客户端已变化。')
        save('clients',dict(client,config=wanted))
    link=configure(panel,target,listen)
    wait_node(target)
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
    check(available(s['ip'],new['profile'],new['port'],s),'目标端口已被占用，保留原节点。')
    ids=edit_records(panel,s,new,listen)[0]
    material(panel,new)
    for key in new:
        if key.endswith('_secret') or key in ('private','pub','ss_master','snell_psk'):
            s[key]=new[key]
    if new['profile'] in REAL and (s['profile'] not in REAL or new['domain']!=s['domain']) and new.get('tls_name')==s.get('tls_name'):
        new['tls_name']='REALITY-'+secrets.token_hex(10)
    s.setdefault('tls_name',s['tag'])
    new.setdefault('tls_name',s['tls_name'])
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
    s = dict(version=VERSION, profile=profile, ip=ip, port=port, ranking=3,
             tag=tag,tls_name='Interactive-'+secrets.token_hex(8),name='u'+secrets.token_hex(12),
             uuid=str(uuid.uuid4()),sid=secrets.token_hex(8))
    set_options(s,country=country)
    print('   服务器 '+ip+'  节点 '+tag+'  '+describe(s))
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

def connection_info(s,actual,tls):
    p=s['profile']
    proto,user=protocol_user(s)
    links=[v['uri'] for v in actual.get('links') or [] if v.get('type')=='local' and v.get('remark')==s['tag']]
    if proto=='snell':
        return '手动配置 Snell v%d\n服务器 %s:%d\nPSK %s\nUserKey %s' % (
            s['snell_version'],s['ip'],s['port'],s['snell_psk'],user['userkey'])
    if proto=='shadowtls':
        return 'ShadowTLS v3 外层参数（需另配内层代理）\n'+json.dumps(dict(type=proto,version=3,
                server=s['ip'],server_port=s['port'],password=user['password'],
                tls=dict(enabled=True,server_name=s['domain'])),indent=2)
    if proto=='vmess':
        uri=next((l for l in links if l.startswith('vmess://')),'')
        obj=json.loads(base64.urlsafe_b64decode(uri[8:]+'==='))
        check(obj['id']==user['uuid'] and obj['add']==s['ip'] and int(obj['port'])==s['port']
              and obj['tls']=='tls' and obj.get('sni')==s['domain'],'VMess 链接回读失败。')
        selected=[uri]
    else:
        schemes={'shadowsocks':['ss'],'naive':['naive+https'],'socks':['socks5'],'mixed':['socks5','http']}.get(proto,[proto])
        selected=[]
        for scheme in schemes:
            uri=next((l for l in links if l.startswith(scheme+'://')),'')
            u=url.urlsplit(uri)
            check(u.hostname==address(s) and u.port==s['port'] and url.unquote(u.fragment)==s['tag'],'面板链接地址不匹配。')
            q=url.parse_qs(u.query)
            if proto=='shadowsocks':
                expected=s['method']+':'+(s['ss_master']+':' if s['method'].startswith('2022') else '')+user['password']
                valid=base64.urlsafe_b64decode(u.username+'===').decode()==expected
            elif proto=='hysteria':
                valid=q.get('auth')==[user['auth_str']]
            elif proto=='tuic' or 'username' in user:
                valid=u.username==user.get('uuid',user.get('username')) and u.password==user['password']
            else:
                valid=u.username==(user.get('uuid') or user.get('password'))
            check(valid,'面板链接认证信息不匹配。')
            if p in REAL:
                required=dict(security='reality',pbk=s['pub'],sid=s['sid'],sni=s['domain'],fp='chrome')
                if proto!='anytls': required['type']='tcp'
                check(all(q.get(k)==[v] for k,v in required.items()),'REALITY 链接参数不匹配。')
            if p in CERT:
                check(q.get('peer' if p=='13' else 'sni')==[s['domain']] and not q.get('insecure'),'证书域名不匹配。')
            if proto=='vless':
                check(q.get('flow',[])==([FLOW] if p=='1' else []),'Vision 状态不一致。')
                q.setdefault('encryption',['none'])
                uri=url.urlunsplit(u._replace(query=url.urlencode(q,doseq=True)))
            selected.append(uri)
    if p in CERT and s['cert'].get('self'):
        pins=tls['client']['certificate_public_key_sha256']
        out=dict(type=proto,tag=s['tag'],server=s['ip'],server_port=s['port'],
                 tls=dict(enabled=True,server_name=s['domain'],certificate_public_key_sha256=pins))
        out.update({k:v for k,v in user.items() if k!='name'})
        if 'alpn' in tls['server']: out['tls']['alpn']=tls['server']['alpn']
        if p in ('6','8'): out.update(options(s))
        selected.append('自签证书：请使用支持公钥固定的客户端。若链接未保留指纹，请使用以下 sing-box 出站配置，勿关闭验证。\n'+json.dumps(out,ensure_ascii=False,indent=2))
    return '\n'.join(selected)

def configure(panel,s,listen):
    api=panel.api
    panel.verify_only=s.get('completed',False)
    if not panel.verify_only:
        material(panel,s)
        commit(s)
    tls=tls_row(panel,s,not panel.verify_only)
    tid=tls['id'] if tls else 0
    step('核对 '+describe(s))
    proto,user=protocol_user(s)
    config=client_config(s)
    c=panel.ensure('clients',dict(name=s['name'],enable=True,config=config,inbounds=[],links=[]))
    def detail():
        return api('clients?id='+str(c['id']))['clients'][0]
    check(c['enable'] and detail()['config']==config,'用户配置已更改。')
    inbound=inbound_data(s,listen,tid)
    row=panel.ensure('inbounds',dict(inbound,out_json={}),str(c['id']))
    actual=detail()
    check(row['id'] in actual['inbounds'] and row['enable'] and row['tls_id']==tid,'入站绑定异常。')
    item=next((v for v in api('singbox-config').get('inbounds') or [] if v['tag']==s['tag']),{})
    check(all(item.get(k)==inbound[k] for k in ('type','listen_port','listen')) and
          item.get('tls')==(tls['server'] if tls else None) and user in (item.get('users') or [])
          and all(item.get(k)==v for k,v in options(s).items()),'内核配置与预期不一致。')
    return connection_info(s,actual,tls)


def service_processes():
    if OPENRC:
        # supervise-daemon 的 PID 可能是监督进程。下方逐一核对实际程序和监听套接字。
        yield from Path('/proc').glob('[0-9]*')
    else:
        pid = subprocess.check_output(['systemctl','show','-p','MainPID','--value','s-ui'],text=True).strip()
        if pid.isdecimal() and int(pid)>0:
            yield Path('/proc')/pid

def process_owns_port(proc,port,kind='tcp'):
    try:
        if not (proc/'exe').samefile(BINARY):
            return False
        sockets = set()
        for f in (proc/'fd').iterdir():
            with contextlib.suppress(FileNotFoundError):
                sockets.add(os.readlink(f))
        for name in (kind,kind+'6'):
            table = proc/'net'/name
            if table.exists():
                for line in table.read_text().splitlines()[1:]:
                    cols = line.split()
                    if cols[3]==('0A' if kind=='tcp' else '07') and int(cols[1].split(':')[1],16)==port and 'socket:['+cols[9]+']' in sockets:
                        return True
    except OSError:
        pass
    return False

def wait_node(s):
    for kind in nets(s['profile']):
        wait_port(s['port'],kind)

def wait_port(port,kind='tcp'):
    for _ in range(40):
        if any(process_owns_port(p,port,kind) for p in service_processes()):
            return
        time.sleep(0.5)
    raise RuntimeError('S-UI 未监听 '+kind.upper()+' '+str(port)+'，请检查 '+SERVICE_HINT+'。')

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
            s.setdefault('profile','1')
            proto,user=protocol_user(s)
            check(row and json.loads(row[0]).get(proto)==user,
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

def cloud_token():
    import getpass,warnings
    with warnings.catch_warnings():
        warnings.simplefilter("error",getpass.GetPassWarning)
        token=getpass.getpass('Cloudflare Tunnel 令牌（隐藏输入）：').strip()
    check(token and token!='q' and not any(c.isspace() for c in token),'未提供有效令牌。')
    return token

def auxiliary(panel,s):
    print('独立入站不替换当前节点，不生成客户端。以后请在面板中管理或删除。')
    print('1. Direct   2. TUN   3. Redirect   4. TProxy   5. Cloudflared')
    n=ask('选择类型 [0 退出]：')
    if n in ('','0'): return
    check(n in ('1','2','3','4','5'),'编号无效。')
    proto=('direct','tun','redirect','tproxy','cloudflared')[int(n)-1]
    default='sui-'+proto+'-'+secrets.token_hex(3)
    tag=ask('入站名称 ['+default+']：') or default
    check(re.fullmatch(r'[A-Za-z0-9_.-]{1,63}',tag),'名称请使用英文、数字、点、下划线或短横线。')
    def find():
        return [r for r in panel.api('inbounds')['inbounds'] or [] if r['tag']==tag]
    check(not find(),'入站名称已存在。')
    fields=dict(type=proto,tag=tag,tls_id=0,addrs=[],out_json={})
    if proto=='tun':
        print('需 /dev/net/tun 和网络管理权限。不会开启自动路由，请自行配置路由。')
        iface=ask('接口名称 [suitun0]：') or 'suitun0'
        check(re.fullmatch(r'[A-Za-z0-9_-]{1,15}',iface) and not os.path.exists('/sys/class/net/'+iface),'接口名称无效或已存在。')
        addr=str(ipaddress.ip_interface(ask('接口地址 CIDR [172.30.0.1/30]：') or '172.30.0.1/30'))
        fields.update(interface_name=iface,address=[addr],stack='system',auto_route=False,mtu=1500)
    elif proto=='cloudflared':
        fields.update(protocol=('auto','quic','http2')[number('传输 1 自动  2 QUIC  3 HTTP/2',1,3)-1],token=cloud_token())
        print('令牌将保存在本地面板。启用后将连接 Cloudflare，请先核对隧道和访问权限。')
    else:
        kind='tcp'
        if proto!='redirect':
            kind=('tcp','udp')[number('网络 1 TCP  2 UDP',1,2)-1]
            fields.update(network=kind)
        port=number('本机监听端口',10800+int(n))
        check(port not in (2095,2096) and free_port(port,False,kind),'监听端口不可用。')
        fields.update(listen='127.0.0.1',listen_port=port)
        if proto=='direct':
            host=ask('转发到域名或 IP：').lower()
            try: host=str(ipaddress.ip_address(host))
            except ValueError: check(valid_hostname(host),'目标地址无效。')
            fields.update(override_address=host,override_port=number('目标端口',443))
        else:
            print('透明代理需要 Linux 权限及配套转发规则。脚本不会更改路由或防火墙。')
    fields['enable']=ask('创建后立即启用？[y/N]：').lower()=='y'
    print('即将新增',json.dumps({k:v for k,v in fields.items() if k not in ('token','out_json','addrs','tls_id')}))
    if ask('确认创建？[y/N]：').lower()!='y': return
    check(not find(),'入站名称已存在。')
    panel.api('save',dict(object='inbounds',action='new',data=json.dumps(fields),initUsers=''))
    rows=find()
    check(len(rows)==1,'请在面板核实新增入站。')
    item=panel.api('inbounds?id='+str(rows[0]['id']))['inbounds'][0]
    check(all(item.get(k)==fields[k] for k in ('tag','type','enable')),'请在面板核实入站状态。')
    print('已创建独立入站',tag,'已启用' if fields['enable'] else '未启用')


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
            wait_node(s)
        else:
            check(s['profile'] not in REAL or (s.get('private') and s.get('pub')),'原节点密钥缺失，已停止。')
            link = configure(panel,s,listen)
            new = choose_changes(s,panel)
            if new is None:
                return
            if new!=s:
                step('更新原节点并验证')
                link = edit_node(panel,s,new,listen)
            else:
                wait_node(s)
    finally:
        with contextlib.suppress(Exception):
            panel.api('logout')
    ip = s['ip']
    summary = ('S-UI '+VERSION+' | '+PROFILES[s['profile']]+'\n'
               '面板地址          '+panel_url(s)+'\n'
               '管理账号          '+s['username']+'\n管理密码          '+s['password']+'\n'
               '入站及客户端名称  '+s['tag']+'\n'
               '节点地址          '+address(s)+'\n'
               '节点参数          '+describe(s)+'\n'
               '连接信息\n'+link+'\n')
    write(RESULT,summary)
    s['completed'] = True
    commit(s)
    print('\n本机配置和监听检查通过。凭据和链接保存在 '+str(RESULT)+'（600）。')
    if sys.stdout.isatty() or ENV('SSH_CONNECTION') or ENV('SUI_SHOW')=='1':
        print(summary)
    print(('仅监听本机，请勿开放此端口' if address(s)!=ip else '请在云安全组和主机防火墙放行节点 '+network(s['profile'])+' '+str(s['port']))+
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
