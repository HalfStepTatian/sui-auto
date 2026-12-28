#!/usr/bin/env bash
# S-UI v1.7.1 | Alpine + OpenRC / Debian / Ubuntu | bash sui-auto.sh
# 可选：SUI_IP=公网IP SUI_PORT=8443 SUI_DOMAINS=域名1,域名2 bash sui-auto.sh
set -Eeuo pipefail
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export DEBIAN_FRONTEND=noninteractive SUI_LANG=en LC_ALL=C.UTF-8
unset SUI_DB_FOLDER SUI_DEBUG BASH_ENV
umask 077
die() { printf '错误：%s\n' "$*" >&2; exit 1; }
[[ $EUID == 0 ]] || die '需要 root 权限，请用 sudo bash sui-auto.sh。'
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
if ! command -v python3 >/dev/null || ! command -v curl >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    if [[ "$manager" == apk ]]; then
        (umask 022; apk add --no-cache python3 curl ca-certificates)
    else
        (umask 022; apt-get update -qq && apt-get install -y -qq python3 curl ca-certificates)
    fi
fi
exec python3 -I -u - <<'PY'
import concurrent.futures as futures
import contextlib, hashlib, http.cookiejar, io, ipaddress, json, os, re, secrets
import socket, ssl, subprocess, sys, time, urllib.parse as url, urllib.request as web
import uuid, zipfile
from pathlib import Path

BASE = Path('/root/.sui-auto')
STATE, LOG, RESULT = (BASE / n for n in ('state.json', 'installer.log', 'result.txt'))
ADMIN_MD = Path('/root/sui-admin.md')
PANEL = 'http://127.0.0.1:2095'
BINARY = Path('/usr/local/s-ui/sui')
VERSION = 'v1.7.1'
INSTALL_SHA = 'dd006096233be273514f476fcc804b17c158d9133de5192f86a61c80415abcdb'
FLOW = 'xtls-rprx-vision'
ENV = os.environ.get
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

def save_admin_md(s):
    content = ('# S-UI 面板登录信息\n\n'
               '- 面板地址（通过 SSH 隧道） ' + PANEL + '/app/\n'
               '- 管理账号 `' + s['username'] + '`\n'
               '- 管理密码 `' + s['password'] + '`\n\n'
               '在本地电脑运行以下命令，并保持连接。\n\n'
               '```bash\nssh -N -L 2095:127.0.0.1:2095 root@' + s['ip'] + '\n```\n\n'
               '请妥善保管此文件。手动修改密码后，此处记录不会自动更新。\n')
    # 只新建文件，保留用户已有的同名文档。进程 umask 为 077。
    payload = content.encode('utf-8')
    for path in (ADMIN_MD, ADMIN_MD.with_name('sui-admin-auto.md')):
        try:
            with path.open('xb') as f:
                path.chmod(0o600)
                f.write(payload)
        except FileExistsError:
            if (path.is_symlink() or not path.is_file() or path.stat().st_nlink != 1
                    or path.stat().st_size != len(payload) or path.read_bytes() != payload):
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
    # 只在首次安装时查询节点公网 IP，使用中文地名，不上传面板信息。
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

def hot_domains():
    raw = fetch('https://tranco-list.eu/top-1m.csv.zip', 24000000, 45)
    with zipfile.ZipFile(io.BytesIO(raw)) as z:
        info = z.getinfo('top-1m.csv')
        check(info.file_size < 80000000, '排名文件过大。')
        with z.open(info) as f:
            hot = set()
            for i in range(1,100001):
                n, name = f.readline(512).decode().strip().split(',',1)
                check(int(n) == i, '排名文件格式异常。')
                hot.add(name.lower())
            return hot

def domain_ok(h):
    return (h and len(h) <= 253 and '.' in h and h.split('.')[-1].isalpha()
            and all(re.fullmatch(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?', x) for x in h.split('.')))

def candidates(country, ipv6):
    manual = ENV('SUI_DOMAINS','').strip()
    if manual:
        hosts = list(dict.fromkeys(x.strip().lower() for x in manual.split(',')))
        check(1 <= len(hosts) <= 12 and all(map(domain_ok,hosts)), '请提供 1–12 个逗号分隔的域名，不带协议或端口。')
        return hosts, '指定候选'
    data = json.loads(fetch('https://archlinux.org/mirrors/status/json/', 4000000))
    try:
        hot = hot_domains()
        mode = '已排除 Tranco 前 10 万域名及其子域名'
    except Exception:
        hot = set()
        mode = '排名不可用，使用小众镜像候选，热度未验证'
    print('   ' + mode)
    local, other = [], []
    for m in data['urls']:
        if (not m.get('active') or m.get('protocol') != 'https' or
            not m.get('ipv6' if ipv6 else 'ipv4') or (m.get('completion_pct') or 0) < 0.97):
            continue
        h = url.urlsplit(m['url']).hostname
        if not domain_ok(h) or any('.'.join(h.split('.')[i:]) in hot for i in range(h.count('.'))):
            continue
        (local if country and m['country_code'] == country else other).append(h)
    for group in (local, other):
        secrets.SystemRandom().shuffle(group)
    return list(dict.fromkeys(local + other))[:12], mode

def select_domain(ip, country):
    hosts, mode = candidates(country, ':' in ip)
    ctx = ssl.create_default_context()
    ctx.minimum_version = ctx.maximum_version = ssl.TLSVersion.TLSv1_3
    ctx.set_alpn_protocols(['h2'])
    def sample(h):
        try:
            addrs = socket.getaddrinfo(h,443,type=socket.SOCK_STREAM)
            if not addrs or any(not public(a[4][0]) or a[4][0] == ip for a in addrs):
                return None
            dest = next(a[4][0] for a in addrs if (':' in a[4][0]) == (':' in ip))
            t = time.monotonic()
            with socket.create_connection((dest,443),timeout=3) as conn:
                with ctx.wrap_socket(conn,server_hostname=h) as tls:
                    if tls.selected_alpn_protocol() == 'h2':
                        return round(1000*(time.monotonic()-t),1), h
        except (OSError, ValueError, StopIteration):
            pass
    with futures.ThreadPoolExecutor(max_workers=4) as pool:
        good = sorted(filter(None, pool.map(sample, hosts)))
        for ms, h in good[:3]:
            again = sample(h)
            if again:
                print('   TLS 1.3 + h2 通过 %d/%d，选用 %s，握手 %.1f ms' %
                      (len(good),len(hosts),h,(ms+again[0])/2))
                return h, mode
    raise RuntimeError('没有合格的 HTTPS 站点。可设置 SUI_DOMAINS 后重试，尚未安装面板。')

def free_port(p, ipv6=False):
    try:
        with socket.socket(socket.AF_INET6 if ipv6 else socket.AF_INET) as sock:
            sock.bind(('::' if ipv6 else '0.0.0.0',p))
        return True
    except OSError:
        return False

def prepare():
    step('检查端口和出口 IP')
    check(all(free_port(p) for p in (2095,2096)), '默认端口 2095 或 2096 已占用。')
    ip, country = locate()
    country, tag = node_location(ip, country)
    ports = [int(ENV('SUI_PORT'))] if ENV('SUI_PORT') else [443,8443,2053,2083]
    port = next((p for p in ports if 1<=p<=65535 and p not in (2095,2096)
                 and free_port(p, ':' in ip)),None)
    check(port, '无可用节点端口，请指定空闲的 SUI_PORT。')
    print('   服务器 %s  节点名称 %s  TCP %d' % (ip,tag,port))
    step('选择 REALITY 握手域名')
    domain, mode = select_domain(ip,country)
    s = dict(version=VERSION, ip=ip, port=port, domain=domain, mode=mode,
             tag=tag, tls_name='VLESS-Reality-'+secrets.token_hex(3), name='u'+secrets.token_hex(12),
             uuid=str(uuid.uuid4()), sid=secrets.token_hex(8))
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
        raise RuntimeError('安装失败，查看 /root/.sui-auto/failed.log 后重试。')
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

def configure(panel,s,listen):
    api = panel.api
    panel.verify_only = s.get('completed',False)
    step('生成 REALITY 密钥并创建 TLS 配置')
    if 'private' not in s:
        keys = dict(x.split(': ',1) for x in api('keypairs?k=reality'))
        s['private'],s['pub'] = keys['PrivateKey'],keys['PublicKey']
        check(all(re.fullmatch('[A-Za-z0-9_-]{43}',v) for v in (s['private'],s['pub'])), '密钥生成失败。')
        commit(s)
    h, port, ip = s['domain'],s['port'],s['ip']
    reality = dict(enabled=True, handshake=dict(server=h,server_port=443),
                   private_key=s['private'],short_id=[s['sid']])
    server = dict(enabled=True,server_name=h,reality=reality)
    client = dict(utls=dict(enabled=True,fingerprint='chrome'),reality=dict(public_key=s['pub']))
    tls = panel.ensure('tls',dict(name=s.get('tls_name',s['tag']),server=server,client=client))
    check(tls['server']==server and tls['client']==client,'TLS 配置已改变，停止以保护已有设置。')
    step('创建 VLESS 用户和 TCP 入站，绑定 Vision')
    user = dict(name=s['name'],uuid=s['uuid'],flow=FLOW)
    c = panel.ensure('clients',dict(name=s['name'],enable=True,config={'vless':user},inbounds=[],links=[]))
    def detail():
        return api('clients?id='+str(c['id']))['clients'][0]
    check(c['enable'] and detail()['config']['vless']==user, '用户配置已更改。')
    inbound = dict(type='vless',enable=True,tag=s['tag'],listen=listen,listen_port=port,
                   tls_id=tls['id'],addrs=[dict(server=ip,server_port=port,remark='')],out_json={})
    row = panel.ensure('inbounds',inbound,str(c['id']))
    step('核对面板分享链接与 sing-box 配置')
    actual = detail()
    check(row['id'] in actual['inbounds'] and row['enable'] and row['tls_id']==tls['id'], '入站绑定异常。')
    configs = api('singbox-config').get('inbounds') or []
    item = next((x for x in configs if x['tag']==s['tag']),{})
    check(item.get('type')=='vless' and item.get('listen_port')==port and item.get('listen')==listen
          and item.get('tls')==server and user in (item.get('users') or []), '内核配置与预期不一致。')
    link = next((v['uri'] for v in actual['links'] if v.get('type')=='local' and v.get('remark')==s['tag']),'')
    u = url.urlsplit(link)
    q = url.parse_qs(u.query)
    required = dict(type='tcp',security='reality',pbk=s['pub'],sid=s['sid'],flow=FLOW,sni=h,fp='chrome')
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

def main():
    check(sys.version_info >= (3,8), '需要 Python 3.8 或更新版本。')
    if STATE.exists():
        s = json.loads(STATE.read_text())
        check(s['version']==VERSION and BINARY.is_file(), '上次安装未完成，请检查 /root/.sui-auto/ 和服务状态。')
        print('检测到本脚本的安装记录。保留现有配置，仅核对或续装未完成的节点。')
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
        link = configure(panel,s,'::' if ':' in s['ip'] else '0.0.0.0')
        wait_port(s['port'])
    finally:
        with contextlib.suppress(Exception):
            panel.api('logout')
    ip = s['ip']
    addr = '['+ip+']' if ':' in ip else ip
    summary = ('S-UI '+VERSION+' | VLESS + REALITY + Vision\n'
               '面板（SSH 隧道）  http://127.0.0.1:2095/app/\n'
               '本地隧道命令      ssh -N -L 2095:127.0.0.1:2095 root@'+ip+'\n'
               '管理账号          '+s['username']+'\n管理密码          '+s['password']+'\n'
               '入站及客户端名称  '+s['tag']+'\n'
               '节点              '+addr+':'+str(s['port'])+' TCP\n'
               '握手域名          '+s['domain']+'（'+s['mode']+'）\n'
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
    except Exception as e:
        msg = str(e) if isinstance(e,RuntimeError) else type(e).__name__
        print('失败（'+stage+'）：'+msg, file=sys.stderr)
        if STATE.exists():
            print('已保留 /root/.sui-auto/ 下的私有记录。请勿公开日志或状态文件。',file=sys.stderr)
        sys.exit(1)
PY
