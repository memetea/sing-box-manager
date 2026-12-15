#!/usr/bin/env bash
# sing-box Manager 2.0.20 — native deployment, dedicated VPS, systemd.
set -Eeuo pipefail
umask 077
export LC_ALL=C
D=/etc/sing-box-manager
BIN=/usr/local/lib/sing-box-manager
N=/etc/nginx/sing-box-manager
WEB=/var/www/sing-box-manager
BACK=/var/backups/sing-box-manager
SELF=/usr/local/sbin/sing-box-manager
SELF_URL=https://raw.githubusercontent.com/memetea/sing-box-manager/main/sing-box-manager.sh
MANAGER_VERSION=2.0.20
C=$D/config.json
S=$D/state.json
UNIT=sing-box-manager-proxy.service
PANEL=sing-box-manager-panel.service
PANEL_DROPIN=/etc/systemd/system/$PANEL.d/90-on-demand.conf
WEBAPI=sing-box-manager-web.service
WEBJOB=sing-box-manager-web-action.service
WEB_SOCKET=/run/sing-box-manager-web/api.sock
TIMER=sing-box-manager-renew.timer
TRAFFIC=sing-box-manager-traffic.service
PROFILE_WEB=/var/www/sing-box-manager-profiles
HOOK=/etc/letsencrypt/renewal-hooks/deploy/91-sing-box-manager
SYS=/etc/sysctl.d/99-sing-box-manager.conf
PROTO=(trojan hysteria2 anytls)
fail(){ echo "ERROR: $*" >&2; exit 1; }
log(){ printf '\n==> %s\n' "$*" >&2; }
warn(){ echo "WARNING: $*" >&2; }
trap 'echo "ERROR at line $LINENO. Inspect journal and managed files; partial install may remain." >&2' ERR
usage(){ cat <<'EOF'
sing-box-manager v2.0.20
  install [domain email] [version]    (fresh VPS only)
  status | start | stop | restart | logs
  client [info|outbounds|refresh]
  client <full|tun|mixed>  (core 1.14+, Rule/Global/Direct, adaptive remote IPv6)
  client ipv6 [status|test|auto|on|off]
    Rule domestic DNS / Direct DNS / VPS bootstrap: IPv4 only.
    Proxied DNS in Global or Rule: auto by default.
    auto: probe VPS IPv6 HTTPS on refresh; on/off: persistent manual override.
    test: probe only; status: show last generated policy. No proxy restart.
  update [version] | rollback [version] | versions
  self-update [--check|--force]     (manager script only, no service restart)
    --check: fetch and validate upstream, report version, do not install.
    --force: allow changed contents at the same version; never downgrade.
  self-rollback                     (restore previous manager script)
  --version                         (manager version)
  password [trojan|hysteria2|anytls|all] [--prompt|--random|PASSWORD]
    No protocol or all alone: prompt for a shared password.
    Single protocol alone: random (unchanged); --prompt: hidden input (blank=random).
    all updates every protocol, including disabled ones.
  port <protocol> <port> | protocol <protocol> <on|off>
  panel info|refresh|open [minutes]|close
    start=open; stop=close; password=open (new temporary password).
    Default 15 minutes; allowed 1-120. No boot startup.
    Dynamic web dashboard by default. PANEL_STATIC=1 panel open for static fallback.
  subscription on|off|rotate|info  (legacy Shadowrocket, default account)
  user init | list | add NAME | disable NAME | enable NAME | password NAME
    init: migrate legacy account without changing passwords; enable local API and collector.
    Named users have separate random credentials; disable revokes proxy and profile access.
  profile on|off|rotate|revoke|info [NAME]  (default: user)
  profile open [minutes] | close | status (shared temporary HTTPS panel)
  traffic [NAME] | traffic status | traffic logs
    Best-effort native API v4 accounting; UTC days; bytes, not provider billing.
  cdn setup | enable | disable | status | test | password NAME
  cdn cert status|renew|import | cdn firewall on|refresh|off|status
    Optional Trojan-WS via Cloudflare; default TCP 2053. No API token saved.
    Configure Cloudflare Full (strict) and WebSockets in dashboard first.
  warp install | list
  warp client enable|disable|status|reset|forget NAME
  warp client import NAME /path/to/wgcf-profile.conf [reserved-base64-or-csv]
  warp client reserved NAME <base64-or-csv>
    Optional client-only WARP (unofficial wgcf); sing-box and Shadowrocket subscriptions; no VPS accounting.
  cert info|renew|test
  congestion [bbr|cubic]
  backup | restore <backup-directory> | uninstall
  help | doctor
No arguments: interactive menu.
Install environment: TROJAN_PORT=443 HY2_PORT=443 ANYTLS_PORT=8443
  PANEL_PORT=9443 PROTOCOLS=trojan,hysteria2,anytls ENABLE_PANEL=1
  FIREWALL_ZONE=public (optional; active firewall only)
  REUSE_NGINX=1 (explicitly reuse an inactive nginx package; no existing running nginx)
No Docker, no automatic firewall activation, no automatic binary upgrades.
EOF
}
[[ ${1:-} != --version ]] || { printf "sing-box-manager v%s\n" "$MANAGER_VERSION"; exit; }
[[ ${1:-} != help && ${1:-} != --help ]] || { usage; exit; }
[[ $EUID == 0 ]] || fail 'Run as root.'
. /etc/os-release
major=${VERSION_ID%%.*}
case "$ID:$VERSION_ID" in
 debian:12|debian:13|ubuntu:22.04|ubuntu:24.04) FAMILY=apt; NGROUP=www-data;;
 rocky:9*|rocky:10*|almalinux:9*|almalinux:10*|centos:9*|centos:10*) FAMILY=dnf; NGROUP=nginx;;
 *) fail "Unsupported distribution: $ID $VERSION_ID";;
esac
case $(uname -m) in x86_64) ARCH=amd64;; aarch64|arm64) ARCH=arm64;; *) fail 'Only x86_64 and ARM64 supported.';; esac
[[ $(ps -p 1 -o comm=) == systemd ]] || fail 'systemd required.'
# Serialize manager operations, including deploy hooks. Certbot hook avoids nested lock.
if [[ ${1:-} != _renew-hook ]]; then
 mkdir -p /run/lock
 exec 9>/run/lock/sing-box-manager.lock
 flock -n 9 || fail 'Another manager operation is running.'
fi
managed(){ [[ -f $D/managed && -s $S && -s $C ]] || fail 'No managed installation. Run install.'; }
# Only root-owned state; never source configuration as shell code.
state(){ python3 -c 'import json,sys; v=json.load(open(sys.argv[1]))[sys.argv[2]]; print(v)' "$S" "$1"; }
port_ok(){ [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( $1 <= 65535 && $1 != 80 )); }
free_port(){ local result; result=$(ss -H "-l$1" "sport = :$2") || fail "Cannot inspect port $2."; [[ -z $result ]] || fail "Port $2 ($1) in use."; }
wait_active(){ sleep 2; systemctl is-active --quiet "$1"; }
prereqs(){
 log "Install dependencies ($FAMILY)"
 if [[ $FAMILY == apt ]]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl python3 openssl certbot iproute2 kmod util-linux tar coreutils procps
 else
  dnf install -y ca-certificates python3 openssl iproute kmod util-linux tar coreutils procps-ng dnf-plugins-core
  command -v curl >/dev/null || dnf install -y curl
  dnf install -y epel-release
  if [[ $ID == centos ]]; then dnf install -y epel-next-release || warn 'EPEL Next unavailable; continuing with EPEL.'; fi
  # CRB provides some EPEL dependencies. No other repo changes.
  dnf config-manager --set-enabled crb 2>/dev/null || warn 'CRB not enabled; enable it manually if dependencies fail.'
  dnf install -y certbot
 fi
}
panel_deps(){
 if [[ $FAMILY == apt ]]; then apt-get install -y --no-install-recommends nginx apache2-utils qrencode
 else dnf install -y nginx httpd-tools qrencode policycoreutils-python-utils; fi
 # On a fresh VPS nginx package may start its stock port 80 listener. Use our own unit instead.
 systemctl disable --now nginx.service >/dev/null 2>&1 || true
 if systemctl is-active --quiet nginx.service || pgrep -x nginx >/dev/null; then fail 'Stock Nginx still running; refusing to start panel.'; fi
}
firewall(){
 local rule=$1 zone iface
 if command -v ufw >/dev/null && ufw status | grep -q '^Status: active'; then
  if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then fail 'Both ufw and firewalld active.'; fi
  ufw allow "$rule"
 elif command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then
  zone=${FIREWALL_ZONE:-}; if [[ -z $zone ]]; then
   iface=$(ip -4 route show default | awk 'NR==1 {for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1);exit}}')
   [[ -n $iface ]] || fail 'Set FIREWALL_ZONE.'
   zone=$(firewall-cmd --get-zone-of-interface="$iface" 2>/dev/null || true)
   [[ -n $zone && $zone != 'no zone' ]] || zone=$(firewall-cmd --get-default-zone)
  fi
  firewall-cmd --zone="$zone" --add-port="$rule"
  firewall-cmd --permanent --zone="$zone" --add-port="$rule"
 else warn "No managed active firewall: manually allow $rule if needed."; fi
}
selinux_panel(){
 if command -v getenforce >/dev/null && [[ $(getenforce) != Disabled ]]; then
  local p; p=$(state panel_port)
  # Add an http_port_t mapping only if necessary. Refuse conflicts instead of relabeling other services.
  if ! semanage port -a -t http_port_t -p tcp "$p" 2>/dev/null; then
   semanage port -l | python3 -c 'import sys; p=int(sys.argv[1]); ok=False
for line in sys.stdin:
 a=line.split(None,2)
 if len(a)!=3 or a[:2]!=["http_port_t","tcp"]: continue
 for r in a[2].replace(" ","").strip().split(","):
  b=r.split("-"); ok |= int(b[0])<=p<=int(b[-1])
sys.exit(0 if ok else 1)' "$p" || fail "SELinux port $p belongs to another type; choose a different PANEL_PORT."
  fi
  restorecon -RF "$N" "$WEB"
 fi
}
# Download official archive, require GitHub release asset SHA-256. Extract only regular binary.
fetch_version(){
 local requested=${1:-latest} tmp version url digest member target
 [[ $requested == latest || $requested =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Use a stable version such as 1.14.1.'
 tmp=$(mktemp -d); local api=https://api.github.com/repos/SagerNet/sing-box/releases
 if [[ $requested == latest ]]; then url=$api/latest; else url=$api/tags/v${requested#v}; fi
 if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 120 "$url" -o "$tmp/release.json"; then rm -rf "$tmp"; return 1; fi
 local metadata
 if ! metadata=$(python3 - "$tmp/release.json" "$ARCH" <<'PY'
import json,re,sys
r=json.load(open(sys.argv[1])); v=r['tag_name'].removeprefix('v')
assert not r['draft'] and not r['prerelease'] and re.fullmatch(r'\d+\.\d+\.\d+',v) and tuple(map(int,v.split('.'))) >= (1,12,0)
name=f'sing-box-{v}-linux-{sys.argv[2]}.tar.gz'; a=next(a for a in r['assets'] if a['name']==name)
d=a.get('digest') or ''; assert re.fullmatch(r'sha256:[a-f0-9]{64}',d), 'Missing asset digest; refusing unverified archive'
url=f'https://github.com/SagerNet/sing-box/releases/download/v{v}/{name}'; assert a['browser_download_url']==url
print(v,url,d.split(':')[1])
PY
 ); then rm -rf "$tmp"; return 1; fi
 read -r version url digest <<< "$metadata"
 target=$BIN/versions/$version
 if [[ ! -x $target/sing-box ]]; then
  log "Download sing-box $version ($ARCH)"
  if ! curl -fsSL --retry 3 --connect-timeout 15 --max-time 600 "$url" -o "$tmp/archive" || ! printf '%s  %s\n' "$digest" "$tmp/archive" | sha256sum -c - >&2; then rm -rf "$tmp"; return 1; fi
  if ! python3 - "$tmp/archive" "$tmp/sing-box" <<'PY'
import tarfile,sys,shutil,pathlib
with tarfile.open(sys.argv[1],'r:gz') as t:
 m=[m for m in t if pathlib.PurePosixPath(m.name).name=='sing-box' and m.isfile()]; assert len(m)==1 and m[0].size<300*1024*1024
 with t.extractfile(m[0]) as src,open(sys.argv[2],'wb') as dst: shutil.copyfileobj(src,dst)
PY
  then rm -rf "$tmp"; return 1; fi
  install -d -m 0755 "$target"
  install -m 0755 "$tmp/sing-box" "$target/sing-box"
 fi
 rm -rf "$tmp"
 "$target/sing-box" version >&2 || return 1
 printf '%s\n' "$version"
}
activate(){ local v=$1; [[ -x $BIN/versions/$v/sing-box ]] || fail 'Version not installed.'; ln -sfn "versions/$v" "$BIN/current.new"; mv -Tf "$BIN/current.new" "$BIN/current"; }
check_config(){ "$BIN/current/sing-box" check -c "${1:-$C}"; }
# Python helper: config generation, state/port validation, client assets, URI and QR generation.
helper(){ python3 - "$@" <<'PY'
import base64,datetime,grp,html,json,os,pathlib,re,secrets,subprocess,sys,tempfile
from urllib.parse import quote,urlencode
cmd,*args=sys.argv[1:]; D=pathlib.Path(args.pop(0)); W=pathlib.Path(args.pop(0)); C=D/'config.json'; S=D/'state.json'
P=('trojan','hysteria2','anytls'); names={'trojan':'Trojan','hysteria2':'Hysteria2','anytls':'AnyTLS'}
def read(p): return json.loads(p.read_text())
def put(p,data,mode=0o600,gid=0):
 if not isinstance(data,str): data=json.dumps(data,indent=2,ensure_ascii=False)+'\n'
 fd,tmp=tempfile.mkstemp(dir=p.parent)
 try:
  with os.fdopen(fd,'w') as f: f.write(data)
  os.chmod(tmp,mode); os.chown(tmp,0,gid); os.replace(tmp,p)
 finally:
  if os.path.exists(tmp): os.unlink(tmp)
def validate(s):
 h=s['domain']; assert len(h)<=253 and re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+',h) and all(len(x)<=63 for x in h.split('.')),'Invalid domain'
 assert set(s['ports'])==set(P) and s['enabled'] and set(s['enabled'])<=set(P) and len(s['enabled'])==len(set(s['enabled']))
 assert type(s['panel'])==bool
 for p in [*s['ports'].values(),s['panel_port']]: assert type(p)==int and 1<=p<=65535 and p!=80
 tcp=[s['ports'][p] for p in s['enabled'] if p!='hysteria2']+([s['panel_port']] if s['panel'] else [])
 assert len(tcp)==len(set(tcp)), 'TCP port collision'
 assert set(s['passwords'])==set(P) and all(isinstance(x,str) and re.fullmatch(r'[!-~]{8,128}',x) for x in s['passwords'].values()), 'Password must be 8-128 printable ASCII characters without spaces'
def accounts(s):
 return {'user':{'passwords':s['passwords'],'enabled':True,**s.get('legacy_profile',{})},**s.get('accounts',{})}
def check_accounts(s):
 ac=s.get('accounts',{}); assert isinstance(ac,dict) and len(ac)<=100
 assert 'user' not in ac
 seen={p:set() for p in P}; tokens=set()
 for name,u in accounts(s).items():
  assert re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}',name), 'Invalid user name'
  assert type(u['enabled'])==bool and type(u.get('profile',False))==bool
  assert set(u['passwords'])==set(P)
  for p,pw in u['passwords'].items():
   assert re.fullmatch(r'[!-~]{8,128}',pw) and pw not in seen[p], 'Invalid or duplicate password within protocol'
   seen[p].add(pw)
  token=u.get('token','')
  if token:
   assert re.fullmatch(r'[a-f0-9]{64}',token) and token not in tokens,'Invalid or duplicate token'
   tokens.add(token)
  assert not u.get('profile') or token,'Missing profile token'
 if 'accounting' in s:
  a=s['accounting']; assert a['port']==10085 and re.fullmatch(r'[a-f0-9]{64}',a['secret'])
def cdn_passwords(s):
 d=s.get('cdn')
 if d is None: return
 pw=d.setdefault('passwords',{})
 for name in accounts(s):
  if name not in pw: pw[name]=secrets.token_hex(24)

def validate_cdn(s):
 d=s.get('cdn')
 if d is None: return
 h=d['domain']; assert h!=s['domain'] and len(h)<=253 and re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+',h) and all(len(x)<=63 for x in h.split('.')), 'Invalid or duplicate CDN domain'
 assert type(d['enabled'])==bool and type(d['port'])==int and d['port'] in (443,2053,2083,2087,2096,8443), 'Unsupported Cloudflare HTTPS port'
 assert d['port'] not in (s['ports']['trojan'],s['ports']['anytls'],s['panel_port'],10085), 'CDN TCP port reserved; choose a different port'
 assert re.fullmatch(r'/[A-Za-z0-9_-]{1,80}',d['path'])
 assert re.fullmatch(r'[a-f0-9]{32}',d['cert_id']) and d['cert_mode'] in ('origin-ca','import')
 assert set(d['passwords'])==set(accounts(s))
 vals=list(d['passwords'].values()); direct={p for u in accounts(s).values() for p in u['passwords'].values()}
 assert all(re.fullmatch(r'[a-f0-9]{48}',p) and p not in direct for p in vals) and len(vals)==len(set(vals)), 'CDN credentials must be independent'

def config(s):
 check_accounts(s); validate_cdn(s); check_warp(s)
 validate(s); h=s['domain']; tls={'enabled':True,'certificate_path':f'/etc/letsencrypt/live/{h}/fullchain.pem','key_path':f'/etc/letsencrypt/live/{h}/privkey.pem'}
 ins=[]
 for p in P:
  if p not in s['enabled']: continue
  i={'type':p,'tag':p+'-in','listen':'0.0.0.0','listen_port':s['ports'][p],'users':[{'name':name,'password':u['passwords'][p]} for name,u in accounts(s).items() if u['enabled']],'tls':tls}
  if p=='hysteria2': i['ignore_client_bandwidth']=True
  ins.append(i)
 d=s.get('cdn')
 if d and d['enabled']:
  prefix=D/'certs'/d['cert_id']
  ins.append({'type':'trojan','tag':'trojan-ws-cdn-in','listen':'0.0.0.0','listen_port':d['port'],'users':[{'name':n,'password':d['passwords'][n]} for n,u in accounts(s).items() if u['enabled']], 'tls':{'enabled':True,'certificate_path':str(prefix)+'.pem','key_path':str(prefix)+'.key','alpn':['http/1.1']},'transport':{'type':'ws','path':d['path']}})
 result={'log':{'level':'warn','timestamp':True},'inbounds':ins,'outbounds':[{'type':'direct','tag':'direct'}],'route':{'final':'direct'}}
 if 'accounting' in s:
  result['services']=[{'type':'api','tag':'manager-api','listen':'127.0.0.1','listen_port':s['accounting']['port'],'secret':s['accounting']['secret'],'dashboard':False}]
 return result
PROFILE_MODES=(('client','combined'),('client-tun','tun'),('client-mixed','mixed'))
# Obsolete profiles from v2.0.10: remove only these exact managed filenames.
LEGACY_PROFILES=tuple(stem+suffix+'.json' for stem,mode in PROFILE_MODES for suffix in ('-ipv4-first','-dual'))
def warp_key(value):
 assert isinstance(value,str) and len(base64.b64decode(value,validate=True))==32,'Invalid WireGuard key'
 return value

def warp_reserved(value):
 if ',' in value:
  result=[int(x.strip()) for x in value.split(',')]
 else: result=list(base64.b64decode(value,validate=True))
 assert len(result)==3 and all(0<=x<=255 for x in result),'Reserved must contain exactly 3 bytes'
 return result

def warp_parse(text,reserved=''):
 import configparser,ipaddress
 # Parse wg-quick format only; never execute hooks, routes, or commands from imported files.
 conf=configparser.ConfigParser(interpolation=None,strict=True,inline_comment_prefixes=('#',';'))
 conf.read_string(text)
 assert set(conf.sections())=={'Interface','Peer'},'Expected one Interface and one Peer'
 i,p=conf['Interface'],conf['Peer']; addr=[str(ipaddress.ip_interface(x.strip())) for x in i['Address'].split(',')]
 assert addr and len(addr)<=2 and all(ipaddress.ip_interface(x).network.prefixlen==ipaddress.ip_interface(x).max_prefixlen for x in addr),'Expected host tunnel addresses'
 assert len({ipaddress.ip_interface(x).version for x in addr})==len(addr),'Duplicate address family'
 allowed=[str(ipaddress.ip_network(x.strip())) for x in p['AllowedIPs'].split(',')]
 assert set(allowed)=={'0.0.0.0/0','::/0'} or set(allowed)=={'0.0.0.0/0'},'Expected full-tunnel peer'
 host,port=p['Endpoint'].rsplit(':',1); host=host.strip('[]').lower(); port=int(port)
 try: ipaddress.ip_address(host)
 except ValueError:
  assert len(host)<=253 and re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+',host),'Invalid endpoint host'
 assert 1<=port<=65535,'Invalid endpoint port'
 peer={'address':host,'port':port,'public_key':warp_key(p['PublicKey']),'allowed_ips':allowed,'persistent_keepalive_interval':int(p.get('PersistentKeepalive','25'))}
 assert 0<=peer['persistent_keepalive_interval']<=65535,'Invalid keepalive'
 if p.get('PresharedKey'): peer['pre_shared_key']=warp_key(p['PresharedKey'])
 if reserved or p.get('Reserved'): peer['reserved']=warp_reserved(reserved or p['Reserved'])
 return {'type':'wireguard','tag':'WARP','system':False,'mtu':1280,'address':addr,'private_key':warp_key(i['PrivateKey']),'peers':[peer],'domain_resolver':{'server':'domestic-doh','strategy':'ipv4_only'}}

def check_warp(s):
 seen=set()
 for n,w in s.get('warp',{}).items():
  assert n in accounts(s) and type(w['enabled'])==bool,'Invalid WARP account'
  e=w['endpoint']; key=warp_key(e['private_key']); assert key not in seen,'WARP private key already assigned to another user'; seen.add(key)

def full_client(s,entries,mode,remote_ipv6,username='user'):
 # Client target: sing-box 1.14+; domestic IPv4, remote dual stack when VPS supports it.
 # Keep proxy bootstrap independent from the proxy itself. No plaintext DNS fallback.
 nodes=[dict(o,tag=('Trojan-WS-CDN' if o['tag']=='trojan-ws-cdn-out' else names[o['type']]),domain_resolver={'server':'domestic-doh','strategy':'ipv4_only'}) for name,o,uri in entries]
 tags=[x['tag'] for x in nodes]
 w=s.get('warp',{}).get(username,{})
 endpoint=w.get('endpoint') if w.get('enabled') else None
 bootstrap=list(dict.fromkeys([s['domain']]+[o['server'] for o in nodes]+([endpoint['peers'][0]['address']] if endpoint else [])))
 assert tags and len(set(tags))==len(tags)
 assert mode in ('combined','tun','mixed')
 domestic_resolver={'server':'domestic-doh','strategy':'ipv4_only'}
 remote_resolver={'server':'remote-doh',**({} if remote_ipv6 else {'strategy':'ipv4_only'})}
 inbounds=[]
 if mode in ('combined','tun'):
  inbounds.append({'type':'tun','tag':'tun-in','address':['172.19.0.1/30','fdfe:dcba:9876::1/126'],'mtu':1400,'auto_route':True,'strict_route':True,'dns_mode':'hijack'})
 if mode in ('combined','mixed'):
  for tag,port in (('mixed-in',7891),('mixed-proxy-in',7892)):
   inbounds.append({'type':'mixed','tag':tag,'listen':'127.0.0.1','listen_port':port,'set_system_proxy':False})
 # 7892 bypasses CN routing in Rule mode only; Global/Direct take precedence.
 # No inbound match for mixed-proxy-in in the TUN-only profile.
 force_rules=[{'clash_mode':'Rule','inbound':['mixed-proxy-in'],'action':'route','outbound':'Proxy'}] if mode!='tun' else []
 def rs(tag,repo,filename):
  return {'type':'remote','tag':tag,'format':'binary','url':f'https://raw.githubusercontent.com/SagerNet/{repo}/rule-set/{filename}.srs','http_client':'rule-download','update_interval':'24h'}
 def route_match(out,**kw): return dict(kw,action='route',outbound=out)
 def dns_match(server,**kw): return dict(kw,action='route',server=server)
 def empty_aaaa(**kw): return dict(kw,query_type=['AAAA'],action='predefined',rcode='NOERROR')
 # Bootstrap is IPv4 in every mode. Direct never offers public IPv6; Global follows VPS capability.
 aaaa_rules=([empty_aaaa(domain=bootstrap),empty_aaaa(clash_mode='Direct'),
              empty_aaaa(clash_mode='Rule',domain_suffix=['.cn']),
              empty_aaaa(clash_mode='Rule',rule_set='cn-domain')]
             if remote_ipv6 else [empty_aaaa()])
 reject6={'ip_version':6,'action':'reject','no_drop':True}
 # Explicit AND avoids accidentally matching all IPv6 OR all CN destinations.
 def cn_guard(match,ip_match):
  return {'type':'logical','mode':'and','rules':[match,ip_match],'action':'reject','no_drop':True}
 # Known domestic domain/IP literals are not dialed on the client's broken IPv6 interface.
 domestic_guards=[cn_guard(match,{'ip_version':6}) for match in ({'domain_suffix':['.cn']},{'rule_set':'cn-domain'})] if remote_ipv6 else []
 # Unknown domains may be resolved to a list of IPs. Never direct a list containing IPv6
 # on a CN-IP match; conservative rejection in the ambiguous mixed-family case.
 cn_ip_guard=[cn_guard({'rule_set':'cn-ip'},{'ip_cidr':['::/0']})] if remote_ipv6 else []
 resolve_remote={'action':'resolve','server':'remote-doh',**({} if remote_ipv6 else {'strategy':'ipv4_only'})}
 return {
  'log':{'level':'warn','timestamp':True},
  'http_clients':[{'tag':'rule-download','detour':'Proxy'}],
  'dns':{
   'servers':[
    {'type':'https','tag':'domestic-doh','server':'223.5.5.5','server_port':443,'path':'/dns-query','tls':{'enabled':True,'server_name':'dns.alidns.com'}},
    {'type':'https','tag':'remote-doh','server':'1.1.1.1','server_port':443,'path':'/dns-query','tls':{'enabled':True,'server_name':'cloudflare-dns.com'},'detour':'Proxy'}],
   'rules':[{'rule_set':'ads','action':'reject'},
    *aaaa_rules,
    dns_match('domestic-doh',domain=bootstrap),
    dns_match('domestic-doh',clash_mode='Direct'),
    dns_match('remote-doh',clash_mode='Global'),
    dns_match('domestic-doh',clash_mode='Rule',domain_suffix=['.cn']),
    dns_match('domestic-doh',clash_mode='Rule',rule_set='cn-domain')],
   'final':'remote-doh',**({} if remote_ipv6 else {'strategy':'ipv4_only'}),'reverse_mapping':True},
  'inbounds':inbounds,
  **({'endpoints':[endpoint]} if endpoint else {}),
  'outbounds':[
   {'type':'selector','tag':'Proxy','outbounds':['Auto',*tags,*(['WARP'] if endpoint else [])],'default':'Auto','interrupt_exist_connections':True},
   {'type':'urltest','tag':'Auto','outbounds':tags,'url':'https://www.gstatic.com/generate_204','interval':'3m','tolerance':100,'interrupt_exist_connections':False},
   *nodes,{'type':'direct','tag':'direct-cn','domain_resolver':domestic_resolver},
   {'type':'direct','tag':'direct','domain_resolver':remote_resolver}],
  'route':{'auto_detect_interface':True,'default_domain_resolver':remote_resolver,'default_http_client':'rule-download',
   'rules':[{'action':'sniff'}, {'port':53,'action':'hijack-dns'}, {'protocol':'dns','action':'hijack-dns'},
    {'rule_set':'ads','action':'reject'},
    route_match('direct',ip_is_private=True),
    # No remote IPv6: reject public IPv6 before forced proxy. Private LAN stays direct.
    *([dict(reject6,clash_mode='Direct')] if remote_ipv6 else [reject6]),
    # Modes precede Mixed port and normal CN rules; ads/LAN/DNS stay above them.
    route_match('direct-cn',clash_mode='Direct'),
    route_match('Proxy',clash_mode='Global'),
    *force_rules,
    *domestic_guards,
    route_match('direct-cn',clash_mode='Rule',domain_suffix=['.cn']),
    route_match('direct-cn',clash_mode='Rule',rule_set='cn-domain'),
    route_match('Proxy',rule_set='foreign-domain'),
    resolve_remote,
    *cn_ip_guard,
    route_match('direct-cn',rule_set='cn-ip')],
   'rule_set':[rs('ads','sing-geosite','geosite-category-ads-all'),rs('cn-domain','sing-geosite','geosite-cn'),rs('foreign-domain','sing-geosite','geosite-geolocation-!cn'),rs('cn-ip','sing-geoip','geoip-cn')],
   'final':'Proxy'},
  'experimental':{'clash_api':{'default_mode':'Rule'},'cache_file':{'enabled':True,'cache_id':'sbm-split-'+s['domain']+'-'+mode+('-remote-dual' if remote_ipv6 else '-ipv4-only')}}
 }

def user_entries(s,c,username):
 h=s['domain']; entries=[]
 for i in c['inbounds']:
  p=i['type']; port=i['listen_port']; h=s['cdn']['domain'] if i['tag']=='trojan-ws-cdn-in' else s['domain']; matches=[u for u in i['users'] if u['name']==username]
  assert len(matches)==1,'User missing from actual server config'
  password=matches[0]['password']; name=names[p]+'-'+h
  o={'type':p,'tag':p+'-out','server':h,'server_port':port,'password':password,'tls':{'enabled':True,'server_name':h,'insecure':False}}
  q={'sni':h,'insecure':'0'} if p!='trojan' else {'sni':h,'security':'tls','allowInsecure':'0'}
  if i['tag']=='trojan-ws-cdn-in':
   name='Trojan-WS-CDN-'+h; o['tag']='trojan-ws-cdn-out'; o['transport']=dict(i['transport']); o['tls']['alpn']=['http/1.1']
   q.update({'type':'ws','host':h,'path':i['transport']['path']})
  path='/' if p!='trojan' else ''
  uri=f'{p}://{quote(password,safe="")}@{h}:{port}{path}?{urlencode(q)}#{quote(name)}'
  entries.append((name,o,uri))
 return entries

def shadowrocket_links(s,entries,username):
 # Keep the existing base64 line-list subscription. WireGuard URI follows the
 # interoperable Sub-Store URI layout; no registration/management credentials.
 links=[e[2] for e in entries]
 w=s.get('warp',{}).get(username,{})
 if w.get('enabled') and accounts(s)[username]['enabled']:
  endpoint=w['endpoint']; peer=endpoint['peers'][0]
  host=peer['address']; host=f'[{host}]' if ':' in host else host
  q={'publickey':peer['public_key'],'address':','.join(endpoint['address']),
     'mtu':endpoint['mtu'],'udp':1,'keepalive':peer['persistent_keepalive_interval'],
     'dns':'1.1.1.1','allowedips':','.join(peer['allowed_ips'])}
  if 'reserved' in peer: q['reserved']=','.join(map(str,peer['reserved']))
  if 'pre_shared_key' in peer: q['presharedkey']=peer['pre_shared_key']
  links.append(f'wireguard://{quote(endpoint["private_key"],safe="")}@{host}:{peer["port"]}/?{urlencode(q,quote_via=quote)}#WARP')
 return '\n'.join(links)+'\n'

def publish_profiles(s,c,remote_ipv6,gid):
 import shutil
 target=W.parent/'sing-box-manager-profiles'
 stage=pathlib.Path(tempfile.mkdtemp(prefix='.sbm-profiles-',dir=W.parent)); old=None
 try:
  os.chown(stage,0,gid); stage.chmod(0o750)
  base=stage/'profile'; base.mkdir(mode=0o700); os.chown(base,0,gid); base.chmod(0o750)
  for name,u in accounts(s).items():
   if not (u['enabled'] and u.get('profile')): continue
   # mkdir's mode is masked by the manager's umask 077; chmod explicitly.
   path=base/u['token']; path.mkdir(mode=0o700); os.chown(path,0,gid); path.chmod(0o750)
   entries=user_entries(s,c,name)
   for stem,mode in PROFILE_MODES:
    obj=full_client(s,entries,mode,remote_ipv6,name)
    obj['experimental']['cache_file']['cache_id']+='-'+name
    put(path/(stem+'.json'),obj,0o640,gid)
   links=shadowrocket_links(s,entries,name)
   put(path/'shadowrocket.txt',base64.b64encode(links.encode()).decode()+'\n',0o640,gid)
  # Keep the new tree inaccessible until complete; old tokens disappear on publish.
  if target.exists():
   assert target.is_dir() and not target.is_symlink()
   old=pathlib.Path(tempfile.mkdtemp(prefix='.sbm-retired-',dir=W.parent)); old.rmdir(); os.rename(target,old)
  try: os.rename(stage,target)
  except Exception:
   if old is not None: os.rename(old,target); old=None
   raise
 finally:
  if stage.exists(): shutil.rmtree(stage)
  if old is not None and old.exists(): shutil.rmtree(old)

def profile_urls(s,name,u):
 if not (u['enabled'] and u.get('profile')): return []
 base=f'https://{s["domain"]}:{s["panel_port"]}/profile/{u["token"]}/'
 return [base+f for f in ('client.json','client-tun.json','client-mixed.json','shadowrocket.txt')]

def account_section(s):
 if 'accounting' not in s: return ''
 rows=[]
 for name,u in accounts(s).items():
  urls=profile_urls(s,name,u)
  links=' '.join('<a href="'+html.escape(url,quote=True)+'">'+html.escape(url.rsplit('/',1)[1])+'</a>' for url in urls)
  rows.append('<tr><td>'+html.escape(name)+'</td><td>'+('启用' if u['enabled'] else '禁用')+'</td><td>'+(links or '未启用订阅')+'</td></tr>')
 traffic=''
 try:
  import sqlite3
  db=sqlite3.connect('file:'+str(D/'traffic.sqlite3')+'?mode=ro',uri=True,timeout=3)
  now=datetime.datetime.now(datetime.timezone.utc).date().isoformat()
  for name,up,down,mu,md,tu,td in db.execute('SELECT user,sum(CASE WHEN day=? THEN up ELSE 0 END),sum(CASE WHEN day=? THEN down ELSE 0 END),sum(CASE WHEN day LIKE ? THEN up ELSE 0 END),sum(CASE WHEN day LIKE ? THEN down ELSE 0 END),sum(up),sum(down) FROM daily GROUP BY user ORDER BY user',(now,now,now[:7]+'%',now[:7]+'%')):
   traffic+='<tr><td>'+html.escape(name)+'</td>'+''.join('<td>%.2f / %.2f</td>'%(a/1024**3,b/1024**3) for a,b in ((up,down),(mu,md),(tu,td)))+'</tr>'
  db.close()
 except Exception: pass
 return '<div class="downloads"><h2>独立用户与远程订阅（仅管理员）</h2><p>每个用户独立代理凭证和订阅 Token。WARP（如启用）加入完整 JSON 和 Shadowrocket 订阅；不经过 VPS，不计入流量统计。复制对应链接到 SFM 或 Shadowrocket；仅面板开放期间可更新。链接含密码权限，请勿分享。</p><div class="table-scroll"><table><tr><th>用户</th><th>状态</th><th>远程配置</th></tr>'+''.join(rows)+'</table></div><h3>流量快照（GiB 上传 / 下载，UTC）</h3><p>生成时快照，非实时；连接事件采集可能漏记，不等同于服务商计费。CLI: sing-box-manager traffic。</p><div class="table-scroll"><table><tr><th>用户</th><th>今日</th><th>本月</th><th>累计</th></tr>'+(traffic or '<tr><td colspan="4">暂无统计</td></tr>')+'</table></div></div>'

if cmd=='init':
 h,email,t,hy,a,p,enabled,panel=args
 s={'domain':h,'email':email,'ports':dict(zip(P,map(int,(t,hy,a)))),'panel_port':int(p),'enabled':enabled.split(','),'panel':panel=='1','passwords':{x:secrets.token_hex(24) for x in P}}
 c=config(s); put(S,s); put(C,c)
elif cmd=='account-candidate':
 action=args[0]; s=read(S)
 if action=='init':
  assert 'accounting' not in s,'Already initialized'
  s['accounts']={}; s['accounting']={'port':10085,'secret':secrets.token_hex(32)}
 else:
  assert 'accounting' in s,'Run user init first'
  name=args[1]; assert re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}',name),'Invalid user name'
  ac=s['accounts']
  if action=='add':
   assert name!='user' and name not in ac,'User already exists or reserved'
   ac[name]={'enabled':True,'passwords':{p:secrets.token_hex(24) for p in P},'profile':True,'token':secrets.token_hex(32)}
  elif action in ('disable','enable','password'):
   assert name!='user' and name in ac,'Use legacy password command for user; named user required'
   if action=='password':
    ac[name]['passwords']={p:secrets.token_hex(24) for p in P}
    if 'cdn' in s: s['cdn']['passwords'][name]=secrets.token_hex(24)
   else: ac[name]['enabled']=action=='enable'
  elif action in ('on','off','rotate','revoke'):
   if name=='user': u=s.setdefault('legacy_profile',{})
   else: assert name in ac,'Unknown user'; u=ac[name]
   if action=='on':
    if not u.get('token'): u['token']=secrets.token_hex(32)
    u['profile']=True
   elif action=='off': u['profile']=False
   elif action=='rotate': u['token']=secrets.token_hex(32); u['profile']=True
   else: u['token']=secrets.token_hex(32); u['profile']=False
  else: raise ValueError(action)
 cdn_passwords(s); c=config(s); put(D/'candidate.state',s); put(D/'candidate.json',c)
elif cmd=='warp-info':
 s=read(S); ac=accounts(s); action=args[0]; ws=s.get('warp',{})
 if action=='list':
  for n,u in ac.items():
   w=ws.get(n,{}); print(n,'enabled' if w.get('enabled') else 'disabled' if w else 'not configured', 'profile on' if u.get('profile') else 'profile off',sep='\t')
 else:
  n=args[1]; assert n in ac,'Unknown user'; w=ws.get(n,{})
  if action=='exists': sys.exit(0 if w else 1)
  if action=='eligible': assert 'accounting' in s and ac[n]['enabled'] and ac[n].get('profile'),'Run user init; enable user and profile first'
  elif action=='status':
   print(n, 'enabled' if w.get('enabled') else 'disabled' if w else 'not configured')
   if w:
    e=w['endpoint']; peer=e['peers'][0]; print('Source:',w['source'],'\nPeer:',peer['address'],peer['port'],'\nReserved:', 'configured' if 'reserved' in peer else 'not supplied','\nRegistered:',w['created_at'])
  else: assert False,'Unknown action'
elif cmd=='warp-candidate':
 s=read(S); action,n,*rest=args; assert 'accounting' in s and n in accounts(s),'Unknown user or accounting not initialized'
 ws=s.setdefault('warp',{}); w=ws.get(n)
 if action in ('register','import'):
  assert accounts(s)[n]['enabled'] and accounts(s)[n].get('profile'),'Enable user and profile first'
  path=pathlib.Path(rest[0]); assert path.is_file() and path.stat().st_size<=65536,'Invalid profile file'
  endpoint=warp_parse(path.read_text(),rest[1]); new={'enabled':True,'endpoint':endpoint,'source':action,'created_at':datetime.datetime.now(datetime.timezone.utc).isoformat()}
  if action=='register':
   a=pathlib.Path(rest[2]); assert a.is_file() and 0<a.stat().st_size<=65536,'Invalid wgcf account file'; new['account']=a.read_text()
  ws[n]=new
 elif action in ('enable','disable','reserved','forget'):
  assert w,'WARP not configured'
  if action=='forget': del ws[n]
  elif action=='reserved': w['endpoint']['peers'][0]['reserved']=warp_reserved(rest[0])
  else: w['enabled']=action=='enable'
 else: raise ValueError(action)
 if not ws: s.pop('warp',None)
 c=config(s); put(D/'candidate.state',s); put(D/'candidate.json',c)
elif cmd=='account-info':
 s=read(S); assert 'accounting' in s,'Run user init first'
 ac=accounts(s); action=args[0]; name=args[1] if len(args)>1 else 'user'
 if action=='list':
  for n,u in ac.items(): print(n, 'enabled' if u['enabled'] else 'disabled', 'profile on' if u.get('profile') else 'profile off',sep='\t')
 elif action=='info':
  assert name in ac,'Unknown user'; urls=profile_urls(s,name,ac[name]); print('\n'.join(urls) if urls else 'Profile unavailable (user disabled or profile off).')
 elif action=='probe-path':
  u=next((u for u in ac.values() if u['enabled'] and u.get('profile')),None)
  if u is not None: print('/profile/'+u['token']+'/client-tun.json')
 else: raise ValueError(action)
elif cmd=='candidate':
 action,p,value=args; s=read(S); assert p in P or (action=='password' and p=='all')
 if action=='port': s['ports'][p]=int(value)
 elif action=='password':
  assert value in ('random','custom')
  password=os.fdopen(3).read().removesuffix('\n') if value=='custom' else secrets.token_hex(24)
  for target in (P if p=='all' else (p,)): s['passwords'][target]=password
  if p=='all' and 'cdn' in s: s['cdn']['passwords']['user']=secrets.token_hex(24)
 elif action=='protocol':
  assert value in ('on','off'); s['enabled']=[x for x in P if (x==p and value=='on') or (x!=p and x in s['enabled'])]
 else: raise ValueError(action)
 c=config(s); put(D/'candidate.state',s); put(D/'candidate.json',c)
elif cmd=='cdn-candidate':
 s=read(S); action=args[0]
 if action=='setup':
  assert 'cdn' not in s,'CDN already configured; use enable/disable or cert renew/import'
  h,port,cert_id,mode=args[1:]; s['cdn']={'enabled':True,'domain':h,'port':int(port),'path':'/ws','cert_id':cert_id,'cert_mode':mode,'passwords':{}}
  cdn_passwords(s)
 elif action in ('enable','disable'): s['cdn']['enabled']=action=='enable'
 elif action=='cert': s['cdn'].update(cert_id=args[1],cert_mode=args[2])
 elif action=='password':
  assert args[1] in accounts(s),'Unknown user'; s['cdn']['passwords'][args[1]]=secrets.token_hex(24)
 else: raise ValueError(action)
 c=config(s); put(D/'candidate.state',s); put(D/'candidate.json',c)
elif cmd=='restore-candidate':
 s=read(pathlib.Path(args[0])/'state.json'); old=read(S)
 assert all(s[k]==old[k] for k in ('domain','email','panel','panel_port')), 'Restore only to same domain and panel settings'
 assert 'accounting' not in old or 'accounting' in s, 'Cannot restore pre-multi-user backup with accounting enabled'
 assert 'cdn' not in old or ('cdn' in s and all(s['cdn'][k]==old['cdn'][k] for k in ('domain','port'))), 'Restore requires same CDN domain/port; old pre-CDN backups cannot overwrite CDN state'
 c=config(s); put(D/'candidate.state',s); put(D/'candidate.json',c)
elif cmd=='rules':
 s=read(pathlib.Path(args[0])); validate(s)
 for p in s['enabled']: print(str(s['ports'][p])+('/udp' if p=='hysteria2' else '/tcp'))
 if s.get('cdn',{}).get('enabled'): print(str(s['cdn']['port'])+'/tcp')
elif cmd=='refresh':
 s=read(S); h=s['domain']; validate(s); c=read(C); entries=[]
 assert len(args)==4 and args[1] in ('auto','on','off') and args[2] in ('0','1')
 ipv6_mode,ipv6_result,ipv6_reason=args[1:]; remote_ipv6=ipv6_result=='1'
 policy={'mode':ipv6_mode,'remote_ipv6':remote_ipv6,'reason':ipv6_reason,'generated_at':datetime.datetime.now(datetime.timezone.utc).isoformat()}
 check_accounts(s); check_warp(s); entries=user_entries(s,c,'user')
 out={'outbounds':[e[1] for e in entries]}; links='\n'.join(e[2] for e in entries)+'\n'
 profiles={stem+'.json':full_client(s,entries,mode,remote_ipv6) for stem,mode in PROFILE_MODES}
 put(D/'outbounds.json',out); put(D/'links.txt',links)
 for filename,profile in profiles.items(): put(D/filename,profile)
 for filename in LEGACY_PROFILES: (D/filename).unlink(missing_ok=True)
 if not s['panel']:
  put(D/'client-ipv6.status.json',policy); sys.exit(0)
 gid=grp.getgrnam(args[0]).gr_gid; e=html.escape; cards=[]
 publish_profiles(s,c,remote_ipv6,gid)
 for n,(name,o,uri) in enumerate(entries):
  svg=subprocess.run(['qrencode','-t','SVG','-o','-','-l','M','-m','4'],input=uri.encode(),stdout=subprocess.PIPE,check=True).stdout
  assert b'<svg' in svg
  img='data:image/svg+xml;base64,'+base64.b64encode(svg).decode()
  cards.append(f'''<article><h2>{e(name)}</h2><img class="qr" src="{img}" alt="节点二维码"><p>{'UDP' if o['type']=='hysteria2' else 'TCP'} · {o['server_port']} · TLS 验证开启</p><p>服务器 / SNI：{e(o["server"])}</p><label>密码<input id="p{n}" type="password" readonly value="{e(o['password'],quote=True)}"></label><button data-toggle="p{n}">显示/隐藏</button><button data-copy="p{n}">复制密码</button><label>节点链接<textarea id="u{n}" readonly rows="4">{e(uri)}</textarea></label><button data-copy="u{n}">复制链接</button> <a href="{e(uri,quote=True)}">打开客户端</a></article>''')
 token=(D/'subscription.token').read_text().strip() if (D/'subscription.token').exists() else ''
 sub=f'<p>订阅地址（相当于密码，请勿分享）</p><textarea id="sub" readonly>https://{e(h)}:{s["panel_port"]}/sub/{e(token)}</textarea><button data-copy="sub">复制订阅</button>' if token else ''
 page='''<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>sing-box 配置</title><link rel="stylesheet" href="/style.css"><script defer src="/app.js"></script></head><body><main><h1>sing-box 客户端配置</h1><p>使用 Shadowrocket 扫码或手动导入。请勿分享二维码或链接。</p><div class="downloads"><h2>选择客户端配置</h2><p>目标内核 1.14+，兼顾 1.15+。按设备与使用习惯选择一种配置即可，不需要同时运行多份配置。</p>
<div class="table-scroll" tabindex="0" role="region" aria-label="客户端配置对比"><table><thead><tr><th scope="col">接入方式</th><th scope="col">TUN</th><th scope="col">7891</th><th scope="col">7892</th><th scope="col">完整配置（自动适配 IPv6）</th></tr></thead><tbody>
<tr><th scope="row">综合模式<small>系统接管 + 本地代理</small></th><td>支持</td><td>支持</td><td>支持</td><td><a href="/client.json" download>下载 JSON</a></td></tr>
<tr><th scope="row">纯 TUN<small>SFM / SFI / SFA</small></th><td>支持</td><td>—</td><td>—</td><td><a href="/client-tun.json" download>下载 JSON</a></td></tr>
<tr><th scope="row">纯 Mixed<small>ZeroOmega / 开发工具</small></th><td>—</td><td>支持</td><td>支持</td><td><a href="/client-mixed.json" download>下载 JSON</a></td></tr>
</tbody></table></div><p><a href="/outbounds.json" download>下载 outbounds.json</a>（仅节点片段，供合并到已有配置，不是完整可运行配置）。</p>
<div class="notes"><h3>国内 IPv4 / 国外自适应 DNS</h3><p><strong>当前国外策略：'''+('IPv4 + IPv6（双栈）' if remote_ipv6 else '仅 IPv4')+'''</strong>；模式：'''+e(ipv6_mode)+'''；依据：'''+e(ipv6_reason)+'''。配置生成时间（UTC）：'''+e(policy['generated_at'])+'''。</p><p>Rule 模式下国内域名仅解析 IPv4，国外域名通过代理解析；Global 模式下国内外业务域名均通过代理解析；Direct 模式下业务域名使用国内 DoH，仅解析 IPv4。VPS 自身域名始终使用直连加密 DNS 并仅解析 IPv4。VPS 的 IPv6 HTTPS 检测成功时，代理流量允许 IPv6；否则全部 AAAA 查询返回空结果，并拒绝公网 IPv6 目标。国内 IPv6 直连仍受限制。TUN 保持双栈接管，私有 IP 保持直连。</p><p>检测仅代表生成时的连通性，不能保证所有 IPv6 目标均可达。手动 on/off 可覆盖检测。网络变化后执行 <code>sing-box-manager client refresh</code>，重新下载并导入。应用缓存、内置 DoH、HTTPS/SVCB 地址提示及未被接管的流量不一定受 DNS 规则控制。</p></div>
<div class="notes"><h3>SFM 路由模式（Mode）与代理协议（Proxy）</h3><p>在支持模式选择器的客户端 Dashboard 中切换 Rule / Global / Direct（新配置默认 Rule）。Mode 决定流量如何转发；Proxy 独立选择 Auto / Trojan / Hysteria2 / AnyTLS / Trojan-WS-CDN（取决于已启用节点）。无需开放 Clash API HTTP 端口。</p><div class="table-scroll" tabindex="0" role="region" aria-label="路由模式对比"><table><thead><tr><th scope="col">模式</th><th scope="col">TUN / 7891</th><th scope="col">7892</th><th scope="col">业务 DNS</th></tr></thead><tbody><tr><th scope="row">Rule（默认）</th><td>国内直连，国外代理</td><td>公网代理</td><td>国内 DoH / 代理 DoH 分流</td></tr><tr><th scope="row">Global</th><td>公网代理</td><td>公网代理</td><td>代理 DoH</td></tr><tr><th scope="row">Direct</th><td>公网直连</td><td>公网直连</td><td>国内 DoH，仅 IPv4</td></tr></tbody></table></div><p>所有模式保留广告过滤、私有 IP 直连、DNS 接管和 IPv6 保护。切换模式不会关闭 TUN；Direct 仍由 sing-box 处理，规则下载、测速等内部请求仍可能经过 VPS。已有连接和 DNS 缓存可能需要重新建立或刷新。</p></div><div class="notes"><h3>如何选择？</h3><p><strong>综合 / 纯 TUN：</strong>自动接管系统可覆盖的流量；默认 Rule 模式下国内域名和 IP 直连，国外及未匹配流量走代理。ZeroOmega 选择 Direct 时，流量仍可能被 TUN 接管。</p><p><strong>纯 Mixed：</strong>不设置系统代理、不创建 TUN。只有主动使用本地代理端口的应用才进入 sing-box；其他应用的流量、DNS 和广告不受此配置管理。</p><p><strong>三个完整配置的共同功能：</strong>自动测速 Auto、手动选择 Proxy、国内外分流、加密 DNS、广告过滤、规则缓存与定期更新。Rule 模式国内域名及 VPS 启动解析使用直连加密 DNS，其他域名通过所选代理解析；Global / Direct 模式按上表执行。DNS 防泄漏和规则覆盖受平台与应用影响，不能保证全部流量。</p><h3>ZeroOmega / 本地代理设置</h3><p>代理类型选择 SOCKS5 或 HTTP，服务器填写 <code>127.0.0.1</code>。</p><p><code>7891</code>：Rule 模式自动分流（国内直连、国外代理）。<br><code>7892</code>：Rule 模式公网流量强制使用 Proxy 所选节点，跳过国内直连规则；广告、DNS 处理、已识别的私有 IP 及 VPS 不支持 IPv6 时的公网 IPv6 拒绝规则例外。Rule 模式 DNS 仍使用共同分流规则。Global 或 Direct 模式优先于端口规则。</p><p>两个端口仅监听本机，不开放给局域网，不自动设置系统代理。若端口被其他客户端占用，请先停止冲突程序或修改本地端口。SFM 等图形客户端能否单独运行 Mixed 取决于其版本和平台，纯 Mixed 主要面向支持该模式的桌面客户端或命令行内核。</p><p>首次启动需要下载规则。完整配置和二维码均包含代理密码，请勿分享。</p></div></div>'''+account_section(s)+sub+'<section>'+''.join(cards)+'''</section><p id="status" role="status"></p><footer>本地生成 · HTTPS · 仅授权用户</footer></main></body></html>'''
 css='''*{box-sizing:border-box}body{margin:0;background:#f2f5f8;color:#182438;font:15px/1.6 system-ui,sans-serif}main{max-width:1080px;margin:auto;padding:24px}section{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,290px),1fr));gap:16px;margin-top:24px}article{background:white;border:1px solid #dce2e9;border-radius:12px;padding:18px;min-width:0}h2{font-size:20px;overflow-wrap:anywhere}.qr{display:block;width:208px;max-width:100%;margin:auto}input,textarea{width:100%;padding:8px;border:1px solid #cbd5e1;border-radius:6px;overflow-wrap:anywhere}button{padding:7px 10px;margin:5px 5px 8px 0;background:#245579;color:white;border:0;border-radius:5px;cursor:pointer}a{color:#245579}.downloads{background:#fff;border:1px solid #dce2e9;border-radius:12px;padding:18px}.table-scroll{overflow-x:auto}table{width:100%;border-collapse:collapse;min-width:640px}th,td{text-align:left;padding:10px;border-bottom:1px solid #dce2e9;vertical-align:top}thead{background:#eef3f8}th small{display:block;color:#65758a;font-weight:400}.notes h3{margin-bottom:4px}code{background:#eef3f8;padding:2px 4px;border-radius:4px}footer{margin-top:24px;color:#65758a}'''
 js='''document.addEventListener('click',async e=>{const b=e.target.closest('button');if(!b)return;const id=b.dataset.copy||b.dataset.toggle;if(!id)return;const el=document.getElementById(id);if(b.dataset.toggle){el.type=el.type==='password'?'text':'password';return}try{await navigator.clipboard.writeText(el.value);document.getElementById('status').textContent='已复制'}catch{document.getElementById('status').textContent='请手动复制'}});'''
 for name,data in [('index.html',page),('style.css',css),('app.js',js),('outbounds.json',out),*profiles.items()]: put(W/name,data,0o640,gid)
 for filename in LEGACY_PROFILES: (W/filename).unlink(missing_ok=True)
 # This file stays outside web root, and is readable only by the nginx group.
 if token: put(W.parent/'sing-box-manager-subscription',base64.b64encode(shadowrocket_links(s,entries,'user').encode()).decode()+'\n',0o640,gid)
 put(D/'client-ipv6.status.json',policy)
else: raise ValueError(cmd)
PY
}
runhelper(){ local cmd=$1; shift; helper "$cmd" "$D" "$WEB" "$@"; }
# Real IPv6 TLS connections, fixed resolver addresses; never use environment proxies or curlrc.
# A positive result proves at least one public HTTPS destination is reachable, not every IPv6 route.
probe_ipv6(){
 local host addr path code
 for host in cloudflare-dns.com dns.google; do
  case $host in
   cloudflare-dns.com) addr=2606:4700:4700::1111; path='/dns-query?name=example.com&type=A';;
   dns.google) addr=2001:4860:4860::8888; path='/resolve?name=example.com&type=A';;
  esac
  log "Testing VPS IPv6 HTTPS: $host ($addr)"
  if code=$(curl -q -6 --noproxy '*' --proto '=https' --silent --show-error --fail \
    --connect-timeout 3 --max-time 5 --resolve "$host:443:[$addr]" \
    --header 'Accept: application/dns-json' --output /dev/null --write-out '%{http_code}' \
    "https://$host$path") && [[ $code == 200 ]]; then
   log "VPS IPv6 HTTPS reachable: $host"; return 0
  fi
 done
 warn 'No successful IPv6 HTTPS probe; using conservative IPv4 fallback in auto mode.'; return 1
}
ipv6_mode(){
 local mode=auto
 if [[ -f $D/client-ipv6.mode ]]; then mode=$(cat "$D/client-ipv6.mode") || return 1; fi
 case $mode in auto|on|off) printf '%s\n' "$mode";; *) warn 'Invalid client-ipv6.mode; use auto, on or off.'; return 1;; esac
}
refresh(){
 local mode result=0 reason
 mode=$(ipv6_mode) || return 1
 case $mode in
  auto) if probe_ipv6; then result=1; reason='IPv6 HTTPS probe succeeded'; else reason='IPv6 HTTPS probes failed'; fi;;
  on) result=1; reason='Manual override: IPv6 enabled (not tested)';;
  off) reason='Manual override: IPv6 disabled';;
 esac
 log "Generating clients: domestic IPv4; remote IPv6=$result (mode=$mode)"
 runhelper refresh "$NGROUP" "$mode" "$result" "$reason" || return 1
 if [[ $(state panel) == True ]] && command -v restorecon >/dev/null; then
  restorecon -RF "$WEB" || return 1
  if [[ -d $PROFILE_WEB ]]; then restorecon -RF "$PROFILE_WEB" || return 1; fi
  if [[ -e /var/www/sing-box-manager-subscription ]]; then restorecon -F /var/www/sing-box-manager-subscription || return 1; fi
 fi
}
client_ipv6(){
 local action=${1:-status} tmp mode
 [[ $# -le 1 ]] || fail 'Usage: client ipv6 [status|test|auto|on|off]'
 case $action in
  status) mode=$(ipv6_mode) || return 1; printf 'Configured mode: %s\n' "$mode"; if [[ -s $D/client-ipv6.status.json ]]; then cat "$D/client-ipv6.status.json"; else echo 'No generated IPv6 status yet. Run client refresh.'; fi;;
  test) if probe_ipv6; then echo 'VPS IPv6 HTTPS: reachable (profiles unchanged).'; else echo 'VPS IPv6 HTTPS: not confirmed (profiles unchanged).'; return 1; fi;;
  auto|on|off)
   tmp=$(mktemp "$D/.ipv6-mode.XXXXXX") || return 1
   printf '%s\n' "$action" > "$tmp" && mv -f "$tmp" "$D/client-ipv6.mode" || { rm -f "$tmp"; return 1; }
   if ! refresh; then fail 'IPv6 preference saved, but refresh failed; retry client refresh. Check generated files before downloading.'; fi
   log 'Client policy and files refreshed; proxy not restarted.';;
  *) fail 'Usage: client ipv6 [status|test|auto|on|off]';;
 esac
}
copy_panel_cert(){
 local h; h=$(state domain)
 install -m 0644 "/etc/letsencrypt/live/$h/fullchain.pem" "$N/fullchain.pem.new"
 install -m 0600 "/etc/letsencrypt/live/$h/privkey.pem" "$N/privkey.pem.new"
 mv -f "$N/fullchain.pem.new" "$N/fullchain.pem"; mv -f "$N/privkey.pem.new" "$N/privkey.pem"
 if command -v restorecon >/dev/null; then restorecon -RF "$N"; fi
}
nginx_conf(){
 local h p token='' sub='' web_api='' web_key; h=$(state domain); p=$(state panel_port)
 if [[ -s $D/subscription.token ]]; then
  token=$(cat "$D/subscription.token"); [[ $token =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid token.'
  sub="location = /sub/$token { auth_basic off; alias /var/www/sing-box-manager-subscription; default_type text/plain; }"
 fi
 if [[ -s $N/web-api.key ]]; then
  web_key=$(cat "$N/web-api.key"); [[ $web_key =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid web session key.'
  web_api="location = / { try_files /dashboard.html =404; }
        location ^~ /api/ {
            client_max_body_size 4k;
            proxy_request_buffering on;
            proxy_http_version 1.1;
            proxy_set_header Connection close;
            proxy_set_header Host \$http_host;
            proxy_set_header Authorization \"\";
            proxy_set_header X-SBM-Session $web_key;
            proxy_set_header X-SBM-Admin \$remote_user;
            proxy_connect_timeout 3s;
            proxy_read_timeout 25s;
            proxy_pass http://unix:$WEB_SOCKET:;
        }"
 fi
 cat > "$N/nginx.conf" <<EOF
user $NGROUP;
worker_processes 1;
pid /run/nginx.pid;
error_log /var/log/nginx/error.log crit;
events { worker_connections 128; }
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    server_tokens off;
    access_log off;
    limit_req_zone \$binary_remote_addr zone=sbm:1m rate=30r/m;
    server {
        listen 0.0.0.0:$p ssl;
        server_name $h;
        ssl_certificate $N/fullchain.pem;
        ssl_certificate_key $N/privkey.pem;
        ssl_protocols TLSv1.2 TLSv1.3;
        root $WEB;
        index index.html;
        auth_basic "Private sing-box panel";
        auth_basic_user_file $N/htpasswd;
        limit_req zone=sbm burst=20 nodelay;
        limit_req_status 429;
        add_header Cache-Control "no-store, private" always;
        add_header X-Content-Type-Options nosniff always;
        add_header X-Frame-Options DENY always;
        add_header Referrer-Policy no-referrer always;
        add_header Content-Security-Policy "default-src 'none'; script-src 'self'; style-src 'self'; img-src data:; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'" always;
        location / { try_files \$uri \$uri/ =404; }
        # Exact allowlist; no directory browsing or fallback to administrator files.
        location /profile/ { auth_basic off; return 404; }
        location ~ "^/profile/[0-9a-f]{64}/(client[.]json|client-tun[.]json|client-mixed[.]json|shadowrocket[.]txt)$" {
            auth_basic off;
            root $PROFILE_WEB;
            error_log /dev/null crit;
            limit_except GET { deny all; }
            try_files \$uri =404;
        }
        $sub
        $web_api
    }
}
EOF
 chmod 0600 "$N/nginx.conf"
 /usr/sbin/nginx -t -c "$N/nginx.conf"
}
# Install a private, session-scoped API. The Unix socket is accessible only to root and nginx's group.
# Action jobs are separate transient systemd units so panel expiry does not kill a configuration transaction.
panel_web_install(){
 install -d -m 0755 "$BIN"
 cat > "$BIN/web-api.py.new" <<'PYWEB'
#!/usr/bin/env python3
"""Local, administrator-only HTTP API. No public TCP listener or arbitrary shell."""
import base64
import urllib.parse
import datetime as dt
import hmac
import http.server
import json
import os
import pathlib
import re
import secrets
import socketserver
import sqlite3
import subprocess
import sys
import tempfile
import time

D = pathlib.Path('/etc/sing-box-manager')
N = pathlib.Path('/etc/nginx/sing-box-manager')
BIN = pathlib.Path('/usr/local/lib/sing-box-manager')
MANAGER = '/usr/local/sbin/sing-box-manager'
SOCKET = pathlib.Path('/run/sing-box-manager-web/api.sock')
JOB = D / 'web-action.json'
LOG = D / 'web-action.log'
AUDIT = D / 'web-action-audit.jsonl'
JOB_UNIT = 'sing-box-manager-web-action.service'
NAME = re.compile(r'[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}\Z')
ACTIVE = {'active', 'activating', 'reloading', 'deactivating'}
FILES = ('client.json', 'client-tun.json', 'client-mixed.json', 'shadowrocket.txt')
UTC = dt.timezone.utc


def now():
    return dt.datetime.now(UTC).isoformat()


def state():
    return json.loads((D / 'state.json').read_text())


def atomic_json(path, data):
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix='.' + path.name)
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(data, f, ensure_ascii=False)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def unit_state(unit):
    try:
        r = subprocess.run(['/usr/bin/systemctl', 'show', '-p', 'ActiveState', '--value', unit],
                           capture_output=True, text=True, timeout=3)
        return r.stdout.strip() if r.returncode == 0 and r.stdout.strip() else 'unknown'
    except (OSError, subprocess.TimeoutExpired):
        return 'unknown'


def users(s):
    legacy = s.get('legacy_profile', {})
    return {'user': {'enabled': True, 'profile': legacy.get('profile', False), 'token': legacy.get('token', '')},
            **s.get('accounts', {})}


def public_users(s):
    result = []
    for name, u in users(s).items():
        w = s.get('warp', {}).get(name, {})
        enabled = bool(u['enabled'])
        profile = bool(u.get('profile'))
        token = u.get('token', '')
        urls = {}
        if enabled and profile and re.fullmatch(r'[0-9a-f]{64}', token):
            base = f'https://{s["domain"]}:{s["panel_port"]}/profile/{token}/'
            urls = {f: base + f for f in FILES}
        result.append({'name': name, 'enabled': enabled, 'profile': profile, 'urls': urls,
                       'warp': 'enabled' if w.get('enabled') else 'disabled' if w else 'none'})
    return result


def traffic():
    result = {'available': False, 'rows': [], 'days': [], 'meta': {}, 'error': None}
    if not (D / 'traffic.sqlite3').is_file():
        return result
    day = dt.datetime.now(UTC).date()
    today = day.isoformat()
    month = today[:7] + '%'
    start = (day - dt.timedelta(days=29)).isoformat()
    try:
        with sqlite3.connect((D / 'traffic.sqlite3').as_uri() + '?mode=ro', uri=True, timeout=2) as db:
            db.execute('PRAGMA query_only=ON')
            db.execute('BEGIN')  # all queries from one consistent WAL snapshot
            for row in db.execute('''SELECT user,protocol,
                sum(CASE WHEN day=? THEN up ELSE 0 END),sum(CASE WHEN day=? THEN down ELSE 0 END),
                sum(CASE WHEN day LIKE ? THEN up ELSE 0 END),sum(CASE WHEN day LIKE ? THEN down ELSE 0 END),
                sum(up),sum(down) FROM daily GROUP BY user,protocol ORDER BY user,protocol''', (today, today, month, month)):
                u, p, *v = row
                result['rows'].append({'user': u, 'protocol': p, 'today': v[0:2], 'month': v[2:4], 'total': v[4:6]})
            found = {d: [u, n] for d, u, n in db.execute('SELECT day,sum(up),sum(down) FROM daily WHERE day>=? AND day<=? GROUP BY day', (start,today))}
            result['days'] = [{'day': d.isoformat(), 'up': found.get(d.isoformat(), [0, 0])[0], 'down': found.get(d.isoformat(), [0, 0])[1]}
                              for d in (day-dt.timedelta(days=i) for i in range(29, -1, -1))]
            meta = dict(db.execute('SELECT key,value FROM meta'))
            result['meta'] = {k: meta[k] for k in ('status', 'last_connect_utc', 'last_disconnect_utc', 'last_event_utc', 'disconnects', 'warning') if k in meta}
            result['available'] = True
    except (sqlite3.Error, OSError):
        result = {'available': False, 'rows': [], 'days': [], 'meta': {}, 'error': '数据库暂不可读，请稍后重试'}
    return result


def job_status():
    try:
        j = json.loads(JOB.read_text())
    except (OSError, ValueError):
        return None
    if j.get('state') in ('queued', 'running') and unit_state(JOB_UNIT) not in ACTIVE:
        # systemd may still be starting a freshly queued task; do not mark it interrupted immediately.
        if time.time() - j.get('epoch', 0) > 10:
            j = dict(j, state='interrupted', message='任务未正常结束。请检查服务和 CLI 状态后重试。')
    return {k: j[k] for k in ('id', 'action', 'name', 'state', 'created', 'finished', 'message') if k in j}


def status():
    s = state()
    c = s.get('cdn')
    cdn = None
    if c:
        cdn = {k: c[k] for k in ('domain', 'port', 'enabled', 'cert_mode')}
        cid = c.get('cert_id', '')
        if re.fullmatch(r'[0-9a-f]{32}', cid):
            try:
                r = subprocess.run(['/usr/bin/openssl', 'x509', '-in', str(D/'certs'/(cid+'.pem')), '-noout', '-enddate'],
                                   capture_output=True, text=True, timeout=3)
                if r.returncode == 0:
                    cdn['expires'] = r.stdout.strip().removeprefix('notAfter=')
            except (OSError, subprocess.TimeoutExpired):
                pass
    return {'time': now(), 'accounting': 'accounting' in s, 'users': public_users(s),
            'protocols': [{'name': p, 'port': s['ports'][p]} for p in s.get('enabled', [])],
            'proxy': unit_state('sing-box-manager-proxy.service'),
            'collector': unit_state('sing-box-manager-traffic.service'),
            'traffic': traffic(), 'cdn': cdn, 'job': job_status()}


# This mapping is the only mutation surface. No path, flags, shell, passwords or arbitrary arguments from HTTP.
USER_OPS = {'user.add': ('user', 'add'), 'user.enable': ('user', 'enable'),
            'user.disable': ('user', 'disable'), 'user.password': ('user', 'password'),
            **{'profile.' + op: ('profile', op) for op in ('on', 'off', 'rotate', 'revoke')},
            **{'warp.' + op: ('warp', 'client', op) for op in ('enable', 'disable', 'reset')}}
CDN_OPS = {'cdn.' + op: ('cdn', op) for op in ('enable', 'disable', 'test')}


class BadRequest(Exception):
    pass


def command(data, s):
    if not isinstance(data, dict) or set(data) - {'action','name','confirm','accept_terms'}:
        raise BadRequest('请求格式错误')
    action, name = data.get('action'), data.get('name', '')
    if not isinstance(action, str) or not isinstance(name, str) or data.get('confirm') is not True:
        raise BadRequest('请确认操作')
    if action in USER_OPS:
        if 'accounting' not in s:
            raise BadRequest('请先在 SSH 中执行 sing-box-manager user init')
        if not NAME.fullmatch(name):
            raise BadRequest('用户名仅允许 1–32 位字母、数字、下划线及连字符，首位为字母或数字')
        ac = users(s)
        if action == 'user.add':
            if name in ac:
                raise BadRequest('用户已存在或名称保留')
        elif name not in ac:
            raise BadRequest('用户不存在')
        if name == 'user' and action in ('user.enable', 'user.disable', 'user.password'):
            raise BadRequest('默认用户密码及状态请使用 SSH 管理')
        if action.startswith('warp.') and action != 'warp.disable' and not ac[name]['enabled']:
            raise BadRequest('请先启用用户')
        stdin = ''
        if action in ('warp.enable', 'warp.reset'):
            # Always require explicit terms acceptance; CLI consumes only if registration is needed.
            if data.get('accept_terms') is not True:
                raise BadRequest('请确认 Cloudflare WARP 服务条款')
            stdin = 'RESET\ny\n' if action == 'warp.reset' else 'y\n'
        return [MANAGER, *USER_OPS[action], name], stdin
    if action in CDN_OPS and not name:
        if 'cdn' not in s:
            raise BadRequest('请先使用 SSH 执行 cdn setup')
        return [MANAGER, *CDN_OPS[action]], ''
    raise BadRequest('不支持的操作')


def start_job(data):
    command(data, state())
    current = job_status()
    if unit_state(JOB_UNIT) in ACTIVE or (current and current['state'] in ('queued','running')):
        raise BadRequest('已有管理任务运行中，请等待完成')
    j = {'id': secrets.token_hex(16), 'action': data['action'], 'name': data.get('name', ''),
         'state': 'queued', 'created': now(), 'epoch': time.time()}
    atomic_json(JOB, j)
    # The action survives expiry/close of the web panel. Manager's existing flock serializes CLI and web.
    try:
        r = subprocess.run(['/usr/bin/systemd-run', '--quiet', '--collect', '--unit='+JOB_UNIT,
                            '--property=Type=exec', '--property=UMask=0077',
                            '--property=StandardOutput=null', '--property=StandardError=null',
                            '/usr/bin/python3', str(BIN/'web-api.py'), 'job', j['id'],
                            j['action'], j['name'] or '-', 'yes' if data.get('accept_terms') is True else 'no'],
                           capture_output=True, timeout=10)
        if r.returncode != 0:
            raise BadRequest('systemd 未能启动管理任务，请检查 CLI 或 systemd 状态')
    except (OSError, subprocess.TimeoutExpired):
        raise BadRequest('任务提交状态未知，请查看任务状态再重试')
    return job_status()


def run_job(jid, action, name, terms):
    j = json.loads(JOB.read_text())
    if not re.fullmatch(r'[0-9a-f]{32}', jid) or j['id'] != jid or j['state'] != 'queued' or j['action'] != action or j['name'] != name:
        raise SystemExit('Invalid job')
    j['state'] = 'running'
    atomic_json(JOB, j)
    try:
        argv, stdin = command({'action': action, 'name': name, 'confirm': True, 'accept_terms': terms == 'yes'}, state())
        # Keep only last operation diagnostic output, root-readable; CLI may print subscription credentials.
        with open(LOG, 'w', opener=lambda p, flags: os.open(p, flags, 0o600)) as log:
            os.fchmod(log.fileno(), 0o600)
            r = subprocess.run(argv, input=stdin, text=True, stdout=log, stderr=subprocess.STDOUT,
                               env={'PATH':'/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin','LANG':'C','HOME':'/root'})
        j['state'] = 'success' if r.returncode == 0 else 'failed'
        j['message'] = '操作完成' if r.returncode == 0 else f'操作失败（退出码 {r.returncode}），请在 SSH 查看 {LOG}'
    except Exception:
        j['state'] = 'failed'
        j['message'] = '操作未完成，请在 SSH 检查管理状态及日志'
    j['finished'] = now()
    atomic_json(JOB, j)
    if AUDIT.exists() and AUDIT.stat().st_size > 1024*1024:
        os.replace(AUDIT, AUDIT.with_suffix('.jsonl.1'))
    with open(AUDIT, 'a', opener=lambda p, flags: os.open(p, flags, 0o600)) as f:
        os.fchmod(f.fileno(), 0o600)
        f.write(json.dumps({k:j[k] for k in ('id','action','name','state','created','finished')})+'\n')


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = 'SBM'
    sys_version = ''
    def log_message(self, *args):
        pass  # never log URLs, request bodies, secrets or headers
    def reply(self, code, data):
        raw = json.dumps(data, ensure_ascii=False, separators=(',', ':')).encode()
        self.send_response(code)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Content-Length', str(len(raw)))
        self.send_header('Cache-Control', 'no-store, private')
        self.send_header('X-Content-Type-Options', 'nosniff')
        self.end_headers()
        self.wfile.write(raw)
    def one(self, key):
        vals = self.headers.get_all(key) or []
        return vals[0] if len(vals) == 1 else ''
    def auth(self):
        key = self.one('X-SBM-Session')
        if not key or not hmac.compare_digest(key.encode(), self.server.key.encode()) or self.one('X-SBM-Admin') != 'admin':
            self.reply(403, {'error':'Forbidden'})
            return False
        if self.one('Host').lower() != self.server.host:
            self.reply(403, {'error':'Invalid host'})
            return False
        return True
    def do_GET(self):
        try:
            if not self.auth(): return
            if self.path == '/api/status':
                return self.reply(200, dict(status(), csrf=self.server.csrf))
            url = urllib.parse.urlsplit(self.path)
            if url.path == '/api/qr':
                q = urllib.parse.parse_qs(url.query, max_num_fields=2)
                if set(q) != {'user','file'} or any(len(v)!=1 for v in q.values()) or q['file'][0] not in FILES:
                    return self.reply(400, {'error':'Invalid QR request'})
                item = next((u for u in public_users(state()) if u['name']==q['user'][0]), None)
                link = item['urls'].get(q['file'][0]) if item else None
                if not link: return self.reply(404, {'error':'订阅未启用'})
                r = subprocess.run(['/usr/bin/qrencode','-t','PNG','-o','-','-l','M','-m','4'], input=link.encode(), capture_output=True, timeout=5, check=True)
                return self.reply(200, {'png':base64.b64encode(r.stdout).decode()})
            self.reply(404, {'error':'Not found'})
        except (BrokenPipeError, ConnectionResetError): pass
        except Exception:
            self.reply(500, {'error':'无法读取管理状态'})
    def do_POST(self):
        try:
            if not self.auth(): return
            if self.path != '/api/action': return self.reply(404, {'error':'Not found'})
            if self.one('Origin') != 'https://' + self.server.host or not hmac.compare_digest(self.one('X-SBM-CSRF').encode(), self.server.csrf.encode()):
                return self.reply(403, {'error':'CSRF check failed'})
            if self.one('Content-Type').split(';')[0].strip().lower() != 'application/json' or self.headers.get('Transfer-Encoding'):
                return self.reply(415, {'error':'JSON required'})
            n = self.one('Content-Length')
            if not n.isdigit() or not 0 < int(n) <= 4096:
                return self.reply(400, {'error':'Invalid request length'})
            data = json.loads(self.rfile.read(int(n)))
            self.reply(202, {'job':start_job(data)})
        except (BadRequest, ValueError, UnicodeError) as e:
            self.reply(400, {'error':str(e) if isinstance(e, BadRequest) else '请求格式错误'})
        except (BrokenPipeError, ConnectionResetError): pass
        except Exception:
            self.reply(500, {'error':'管理操作提交失败'})


class Server(socketserver.UnixStreamServer):
    # Single-threaded: submission and state checks cannot race with each other. Nginx buffers requests.
    def get_request(self):
        sock, addr = super().get_request()
        sock.settimeout(10)
        return sock, addr
    def handle_error(self, request, client_address):
        pass


def serve():
    key = (N/'web-api.key').read_text().strip()
    if not re.fullmatch(r'[0-9a-f]{64}', key): raise SystemExit('Invalid panel session')
    s = state()
    SOCKET.unlink(missing_ok=True)
    with Server(str(SOCKET), Handler) as server:
        server.key = key
        server.csrf = secrets.token_hex(32)
        server.host = f'{s["domain"]}:{s["panel_port"]}'.lower()
        os.chmod(SOCKET, 0o660)
        server.serve_forever()


if __name__ == '__main__':
    os.umask(0o077)
    if sys.argv[1:] == ['serve']:
        serve()
    elif len(sys.argv) == 6 and sys.argv[1] == 'job':
        run_job(sys.argv[2], sys.argv[3], '' if sys.argv[4]=='-' else sys.argv[4], sys.argv[5])
    else:
        raise SystemExit('serve | job (internal only)')
PYWEB
 /usr/bin/python3 -m py_compile "$BIN/web-api.py.new" || fail 'Web API syntax check failed.'
 chmod 0700 "$BIN/web-api.py.new"; mv -f "$BIN/web-api.py.new" "$BIN/web-api.py"
 cat > "$WEB/dashboard.html.new" <<'HTMLWEB'
<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>sing-box Manager · 管理面板</title><link rel="stylesheet" href="/dashboard.css"><script defer src="/dashboard.js"></script></head><body><main>
<header><div><p class="eyebrow">SING-BOX MANAGER · v2.0.20</p><h1>管理面板</h1><p class="muted">临时会话 · HTTPS · 仅管理员</p></div><a href="/index.html">原版配置与节点二维码</a></header>
<nav aria-label="管理模块"><button data-tab="overview" aria-pressed="true">概览</button><button data-tab="users">用户管理</button><button data-tab="profiles">订阅管理</button><button data-tab="traffic">流量统计</button><button data-tab="lines">线路 / CDN</button></nav>
<div class="session"><span id="connection" role="status">正在读取服务器状态…</span><button id="reload" class="secondary">刷新</button><label><input type="checkbox" id="autorefresh" checked> 自动刷新（5 秒）</label></div>
<div id="job" class="notice" hidden role="status"></div><div id="message" role="status" class="notice" hidden></div>
<section id="content" aria-label="模块内容"><p>正在读取数据…</p></section>
<dialog id="qr"><h2>订阅二维码</h2><p>二维码包含订阅凭证，请勿分享。</p><img id="qrimg" alt="订阅地址二维码"><p id="qrname"></p><button id="qrclose">关闭</button></dialog>
<footer>统计时间为 UTC；WARP 客户端直连不经过 VPS。临时面板到期会关闭，不影响已运行的代理及已提交的管理任务。</footer>
</main></body></html>
HTMLWEB
 cat > "$WEB/dashboard.css.new" <<'CSSWEB'
*{box-sizing:border-box}body{margin:0;background:#f3f5f8;color:#172638;font:15px/1.6 system-ui,-apple-system,sans-serif}main{max-width:1160px;margin:auto;padding:24px}header{display:flex;justify-content:space-between;align-items:center;gap:20px;flex-wrap:wrap;margin:6px 0 20px}h1{font-size:30px;margin:2px 0}h2{font-size:20px;margin:0 0 12px}h3{font-size:16px;margin:16px 0 8px}p{margin:5px 0 12px}.eyebrow{font-size:12px;font-weight:700;letter-spacing:.1em;color:#365e7e}.muted,small,footer{color:#5b6878}a{color:#165d85}nav,.session,.actions,.line{display:flex;align-items:center;gap:8px;flex-wrap:wrap}nav{border-bottom:1px solid #cdd7e0;padding-bottom:12px;margin-bottom:12px}.session{margin-bottom:12px}.session span{flex:1}button{font:inherit;line-height:1.4;padding:7px 12px;border:1px solid #215775;border-radius:6px;background:#215775;color:white;cursor:pointer}button.secondary,nav button{background:white;color:#215775;border-color:#c6d3de}nav button[aria-pressed=true]{background:#215775;color:white;border-color:#215775}button.danger{background:#fff;color:#a32c2c;border-color:#dcb9b9}button:disabled{opacity:.45;cursor:not-allowed}button:focus-visible,a:focus-visible,input:focus-visible,select:focus-visible{outline:3px solid #4aa0cb;outline-offset:2px}.card,.notice{background:white;border:1px solid #d8e0e8;border-radius:10px;padding:18px;margin-bottom:14px}.notice{padding:12px 16px;border-left:4px solid #66859d;white-space:pre-wrap;overflow-wrap:anywhere}.notice.error{border-left-color:#a32c2c}.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(200px,1fr));gap:12px}.metric{font-size:27px;font-weight:650;font-variant-numeric:tabular-nums}.scroll{overflow:auto}table{width:100%;border-collapse:collapse;min-width:650px}th,td{text-align:left;vertical-align:top;padding:10px;border-bottom:1px solid #e3e9ef}th{background:#f1f4f8;font-size:13px}.num{font-variant-numeric:tabular-nums;white-space:nowrap}td .actions{min-width:145px}input[type=text],select{font:inherit;padding:8px;border:1px solid #b9c7d3;border-radius:6px;min-width:130px;max-width:100%;background:white;color:#172638}.url{flex:1;min-width:180px;width:100%;font-family:monospace;font-size:12px}.line{margin:8px 0}.line strong{min-width:130px}meter{width:100%;height:16px;accent-color:#266d80}.trend td{padding:5px 10px}.trend{min-width:460px}.trend meter{min-width:110px}.good{color:#166645}.bad{color:#a32c2c}.tag{font-size:12px;border:1px solid #cbd5df;border-radius:4px;padding:1px 6px}footer{font-size:13px;margin-top:20px}dialog{max-width:min(400px,95%);border:1px solid #cad4dd;border-radius:12px;padding:22px}dialog::backdrop{background:#17263888}#qrimg{display:block;width:250px;max-width:100%;margin:auto}#qrname{overflow-wrap:anywhere}@media(max-width:650px){main{padding:14px}h1{font-size:25px}.card{padding:12px}.line strong{width:100%}.url{min-width:0}.grid{grid-template-columns:repeat(2,minmax(0,1fr))}.metric{font-size:21px}}
/* Daily traffic: local SVG, no external assets or inline styles. */
.trend-heading{display:flex;justify-content:space-between;align-items:center;gap:12px;flex-wrap:wrap;margin-bottom:12px}.trend-heading h2{margin:0}.trend-toggle button[aria-pressed=true]{background:#215775;color:white;border-color:#215775}.trend-summary{font-size:14px;font-variant-numeric:tabular-nums;margin:8px 0 12px}.trend-legend{display:flex;gap:18px;flex-wrap:wrap;font-size:13px;margin:6px 0}.trend-swatch{display:inline-block;width:12px;height:12px;border-radius:2px;margin-right:6px;vertical-align:middle}.trend-up{fill:#3b82b0;background:#3b82b0}.trend-down{fill:#25867d;background:#25867d}.trend-chart{display:block;width:100%;min-width:420px;height:auto;font-family:system-ui,-apple-system,sans-serif}.trend-chart--30{min-width:900px}.trend-grid{stroke:#dce4ea;stroke-width:1}.trend-axis{fill:#536477;font-size:11px}.trend-target{fill:transparent;cursor:pointer}.trend-target:hover,.trend-day:focus .trend-target,.trend-day.selected .trend-target{fill:#215775;fill-opacity:.07;stroke:#9bb5c6;stroke-width:1}.trend-day:focus{outline:none}.trend-detail{background:#f1f4f8;border-radius:6px;padding:10px 12px;margin-top:8px;font-size:13px;font-variant-numeric:tabular-nums}.trend-table{min-width:420px}.trend-table td,.trend-table th{padding:7px 10px}.trend-table td:not(:first-child),.trend-table th:not(:first-child){text-align:right;white-space:nowrap;font-variant-numeric:tabular-nums}.trend-table tfoot{background:#f1f4f8;font-weight:650}.trend-scroll:focus-visible{outline:2px solid #4aa0cb;outline-offset:2px}
CSSWEB
 cat > "$WEB/dashboard.js.new" <<'JSWEB'
'use strict';
const $=id=>document.getElementById(id);
let data=null, tab='overview', period='month', selected='', loading=false, posting=false, addDraft='', lastJob='';
const trendModes={7:'chart',30:'chart'},trendSelected={},trendScroll={};
const names={'client.json':'综合 TUN + Mixed','client-tun.json':'纯 TUN（SFM）','client-mixed.json':'纯 Mixed','shadowrocket.txt':'Shadowrocket'};
const labels={'user.add':'新增用户','user.enable':'启用用户','user.disable':'禁用用户','user.password':'更换代理密码','profile.on':'开启订阅','profile.off':'暂停订阅','profile.rotate':'轮换 Token','profile.revoke':'撤销订阅','warp.enable':'启用 WARP','warp.disable':'禁用 WARP','warp.reset':'重注册 WARP','cdn.enable':'启用 CDN','cdn.disable':'禁用 CDN','cdn.test':'检测 CDN'};
const gi=n=>`${(Number(n||0)/1073741824).toFixed(3)} GiB`;
const sum=(rows,p)=>rows.reduce((a,r)=>[a[0]+Number(r[p][0]),a[1]+Number(r[p][1])],[0,0]);
function el(tag,text,cls){const x=document.createElement(tag);if(text!==undefined)x.textContent=text;if(cls)x.className=cls;return x;}
function append(parent,...kids){kids.forEach(k=>parent.append(k));return parent;}
function button(text,fn,cls='secondary',disabled=false){let b=el('button',text,cls);b.type='button';b.disabled=disabled;b.addEventListener('click',fn);return b;}
function card(title){return append(el('div',undefined,'card'),el('h2',title));}
function table(headers,rows,cls=''){const t=el('table',undefined,cls), head=el('thead'),h=el('tr');headers.forEach(v=>h.append(el('th',v)));head.append(h);t.append(head);const body=el('tbody');rows.forEach(r=>{let tr=el('tr');r.forEach(v=>{let td=el('td');td.append(v instanceof Node?v:document.createTextNode(String(v)));tr.append(td)});body.append(tr)});t.append(body);return append(el('div',undefined,'scroll'),t);}
function msg(text,bad=false){let x=$('message');x.hidden=!text;x.textContent=text;x.classList.toggle('error',bad);}
function busy(){return posting||['queued','running'].includes(data?.job?.state);}
function jobBanner(){let j=data?.job,x=$('job');x.hidden=!j;if(!j)return;let state={queued:'排队中',running:'执行中',success:'成功',failed:'失败',interrupted:'中断'}[j.state]||j.state;x.textContent=`最近操作：${labels[j.action]||j.action} ${j.name||''} · ${state}${j.message?' — '+j.message:''}`;x.classList.toggle('error',['failed','interrupted'].includes(j.state));}
async function request(path,opts={}){const r=await fetch(path,{cache:'no-store',credentials:'same-origin',...opts});if(r.status===401)throw Error('管理员会话已关闭或密码失效，请重新开启临时面板。');let j;try{j=await r.json()}catch{throw Error(`服务器响应异常（HTTP ${r.status}）`)}if(!r.ok)throw Error(j.error||`HTTP ${r.status}`);return j;}
async function refresh(){if(loading)return;loading=true;try{data=await request('/api/status');$('connection').textContent='已连接 · UTC '+data.time.replace('T',' ').slice(0,19);$('connection').className='good';if(data.job?.id!==lastJob){lastJob=data.job?.id||'';}jobBanner();render();}catch(e){$('connection').textContent=e.message;$('connection').className='bad';}finally{loading=false;}}
async function action(a,n=''){
 if(busy()||!data)return;
 let notes={ 'user.disable':'将禁用该用户的 VPS 代理和订阅，其他连接可能短暂中断。已下载的 WARP 凭证仍有效。','user.password':'将更换代理密码，旧配置将无法连接。需要刷新订阅；可能短暂中断其他连接。','user.add':'会重启代理服务，现有连接可能短暂中断。','user.enable':'会重启代理服务，现有连接可能短暂中断。','profile.rotate':'旧订阅 URL 立即失效；已下载的代理密码不会失效。','profile.revoke':'旧订阅 URL 立即失效并关闭订阅；不撤销已下载的代理密码或 WARP 私钥。','profile.off':'暂停下载配置；已下载配置仍可使用。','warp.enable':'同意 Cloudflare WARP 服务条款，并允许使用非官方 wgcf 为本人设备注册或复用凭证。','warp.reset':'同意 Cloudflare WARP 服务条款并重新注册本人设备；旧 WARP 凭证不会被远程撤销。','warp.disable':'从 sing-box 和 Shadowrocket 订阅移除 WARP，已下载的凭证仍可使用。','cdn.enable':'可能重启代理服务及采集器，连接可能短暂中断。','cdn.disable':'可能重启代理服务，CDN 节点将从新配置中移除。'};
 if(!confirm(`${labels[a]} ${n}\n${notes[a]||'确认执行此操作？'}`))return;
 posting=true;render();msg('');try{let j=await request('/api/action',{method:'POST',headers:{'Content-Type':'application/json','X-SBM-CSRF':data.csrf},body:JSON.stringify({action:a,name:n,confirm:true,accept_terms:['warp.enable','warp.reset'].includes(a)})});data.job=j.job;jobBanner();if(a==='user.add')addDraft='';msg('任务已提交，请查看上方状态。');}catch(e){msg(e.message,true);}finally{posting=false;await refresh();render();}}
function act(a,n,disabled=false,danger=false){return button(labels[a],()=>action(a,n),danger?'danger':'secondary',busy()||disabled);}
function statusText(s){return el('span',s==='active'?'运行中':s==='inactive'?'已停止':s==='failed'?'失败':s||'未知',s==='active'?'good':'bad');}
function metric(name,v){return append(el('div',undefined,'card'),el('small',name),el('div',v,'metric'));}
function overview(root){let t=data.traffic,rows=t.rows;let d=sum(rows,'today'),m=sum(rows,'month'),l=sum(rows,'total');root.append(append(el('div',undefined,'grid'),metric('今日流量 · UTC',t.available?gi(d[0]+d[1]):'未采集'),metric('本月流量',t.available?gi(m[0]+m[1]):'未采集'),metric('累计流量',t.available?gi(l[0]+l[1]):'未采集'),metric('启用用户',`${data.users.filter(u=>u.enabled).length} / ${data.users.length}`)));let c=card('服务状态');c.append(append(el('p'),el('strong','sing-box：'),statusText(data.proxy)),append(el('p'),el('strong','流量采集：'),statusText(data.collector)));c.append(el('p',data.accounting?'已启用多用户统计。':'尚未初始化，请在 SSH 执行 sing-box-manager user init，再重新打开面板。','muted'));root.append(c);trend(root,7);}
function userView(root){let c=card('用户管理');if(!data.accounting)c.append(el('p','先在 SSH 执行 sing-box-manager user init。'));let input=el('input');input.type='text';input.placeholder='例如 macbook';input.maxLength=32;input.value=addDraft;input.addEventListener('input',()=>addDraft=input.value);let add=button('新增用户',()=>{if(!/^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$/.test(addDraft)){msg('用户名仅允许 1–32 位字母、数字、下划线及连字符。',true);return;}action('user.add',addDraft)},'primary',busy()||!data.accounting);c.append(append(el('div',undefined,'line'),input,add));c.append(table(['用户','代理状态','订阅','WARP','操作'],data.users.map(u=>[u.name,u.enabled?'已启用':'已禁用',u.profile?'已启用':'关闭',u.warp==='enabled'?'已启用':u.warp==='disabled'?'保留凭证':'未配置',append(el('div',undefined,'actions'),act(u.enabled?'user.disable':'user.enable',u.name,u.name==='user'||!data.accounting,u.enabled),act('user.password',u.name,u.name==='user'||!data.accounting,true),act(u.warp==='enabled'?'warp.disable':'warp.enable',u.name,!data.accounting||(!u.enabled&&u.warp!=='enabled')),act('warp.reset',u.name,!data.accounting||!u.enabled||u.warp==='none',true))])));c.append(el('p','默认 user 的代理密码及状态仍通过 SSH 管理。WARP 不支持在本面板远程撤销已下载的凭证。','muted'));root.append(c);}
async function copy(input){try{await navigator.clipboard.writeText(input.value);msg('已复制订阅 URL，请妥善保管。')}catch{input.select();msg('请手动复制选中的 URL。')}}
async function showQR(user,file){try{let j=await request('/api/qr?'+new URLSearchParams({user,file}));$('qrimg').src='data:image/png;base64,'+j.png;$('qrname').textContent=user+' · '+names[file];$('qr').showModal()}catch(e){msg(e.message,true)}}
function profiles(root){let c=card('独立用户订阅');let select=el('select');data.users.forEach(u=>{let o=el('option',u.name);o.value=u.name;select.append(o)});if(!data.users.some(u=>u.name===selected))selected=data.users[0]?.name||'';select.value=selected;select.addEventListener('change',()=>{selected=select.value;render()});let u=data.users.find(u=>u.name===selected);c.append(append(el('div',undefined,'line'),el('strong','选择用户'),select));if(u){c.append(append(el('div',undefined,'actions'),act(u.profile?'profile.off':'profile.on',u.name,!data.accounting,u.profile),act('profile.rotate',u.name,!data.accounting,true),act('profile.revoke',u.name,!data.accounting,true)));c.append(el('p',u.enabled?(u.profile?'订阅已启用，地址只在临时面板开放期间可访问。':'订阅关闭。'):'用户已禁用，订阅不可访问。','muted'));c.append(el('p',u.warp==='enabled'&&u.enabled?'WARP 已加入该用户的 sing-box 与 Shadowrocket 订阅。':'WARP 未加入当前用户订阅。','muted'));Object.entries(u.urls).forEach(([file,url])=>{let input=el('input',undefined,'url');input.type='text';input.readOnly=true;input.value=url;input.setAttribute('aria-label',names[file]+' URL');let a=el('a','下载');a.href=url;a.download=file;a.rel='noreferrer';c.append(append(el('div',undefined,'line'),el('strong',names[file]),input,button('复制',()=>copy(input)),button('二维码',()=>showQR(u.name,file)),a))});}c.append(el('p','订阅 URL 等同于访问密码。轮换 Token 不会撤销已下载的代理凭证。','muted'));root.append(c);}
function svgEl(tag,attrs={},value){const node=document.createElementNS('http://www.w3.org/2000/svg',tag);Object.entries(attrs).forEach(([k,v])=>node.setAttribute(k,String(v)));if(value!==undefined)node.textContent=value;return node;}
function trendChart(rows,days){
 const wrap=el('div',undefined,'scroll trend-scroll');wrap.dataset.trendDays=String(days);wrap.tabIndex=0;wrap.setAttribute('aria-label','每日流量柱状图，可横向滚动');
 const w=days===30?1000:640,h=262,left=62,right=14,top=18,bottom=43,ph=h-top-bottom,pw=w-left-right,base=h-bottom,step=pw/Math.max(1,rows.length),bar=Math.min(34,step*.66),unit=1073741824;
 const peak=Math.max(0,...rows.map(r=>Number(r.up)+Number(r.down)))/unit;
 // 1/2/5 scale, four-ish intervals; keep zero data readable.
 const raw=peak>0?peak/4:0.25,pow=10**Math.floor(Math.log10(raw)),factor=raw/pow,tick=(factor<=1?1:factor<=2?2:factor<=5?5:10)*pow,max=Math.max(tick,Math.ceil(peak/tick)*tick),count=Math.round(max/tick);
 const svg=svgEl('svg',{viewBox:`0 0 ${w} ${h}`,class:`trend-chart trend-chart--${days}`,role:'group','aria-label':`最近 ${days} 天上传及下载堆叠柱状图（UTC）`});
 svg.append(svgEl('text',{x:left-10,y:11,'text-anchor':'end',class:'trend-axis'},'GiB'));
 for(let i=0;i<=count;i++){let y=base-ph*i/count,v=i*tick;svg.append(svgEl('line',{x1:left,y1:y,x2:w-right,y2:y,class:'trend-grid'}),svgEl('text',{x:left-8,y:y+4,'text-anchor':'end',class:'trend-axis'},Number(v.toPrecision(3)).toString()));}
 const detail=el('p',undefined,'trend-detail');detail.setAttribute('aria-live','polite');
 const label=r=>`${r.day} UTC · 上传 ${gi(r.up)} · 下载 ${gi(r.down)} · 合计 ${gi(Number(r.up)+Number(r.down))}`;
 const select=(r)=>{trendSelected[days]=r.day;detail.textContent=label(r);svg.querySelectorAll('.trend-day').forEach(g=>g.classList.toggle('selected',g.dataset.day===r.day));};
 rows.forEach((r,i)=>{const x=left+step*(i+.5),up=Number(r.up)/unit/max*ph,down=Number(r.down)/unit/max*ph;
  const g=svgEl('g',{class:'trend-day',tabindex:0,role:'button','aria-label':label(r),'data-day':r.day,'data-trend-key':`day-${days}-${r.day}`});
  g.append(svgEl('title',{},label(r)),svgEl('rect',{x:x-bar/2,y:base-down,width:bar,height:down,class:'trend-down'}),svgEl('rect',{x:x-bar/2,y:base-down-up,width:bar,height:up,class:'trend-up'}),svgEl('rect',{x:x-step/2+1,y:top,width:Math.max(1,step-2),height:ph,class:'trend-target'}));
  g.addEventListener('mouseenter',()=>select(r));g.addEventListener('focus',()=>select(r));g.addEventListener('click',()=>select(r));g.addEventListener('keydown',e=>{if(e.key==='Enter'||e.key===' '){e.preventDefault();select(r);}});svg.append(g);
  if(days===7||i%3===0||i===rows.length-1&&i%3!==1)svg.append(svgEl('text',{x,y:base+17,'text-anchor':'middle',class:'trend-axis'},r.day.slice(5)));
 });
 wrap.append(svg);const chosen=rows.find(r=>r.day===trendSelected[days])||rows[rows.length-1];if(chosen)select(chosen);else detail.textContent='暂无每日流量记录。';
 const legend=el('div',undefined,'trend-legend');for(const [name,cls] of [['上传','trend-up'],['下载','trend-down']])legend.append(append(el('span'),el('span',undefined,`trend-swatch ${cls}`),document.createTextNode(name)));
 return append(el('div'),legend,wrap,detail);
}
function trend(root,days){
 const c=el('div',undefined,'card'),heading=append(el('div',undefined,'trend-heading'),el('h2',`最近 ${days} 天流量（UTC）`));c.append(heading);
 if(!data.traffic.available){c.append(el('p','暂无可读流量数据库。'));root.append(c);return;}
 const rows=data.traffic.days.slice(-days),controls=el('div',undefined,'actions trend-toggle');controls.setAttribute('role','group');controls.setAttribute('aria-label','流量显示方式');
 for(const [value,name] of [['chart','柱状图'],['table','表格']]){const b=button(name,()=>{trendModes[days]=value;render()},'secondary');b.setAttribute('aria-pressed',String(trendModes[days]===value));b.dataset.trendKey=`mode-${days}-${value}`;controls.append(b);}heading.append(controls);
 const [up,down]=rows.reduce((a,r)=>[a[0]+Number(r.up),a[1]+Number(r.down)],[0,0]);c.append(el('p',`期间合计 ${gi(up+down)} · 上传 ${gi(up)} · 下载 ${gi(down)}`,'trend-summary'));
 if(trendModes[days]==='table'){
  const t=table(['日期（UTC）','上传','下载','合计'],rows.map(r=>[r.day,gi(r.up),gi(r.down),gi(Number(r.up)+Number(r.down))]),'trend-table');
  const foot=el('tfoot'),tr=el('tr');['合计',gi(up),gi(down),gi(up+down)].forEach(v=>tr.append(el('td',v)));foot.append(tr);t.querySelector('table').append(foot);c.append(t);
 }else c.append(trendChart(rows,days));
 c.append(el('p','包含 UTC 今日（尚未结束）；无记录日期按 0 展示，不代表采集服务一直在线。','muted'));root.append(c);
 const scroller=c.querySelector('.trend-scroll');if(scroller)scroller.scrollLeft=trendScroll[days]||0;
}
function trafficView(root){let c=card('流量统计');let controls=el('div',undefined,'actions');Object.entries({today:'今日',month:'本月',total:'累计'}).forEach(([v,l])=>controls.append(button(l,()=>{period=v;render()},v===period?'primary':'secondary')));c.append(controls);if(!data.traffic.available){c.append(el('p',data.traffic.error||'暂无流量数据。请检查采集服务。'));root.append(c);return;}let rows=data.traffic.rows, totals=new Map(data.users.map(u=>[u.name,[0,0]]));for(let r of rows){let v=totals.get(r.user)||[0,0];totals.set(r.user,[v[0]+r[period][0],v[1]+r[period][1]])}let s=sum(rows,period);c.append(el('h3',`合计 ${gi(s[0]+s[1])}`));c.append(table(['用户','上传','下载','合计'],[...totals.entries()].map(([n,[u,d]])=>[n,gi(u),gi(d),gi(u+d)])));c.append(el('h3','按用户 / 协议'));c.append(table(['用户','协议','上传','下载','合计'],rows.map(r=>[r.user,r.protocol,gi(r[period][0]),gi(r[period][1]),gi(r[period][0]+r[period][1])])));let m=data.traffic.meta;c.append(el('p',`采集状态：${m.status||'未知'}；最后事件 UTC：${m.last_event_utc||'暂无'}；断线次数：${m.disconnects||'0'}。`,'muted'));if(m.warning)c.append(el('p',m.warning,'bad'));c.append(el('p','按代理业务字节统计，可能因断线或重启漏记；不等于 VPS 计费流量。不包含 WARP 直连。','muted'));root.append(c);trend(root,30);}
function lines(root){let c=card('代理线路');c.append(table(['协议','端口','状态'],data.protocols.map(p=>[p.name,p.port,data.proxy==='active'?'已配置 / 服务运行中':'已配置 / 服务未确认运行'])));c.append(el('p','WARP 为客户端独立出口，按用户启用。','muted'));root.append(c);let d=card('Cloudflare CDN');if(data.cdn){let x=data.cdn;d.append(el('p',`${x.domain}:${x.port} · ${x.enabled?'已启用':'已禁用'} · ${x.cert_mode}`),el('p',`证书到期：${x.expires||'无法读取'}`),append(el('div',undefined,'actions'),act(x.enabled?'cdn.disable':'cdn.enable','',false,x.enabled),act('cdn.test','',!x.enabled)));}else d.append(el('p','未配置 CDN。请在 SSH 运行 sing-box-manager cdn setup。'));d.append(el('p','证书申请、续期、DNS 设置和防火墙仍通过 SSH 管理；页面不会接收 Cloudflare API Token。','muted'));root.append(d);}
function render(){if(!data)return;let root=$('content');let focused=document.activeElement;if(focused?.tagName==='INPUT'&&root.contains(focused)&&!posting)return;const key=root.contains(focused)?focused?.dataset?.trendKey:null;root.querySelectorAll('.trend-scroll').forEach(x=>{trendScroll[x.dataset.trendDays]=x.scrollLeft});root.replaceChildren();({overview,users:userView,profiles,traffic:trafficView,lines}[tab])(root);if(key){const next=[...root.querySelectorAll('[data-trend-key]')].find(x=>x.dataset.trendKey===key);if(next)next.focus({preventScroll:true});}}
document.querySelectorAll('nav button').forEach(b=>b.addEventListener('click',()=>{tab=b.dataset.tab;document.querySelectorAll('nav button').forEach(x=>x.setAttribute('aria-pressed',String(x===b)));render()}));$('reload').addEventListener('click',refresh);$('qrclose').addEventListener('click',()=>$('qr').close());$('qr').addEventListener('close',()=>{$('qrimg').removeAttribute('src')});refresh();setInterval(()=>{if($('autorefresh').checked&&!posting&&!document.hidden)refresh()},5000);
JSWEB
 local f
 for f in dashboard.html dashboard.css dashboard.js; do
  chown root:"$NGROUP" "$WEB/$f.new"; chmod 0640 "$WEB/$f.new"; mv -f "$WEB/$f.new" "$WEB/$f"
 done
 if command -v restorecon >/dev/null; then restorecon -RF "$WEB" "$BIN"; fi
 openssl rand -hex 32 > "$N/web-api.key"; chmod 0600 "$N/web-api.key"
 cat > "/etc/systemd/system/$WEBAPI" <<EOF
[Unit]
Description=sing-box Manager private web API
PartOf=$PANEL
StopWhenUnneeded=yes
[Service]
Type=simple
User=root
Group=$NGROUP
UMask=0077
RuntimeDirectory=sing-box-manager-web
RuntimeDirectoryMode=0750
ExecStart=/usr/bin/python3 $BIN/web-api.py serve
Restart=no
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths=$D /run/sing-box-manager-web
RestrictAddressFamilies=AF_UNIX
TimeoutStopSec=5s
EOF
 chmod 0644 "/etc/systemd/system/$WEBAPI"
}
# Systemd enforces the deadline even after the SSH session exits. No persistent plaintext password.
panel_policy(){
 local minutes=$1 dependency=''
 if [[ -s $N/web-api.key ]]; then
  dependency="[Unit]
Requires=$WEBAPI
After=$WEBAPI"
 fi
 install -d -m 0755 "$(dirname "$PANEL_DROPIN")"
 cat > "$PANEL_DROPIN" <<EOF
$dependency
[Service]
Restart=no
RuntimeMaxSec=${minutes}min
KillSignal=SIGTERM
TimeoutStopSec=5s
ExecStartPre=/usr/bin/test -s $N/htpasswd
ExecStopPost=/usr/bin/rm -f $N/htpasswd $D/panel-login.txt $N/web-api.key
ExecStopPost=-/usr/bin/systemctl --no-block stop $WEBAPI
EOF
 chmod 0644 "$PANEL_DROPIN"
 systemctl daemon-reload
}
panel_close(){
 # Stop first, then invalidate any legacy login and disable startup on boot.
 systemctl disable --now "$PANEL" || fail 'Cannot stop/disable panel; inspect systemctl status.'
 if [[ -f /etc/systemd/system/$WEBAPI ]]; then systemctl stop "$WEBAPI" || fail 'Cannot stop web API.'; fi
 rm -f "$N/htpasswd" "$D/panel-login.txt" "$N/web-api.key"
 panel_policy 15
 systemctl reset-failed "$PANEL" 2>/dev/null || true
 log 'Panel closed; previous login invalidated. Proxy and certificate timer unchanged. Submitted web actions continue independently.'
}
panel_open() (
 local minutes=${1:-15} password h p code path ok=0
 [[ $# -le 1 && $minutes =~ ^[1-9][0-9]{0,2}$ ]] && (( minutes <= 120 )) || fail 'Use panel open [minutes], 1-120.'
 h=$(state domain); p=$(state panel_port)
 panel_close
 # Never leave a running panel or reusable login after a failed open.
 trap 'if [[ $ok != 1 ]]; then systemctl stop "$PANEL" || warn "Cannot stop panel; inspect systemctl status immediately."; systemctl stop "$WEBAPI" 2>/dev/null || true; rm -f "$N/htpasswd" "$D/panel-login.txt" "$N/web-api.key"; fi' EXIT
 trap 'exit 130' INT
 trap 'exit 143' TERM
 free_port t "$p"
 if [[ ${PANEL_STATIC:-0} != 1 ]]; then panel_web_install; else log 'Static panel fallback requested.'; fi
 panel_policy "$minutes"
 password=$(openssl rand -hex 18)
 printf '%s\n' "$password" | htpasswd -i -B -C 10 -c "$N/htpasswd" admin >/dev/null
 chown root:"$NGROUP" "$N/htpasswd"; chmod 0640 "$N/htpasswd"
 if command -v restorecon >/dev/null; then restorecon -F "$N/htpasswd"; fi
 copy_panel_cert; refresh; nginx_conf
 firewall "$p/tcp"
 systemctl start "$PANEL"; wait_active "$PANEL" || fail 'Panel did not start.'
 local paths=(/ /outbounds.json /client.json /client-tun.json /client-mixed.json)
 if [[ -s $N/web-api.key ]]; then paths+=(/api/status /dashboard.html /dashboard.js /dashboard.css); fi
 for path in "${paths[@]}"; do
  code=$(curl -q -sS --max-time 10 --resolve "$h:$p:127.0.0.1" --noproxy '*' -o /dev/null -w '%{http_code}' "https://$h:$p$path")
  [[ $code == 401 ]] || fail "Panel authentication check failed ($path: $code)."
 done
 code=$(printf 'user = "admin:%s"\n' "$password" | curl -q --config - -sS --max-time 10 --resolve "$h:$p:127.0.0.1" --noproxy '*' -o /dev/null -w '%{http_code}' "https://$h:$p/")
 [[ $code == 200 ]] || fail 'Authenticated page check failed.'
 if [[ -s $N/web-api.key ]]; then
  code=$(printf 'user = "admin:%s"\n' "$password" | curl -q --config - -sS --max-time 25 --resolve "$h:$p:127.0.0.1" --noproxy '*' -o /dev/null -w '%{http_code}' "https://$h:$p/api/status")
  [[ $code == 200 ]] || fail "Dynamic Web API health check failed (HTTP $code). Inspect journalctl -u $WEBAPI; static fallback: PANEL_STATIC=1 sing-box-manager panel open $minutes"
  log 'Dynamic Web API authentication and availability check passed.'
 fi
 # Verify a published token without the admin password, and reject an unknown token.
 # Do not print secret paths in logs. Existing EXIT trap closes the panel on failure.
 if accounting_enabled; then
  path=$(runhelper account-info probe-path) || fail 'Cannot determine profile health-check path.'
  if [[ -n $path ]]; then
   code=$(curl -q -sS --max-time 10 --resolve "$h:$p:127.0.0.1" --noproxy '*' -o /dev/null -w '%{http_code}' "https://$h:$p$path")
   [[ $code == 200 ]] || fail "Remote profile health check failed (HTTP $code). Check subscription directory permissions and SELinux."
   local invalid_token; invalid_token=$(openssl rand -hex 32)
   code=$(curl -q -sS --max-time 10 --resolve "$h:$p:127.0.0.1" --noproxy '*' -o /dev/null -w '%{http_code}' "https://$h:$p/profile/$invalid_token/client-tun.json")
   [[ $code == 404 ]] || fail "Invalid remote profile token health check failed (HTTP $code)."
   log 'Remote profile authentication/availability check passed.'
  fi
 fi
 printf '\nURL: https://%s:%s/\nUsername: admin\nTemporary password: %s\nLifetime: %s minutes from service start (includes checks).\nPassword is shown only once.\nClose early: sing-box-manager panel close\n' "$h" "$p" "$password" "$minutes"
 if [[ -s $D/subscription.token ]]; then warn 'Existing subscription token can access the subscription while the panel is open; use subscription off to revoke it.'; fi
 unset password
 ok=1
)
panel_setup(){
 local h p; h=$(state domain); p=$(state panel_port)
 install -d -o root -g "$NGROUP" -m 0750 "$N" "$WEB"
 copy_panel_cert; refresh; selinux_panel; nginx_conf
 cat > "/etc/systemd/system/$PANEL" <<EOF
[Unit]
Description=sing-box Manager private HTTPS panel
After=network.target
[Service]
Type=simple
ExecStartPre=/usr/sbin/nginx -t -c $N/nginx.conf
ExecStart=/usr/sbin/nginx -c $N/nginx.conf -g 'daemon off;'
ExecReload=/usr/sbin/nginx -c $N/nginx.conf -s reload
KillSignal=SIGTERM
Restart=no
[Install]
WantedBy=multi-user.target
EOF
 systemctl daemon-reload
 panel_close
 log 'Panel installed but not listening. Run sing-box-manager panel open when needed.'
}
congestion(){
 local algo=${1:-}; if [[ -z $algo ]]; then sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc; return; fi
 [[ $algo == bbr || $algo == cubic ]] || fail 'Use bbr or cubic.'
 modprobe "tcp_$algo" 2>/dev/null || true; modprobe sch_fq 2>/dev/null || true
 sysctl -n net.ipv4.tcp_available_congestion_control | grep -qw "$algo" || fail "$algo not supported by this kernel."
 local old q; old=$(sysctl -n net.ipv4.tcp_congestion_control); q=$(sysctl -n net.core.default_qdisc)
 if ! sysctl -w "net.core.default_qdisc=fq" "net.ipv4.tcp_congestion_control=$algo"; then
  sysctl -w "net.core.default_qdisc=$q" "net.ipv4.tcp_congestion_control=$old" || true; fail 'Kernel rejected setting.'
 fi
 printf 'net.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = %s\n' "$algo" > "$SYS"
 sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc
}
# Allow a downloaded manager to run directly from its intended installation path.
# Retain conflict protection for foreign binaries, units and managed data.
preflight_install(){
 local src=${BASH_SOURCE[0]} p found=0
 [[ -f $src ]] || fail 'Save the manager as a regular file before installation (curl -o); do not use process substitution or a pipe.'
 if command -v sing-box >/dev/null 2>&1; then
  warn "Conflict: sing-box executable: $(command -v sing-box)"; found=1
 fi
 if systemctl cat sing-box.service >/dev/null 2>&1; then
  warn 'Conflict: existing sing-box.service'; found=1
 fi
 for p in /etc/sing-box-oneclick /etc/sing-box/config.json "$D" "$BIN" "$N" "$WEB" "$SYS" "$HOOK" "$PANEL_DROPIN" /var/www/sing-box-manager-subscription; do
  if [[ -e $p || -L $p ]]; then warn "Conflict: $p"; found=1; fi
 done
 if [[ -e $SELF || -L $SELF ]]; then
  if [[ ! -f $SELF || -L $SELF || ! $src -ef $SELF ]]; then
   warn "Conflict: $SELF exists and is not the regular manager file being executed"; found=1
  fi
 fi
 (( found == 0 )) || fail 'Existing sing-box or conflicting managed paths. No automatic migration. See conflict details above.'
}
install_manager_self(){
 local src=${BASH_SOURCE[0]}
 if [[ -f $SELF && ! -L $SELF && $src -ef $SELF ]]; then
  chmod 0755 "$SELF"
 else
  install -m 0755 "$(readlink -f "$src")" "$SELF"
 fi
}
install_all(){
 if [[ -f $D/managed ]]; then fail 'Managed or partial installation exists. Use status/doctor, or uninstall before reinstalling.'; fi
 preflight_install
 local h=${1:-} email=${2:-} version=${3:-latest} p rule
 [[ -n $h ]] || read -rp 'DNS domain: ' h; h=${h,,}
 [[ -n $email ]] || read -rp 'ACME email: ' email
 [[ $h =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ && ${#h} -le 253 ]] || fail 'Invalid domain.'
 [[ $email =~ ^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$ ]] || fail 'Invalid email.'
 [[ ${ENABLE_PANEL:-1} =~ ^[01]$ ]] || fail 'ENABLE_PANEL must be 0 or 1.'
 for p in "${TROJAN_PORT:-443}" "${HY2_PORT:-443}" "${ANYTLS_PORT:-8443}" "${PANEL_PORT:-9443}"; do port_ok "$p" || fail 'Invalid port.'; done
 for p in "$UNIT" "$PANEL" "$TIMER" sing-box-manager-renew.service; do [[ ! -e /etc/systemd/system/$p ]] || fail "Existing unit: $p"; done
 if [[ ${ENABLE_PANEL:-1} == 1 ]] && { command -v nginx >/dev/null || [[ -d /etc/nginx ]]; }; then
  [[ ${REUSE_NGINX:-0} == 1 ]] || fail 'Existing Nginx detected. Use ENABLE_PANEL=0, a fresh VPS, or REUSE_NGINX=1 for an inactive package.'
  if systemctl is-active --quiet nginx.service || pgrep -x nginx >/dev/null; then fail 'Existing Nginx is running; will not stop or replace it.'; fi
 fi
 prereqs
 free_port t 80
 # Validate generated state before committing changes to the managed installation.
 local tmp; tmp=$(mktemp -d)
 if ! helper init "$tmp" "$WEB" "$h" "$email" "${TROJAN_PORT:-443}" "${HY2_PORT:-443}" "${ANYTLS_PORT:-8443}" "${PANEL_PORT:-9443}" "${PROTOCOLS:-trojan,hysteria2,anytls}" "${ENABLE_PANEL:-1}"; then rm -rf "$tmp"; fail 'Invalid protocol or port configuration.'; fi
 local rules; rules=$(helper rules "$tmp" "$WEB" "$tmp/state.json")
 while read -r rule; do [[ -n $rule ]] || continue; if [[ $rule == */tcp ]]; then free_port t "${rule%/*}"; else free_port u "${rule%/*}"; fi; done <<< "$rules"
 if [[ ${ENABLE_PANEL:-1} == 1 ]]; then free_port t "${PANEL_PORT:-9443}"; fi
 install -d -m 0700 "$D"; touch "$D/managed"; mv "$tmp/state.json" "$S"; mv "$tmp/config.json" "$C"; rmdir "$tmp"
 # Mark ownership before any installed services, so uninstall can clean a partial installation.
 install -d -m 0755 "$BIN/versions"
 install_manager_self
 if [[ $(state panel) == True ]]; then panel_deps; fi
 free_port t 80
 firewall 80/tcp
 while read -r rule; do [[ -n $rule ]] && firewall "$rule"; done <<< "$rules"
 log 'Request TLS certificate; public DNS and TCP 80 must already work.'
 certbot certonly --standalone --preferred-challenges http --non-interactive --agree-tos --email "$email" --cert-name "$h" -d "$h" --keep-until-expiring
 version=$(fetch_version "$version") || fail 'Release download or validation failed.'
 activate "$version"; check_config
 cat > "/etc/systemd/system/$UNIT" <<EOF
[Unit]
Description=sing-box Manager proxy
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
ExecStartPre=$BIN/current/sing-box check -c $C
ExecStart=$BIN/current/sing-box run -c $C
Restart=on-failure
RestartSec=3
LimitNOFILE=65536
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
[Install]
WantedBy=multi-user.target
EOF
 systemctl daemon-reload; systemctl enable --now "$UNIT"; wait_active "$UNIT" || fail 'Proxy failed to start.'
 if [[ $(state panel) == True ]]; then panel_setup; else refresh; fi
 install -d -m 0755 "$(dirname "$HOOK")"
 cat > "$HOOK" <<EOF
#!/bin/sh
[ "\${RENEWED_LINEAGE:-}" = "/etc/letsencrypt/live/$h" ] || exit 0
exec $SELF _renew-hook
EOF
 chmod 0755 "$HOOK"
 cat > /etc/systemd/system/sing-box-manager-renew.service <<EOF
[Unit]
Description=Renew sing-box Manager TLS certificate
[Service]
Type=oneshot
ExecStart=/usr/bin/certbot renew --cert-name $h --quiet
EOF
 cat > "/etc/systemd/system/$TIMER" <<'EOF'
[Unit]
Description=Check sing-box Manager certificate twice daily
[Timer]
OnCalendar=*-*-* 03,15:00:00
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
 systemctl daemon-reload; systemctl enable --now "$TIMER"
 # Optional optimization must not undo a working installation on unsupported kernels.
 ( congestion bbr ) || warn 'BBR unavailable or blocked; current TCP settings retained.'
 touch "$D/ready"
 log 'Installation finished. Provider firewall must also allow the configured ports.'
 panel_info
 printf 'Client links: sudo sing-box-manager client\nManagement: sudo sing-box-manager\n'
}
backup(){
 managed; install -d -m 0700 "$BACK"
 local path; path=$(mktemp -d "$BACK/$(date +%Y%m%d-%H%M%S)-XXXXXX")
 if [[ -d $D/certs ]]; then cp -a "$D/certs" "$path/"; fi
 cp -p "$S" "$C" "$path/"; [[ ! -f $D/client-ipv6.mode ]] || cp -p "$D/client-ipv6.mode" "$path/"; readlink "$BIN/current" > "$path/version.txt"; find "$path" -type f -exec chmod 0600 {} +
 printf '%s\n' "$path"
}
apply_candidate(){
 local path rule previous next
 check_config "$D/candidate.json" || fail 'Candidate rejected by sing-box.'
 previous=$(runhelper rules "$S"); next=$(runhelper rules "$D/candidate.state")
 while read -r rule; do
  [[ -n $rule ]] || continue
  if ! grep -Fxq "$rule" <<< "$previous"; then
   if [[ $rule == */tcp ]]; then free_port t "${rule%/*}"; else free_port u "${rule%/*}"; fi
   firewall "$rule"
  fi
 done <<< "$next"
 path=$(backup); log "Previous configuration saved: $path"
 mv -f "$D/candidate.state" "$S"; mv -f "$D/candidate.json" "$C"
 if systemctl restart "$UNIT" && wait_active "$UNIT" && refresh; then log 'Configuration applied; obsolete firewall rules intentionally retained.'; return; fi
 warn 'Change failed; restoring previous config.'
 cp -p "$path/state.json" "$S"; cp -p "$path/config.json" "$C"
 systemctl restart "$UNIT"; wait_active "$UNIT"; refresh
 fail 'Change rolled back. Inspect logs.'
}
change(){
 managed; local action=$1 p=${2:-} v=${3:-} confirm
 if [[ $action == password ]]; then
  p=${p:-all}
  p=${p,,}
  if [[ $p == all && -z $v ]]; then v=--prompt; fi
 fi
 [[ $p == trojan || $p == hysteria2 || $p == anytls || ( $action == password && $p == all ) ]] || fail 'Invalid protocol.'
 if [[ $action == port ]]; then port_ok "$v" || fail 'Invalid port.'; fi
 if [[ $action == password ]]; then
  (( $# <= 3 )) || fail 'Usage: password [trojan|hysteria2|anytls|all] [--prompt|--random|PASSWORD]'
  if [[ $v == --prompt ]]; then
   read -rsp 'New password (blank=random): ' v || fail 'Cannot read password.'; echo >&2
   if [[ -n $v ]]; then
    read -rsp 'Confirm password: ' confirm || fail 'Cannot read confirmation.'; echo >&2
    [[ $v == "$confirm" ]] || fail 'Passwords do not match.'
   fi
   if [[ -z $v ]]; then
    runhelper candidate "$action" "$p" random; apply_candidate; return
   fi
  elif [[ -z $v || $v == --random ]]; then
   runhelper candidate "$action" "$p" random; apply_candidate; return
  fi
  [[ $v =~ ^[!-~]{8,128}$ ]] || fail 'Password must be 8-128 printable ASCII characters without spaces.'
  runhelper candidate "$action" "$p" custom 3<<<"$v"
  unset v confirm
 else
  runhelper candidate "$action" "$p" "$v"
 fi
 apply_candidate
}
version_change(){
 managed; local old v; old=$(basename "$(readlink "$BIN/current")")
 v=$1; [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && -x $BIN/versions/$v/sing-box ]] || fail 'Version unavailable.'
 [[ $v != "$old" ]] || { log "Already running $v"; return; }
 "$BIN/versions/$v/sing-box" check -c "$C" || fail 'Version incompatible with current config.'
 backup >&2; activate "$v"
 if systemctl restart "$UNIT" && wait_active "$UNIT"; then printf '%s\n' "$old" > "$D/previous-version"; log "Activated $v; previous $old"; return; fi
 activate "$old"; systemctl restart "$UNIT"; wait_active "$UNIT"; fail "Version change failed; restored $old."
}
panel_info(){
 managed; if [[ $(state panel) != True ]]; then echo 'Panel disabled.'; return; fi
 printf 'Panel: https://%s:%s/\nUsername: admin\n' "$(state domain)" "$(state panel_port)"
 if [[ ! -f $PANEL_DROPIN ]]; then
  warn 'Legacy panel policy: may be always on. Run panel close to migrate, or panel open to start a temporary session.'
 fi
 if systemctl is-active --quiet "$PANEL"; then
  echo 'Status: OPEN'
  systemctl show "$PANEL" -p ActiveEnterTimestamp -p RuntimeMaxUSec
 else echo 'Status: CLOSED'; fi
 echo 'Temporary password is shown only on open. Run panel open [minutes] to create a new session.'
 if [[ -s $D/subscription.token ]]; then echo 'Subscription enabled; accessible only while panel is running.'; fi
}
panel_cmd(){
 managed; [[ $(state panel) == True ]] || fail 'Panel disabled at install; reinstall with ENABLE_PANEL=1 to enable.'
 case ${1:-info} in
  info) panel_info;;
  refresh) refresh;;
  open|start|password) shift; panel_open "$@";;
  close|stop) [[ $# == 1 ]] || fail 'Usage: panel close'; panel_close;;
  *) fail 'panel info|refresh|open [minutes]|close';;
 esac
}
subscription(){
 managed; [[ $(state panel) == True ]] || fail 'Panel disabled.'
 local action=${1:-info} tmp old=''; tmp=$(mktemp -d)
 [[ ! -f $D/subscription.token ]] || cp -p "$D/subscription.token" "$tmp/token"
 cp -p "$N/nginx.conf" "$tmp/nginx.conf"
 case $action in
  info) rm -rf "$tmp"; if [[ -s $D/subscription.token ]]; then printf 'https://%s:%s/sub/%s\n' "$(state domain)" "$(state panel_port)" "$(cat "$D/subscription.token")"; else echo 'Subscription disabled.'; fi; return;;
  on) [[ -s $D/subscription.token ]] || openssl rand -hex 32 > "$D/subscription.token";;
  rotate) openssl rand -hex 32 > "$D/subscription.token";;
  off) rm -f "$D/subscription.token";;
  *) rm -rf "$tmp"; fail 'subscription on|off|rotate|info';;
 esac
 # Test before reload; if it fails, restore previous routing and content.
 if refresh && nginx_conf && { ! systemctl is-active --quiet "$PANEL" || systemctl reload "$PANEL"; }; then
  [[ $action != off ]] || rm -f /var/www/sing-box-manager-subscription
  rm -rf "$tmp"; log 'Subscription setting updated. Treat URL as a password. It is reachable only while the panel is open.'; return
 fi
 rm -f "$D/subscription.token"; [[ ! -f $tmp/token ]] || cp -p "$tmp/token" "$D/subscription.token"
 cp -p "$tmp/nginx.conf" "$N/nginx.conf"; refresh; if systemctl is-active --quiet "$PANEL"; then systemctl reload "$PANEL"; fi
 rm -rf "$tmp"; fail 'Subscription change rolled back.'
}
accounting_enabled(){ python3 -c 'import json,sys; sys.exit(0 if "accounting" in json.load(open(sys.argv[1])) else 1)' "$S"; }
install_collector(){
 if ! /usr/bin/python3 -c 'import grpc' 2>/dev/null; then
  if [[ $FAMILY == apt ]]; then apt-get update; apt-get install -y --no-install-recommends python3-grpcio
  else dnf install -y python3-grpcio; fi
 fi
 /usr/bin/python3 -c 'import grpc' || fail 'Python grpcio unavailable; no proxy changes applied.'
 install -d -m 0755 "$BIN"
 cat > "$BIN/traffic.py.new" <<'PYTRAFFIC'
#!/usr/bin/env python3
"""Best-effort accounting for sing-box native daemon API v4 (1.14.9).
Only connection ID, authenticated user, protocol and byte counts are persisted.
Source: https://github.com/SagerNet/sing-box/blob/v1.14.9/daemon/started_service.proto
"""
import datetime as dt
import json
import os
import pathlib
import sqlite3
import sys
import time

D = pathlib.Path(os.environ.get('SBM_DATA_DIR', '/etc/sing-box-manager'))
DB = D / 'traffic.sqlite3'

def varint(n):
    out = bytearray()
    while n > 127:
        out.append((n & 127) | 128); n >>= 7
    out.append(n)
    return bytes(out)

def fields(buf):
    """Decode the needed protobuf wire types, skip unknown scalar fields."""
    pos = 0
    def vi():
        nonlocal pos
        val = 0
        for shift in range(0, 70, 7):
            if pos >= len(buf): raise ValueError('truncated varint')
            b = buf[pos]; pos += 1; val |= (b & 127) << shift
            if not b & 128: return val
        raise ValueError('invalid varint')
    while pos < len(buf):
        key = vi(); num, wire = key >> 3, key & 7
        if not num: raise ValueError('invalid field')
        if wire == 0: val = vi()
        elif wire in (1, 2, 5):
            n = vi() if wire == 2 else (8 if wire == 1 else 4)
            if pos + n > len(buf): raise ValueError('truncated field')
            val = buf[pos:pos+n]; pos += n
        else: raise ValueError('unsupported wire type')
        yield num, val

def textval(x): return x.decode('utf-8') if isinstance(x, bytes) else ''
def day(): return dt.datetime.now(dt.timezone.utc).date().isoformat()

def connect_db():
    os.umask(0o077)
    db = sqlite3.connect(DB, timeout=15)
    db.execute('PRAGMA journal_mode=WAL')
    db.execute('PRAGMA synchronous=FULL')
    db.executescript('''CREATE TABLE IF NOT EXISTS seen(id TEXT PRIMARY KEY,user TEXT,protocol TEXT,up INTEGER,down INTEGER,closed INTEGER,touched INTEGER);
    CREATE TABLE IF NOT EXISTS daily(day TEXT,user TEXT,protocol TEXT,up INTEGER,down INTEGER,PRIMARY KEY(day,user,protocol));
    CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY,value TEXT);''')
    return db

def meta(db,k,v): db.execute('INSERT INTO meta VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value',(k,str(v)))

def ingest(db,stream,raw):
    """NEW/CLOSED carry cumulative counters, UPDATE carries deltas relative to this stream."""
    now=int(time.time()); today=day()
    items=list(fields(raw))
    if any(n==2 and v for n,v in items): stream.clear()
    with db:
        for n,b in items:
            if n!=1: continue
            event=dict(fields(b)); typ=event.get(1,0); cid=textval(event.get(2,b''))
            if not cid or len(cid)>128: continue
            if typ not in (0,1,2): continue
            if 3 in event:
                c=dict(fields(event[3])); user=textval(c.get(10,b'')) or '(unattributed)'; proto=textval(c.get(3,b'')) or '(unknown)'
                if proto not in ('trojan','hysteria2','anytls'): continue
                if proto=='trojan' and textval(c.get(2,b''))=='trojan-ws-cdn-in': proto='trojan-ws-cdn'
                up,down=c.get(16,0),c.get(17,0)
                closed=bool(c.get(13,0) or typ==2)
                if not closed: stream[cid]=(user,proto,up,down)
            elif typ==1 and cid in stream:
                user,proto,up,down=stream[cid]
                up+=event.get(4,0); down+=event.get(5,0); closed=False
                stream[cid]=(user,proto,up,down)
            else:
                if typ==2:
                    stream.pop(cid,None)
                    # A close without totals may lose the final bytes. Track uncertainty.
                    db.execute("INSERT INTO meta VALUES('incomplete_close','1') ON CONFLICT(key) DO UPDATE SET value=CAST(value AS INTEGER)+1")
                    db.execute('UPDATE seen SET closed=1,touched=? WHERE id=?',(now,cid))
                continue
            if not (isinstance(up,int) and isinstance(down,int) and 0<=up<2**63 and 0<=down<2**63): continue
            old=db.execute('SELECT user,protocol,up,down,closed FROM seen WHERE id=?',(cid,)).fetchone()
            if old and (old[0],old[1])!=(user,proto):
                meta(db,'warning','Connection identity mismatch; ignored'); continue
            du=max(0,up-(old[2] if old else 0)); dd=max(0,down-(old[3] if old else 0))
            db.execute('INSERT INTO seen VALUES(?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET up=max(up,excluded.up),down=max(down,excluded.down),closed=max(closed,excluded.closed),touched=excluded.touched',(cid,user,proto,up,down,int(closed),now))
            if du or dd:
                db.execute('INSERT INTO daily VALUES(?,?,?,?,?) ON CONFLICT(day,user,protocol) DO UPDATE SET up=up+excluded.up,down=down+excluded.down',(today,user,proto,du,dd))
            if closed: stream.pop(cid,None)
        meta(db,'last_event_utc',dt.datetime.now(dt.timezone.utc).isoformat())

def collect():
    import grpc
    db=connect_db()
    while True:
        channel=None
        try:
            s=json.loads((D/'state.json').read_text()); api=s['accounting']
            channel=grpc.insecure_channel('127.0.0.1:'+str(api['port']),options=[('grpc.enable_retries',0),('grpc.max_receive_message_length',32*1024*1024),('grpc.keepalive_time_ms',60000)])
            auth=(('authorization','Bearer '+api['secret']),)
            version=dict(fields(channel.unary_unary('/daemon.StartedService/GetVersion')(b'',metadata=auth,timeout=8)))
            if version.get(2)!=4: raise RuntimeError('Unsupported native API schema (expected v4)')
            with db:
                meta(db,'status','connected'); meta(db,'last_connect_utc',dt.datetime.now(dt.timezone.utc).isoformat())
                # Closed-history replay is bounded upstream; retain dedup records for 30 days.
                db.execute('DELETE FROM seen WHERE closed=1 AND touched<?',(int(time.time())-30*86400,))
            print('Connected to native API v4',flush=True)
            call=channel.unary_stream('/daemon.StartedService/SubscribeConnections')
            stream={}
            # Interval is Go time.Duration, in nanoseconds; stream also emits close events promptly.
            for raw in call(b'\x08'+varint(2_000_000_000),metadata=auth): ingest(db,stream,raw)
            raise RuntimeError('stream ended')
        except Exception as ex:
            with db:
                meta(db,'status','disconnected'); meta(db,'last_disconnect_utc',dt.datetime.now(dt.timezone.utc).isoformat())
                db.execute("INSERT INTO meta VALUES('disconnects','1') ON CONFLICT(key) DO UPDATE SET value=CAST(value AS INTEGER)+1")
            # Do not log request metadata, secrets, destination, source, or exception text.
            print('Collector disconnected: '+type(ex).__name__+'; retrying in 5s',flush=True)
        finally:
            if channel is not None: channel.close()
        time.sleep(5)

def report(user=None):
    db=connect_db(); now=day(); month=now[:7]+'%'
    where=' WHERE user=?' if user else ''; args=(user,) if user else ()
    rows=db.execute('SELECT user,protocol, sum(CASE WHEN day=? THEN up ELSE 0 END),sum(CASE WHEN day=? THEN down ELSE 0 END),sum(CASE WHEN day LIKE ? THEN up ELSE 0 END),sum(CASE WHEN day LIKE ? THEN down ELSE 0 END),sum(up),sum(down) FROM daily'+where+' GROUP BY user,protocol ORDER BY user,protocol',(now,now,month,month,*args)).fetchall()
    info=dict(db.execute('SELECT key,value FROM meta'))
    print('Best effort proxy payload bytes; UTC days. Gaps/restarts may undercount.')
    print('Collector:',json.dumps(info,ensure_ascii=False))
    print(f'{"User":20} {"Protocol":12} {"Today up/down":>25} {"Month up/down":>25} {"Lifetime up/down":>25}')
    for u,p,*v in rows:
        print(f'{u:20} {p:12} {str(v[0])+"/"+str(v[1]):>25} {str(v[2])+"/"+str(v[3]):>25} {str(v[4])+"/"+str(v[5]):>25}')
    totals={}
    for u,p,*v in rows:
        a=totals.setdefault(u,[0]*6)
        for i,x in enumerate(v): a[i]+=x
    if totals:
        print('Per-user totals (all protocols):')
        for u,v in totals.items(): print(f'{u:20} {str(v[0])+"/"+str(v[1]):>25} {str(v[2])+"/"+str(v[3]):>25} {str(v[4])+"/"+str(v[5]):>25}')
    else: print('No measured traffic yet.')

if __name__=='__main__':
    if sys.argv[1:] == ['collect']: collect()
    elif sys.argv[1:2] == ['report']: report(sys.argv[2] if len(sys.argv)>2 else None)
    else: raise SystemExit('collect | report [user]')
PYTRAFFIC
 /usr/bin/python3 -m py_compile "$BIN/traffic.py.new" || fail 'Collector syntax check failed.'
 chmod 0700 "$BIN/traffic.py.new"; mv -f "$BIN/traffic.py.new" "$BIN/traffic.py"
 cat > "/etc/systemd/system/$TRAFFIC" <<EOF
[Unit]
Description=sing-box Manager native API traffic collector
After=$UNIT
Wants=$UNIT
[Service]
Type=simple
ExecStart=/usr/bin/python3 $BIN/traffic.py collect
Restart=always
RestartSec=5
UMask=0077
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=$D
[Install]
WantedBy=multi-user.target
EOF
 systemctl daemon-reload
}
user_cmd(){
 managed; local action=${1:-list} name=${2:-}
 case $action in
  init)
   [[ $# == 1 ]] || fail 'Usage: user init'
   [[ $(state panel) == True ]] || fail 'Remote profiles require the managed HTTPS panel.'
   if ! accounting_enabled; then free_port t 10085; fi
   install_collector
   if ! accounting_enabled; then
    panel_close
    runhelper account-candidate init; apply_candidate
   fi
   systemctl enable --now "$TRAFFIC"
   systemctl restart "$TRAFFIC"
   if ! BOX_API_URL=http://127.0.0.1:10085 BOX_API_SECRET="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["accounting"]["secret"])' "$S")" timeout 10 "$BIN/current/sing-box" api version; then
    warn 'Native API health check failed. Proxy configuration was applied; inspect traffic logs before relying on statistics.'
    return 1
   fi
   log 'Collector enabled. Check traffic status/logs; native API v4 required.';;
  list) runhelper account-info list;;
  add|enable|disable|password)
   [[ $# == 2 && -n $name ]] || fail 'Specify a named user.'
   accounting_enabled || fail 'Run user init first.'
   runhelper account-candidate "$action" "$name"; apply_candidate
   if [[ $action == add || $action == enable ]]; then runhelper account-info info "$name"; fi;;
  *) fail 'user init|list|add NAME|disable NAME|enable NAME|password NAME';;
 esac
}
profile_cmd(){
 managed; local action=${1:-status} name=${2:-user} path
 case $action in
  open) [[ $# -le 2 ]] || fail 'profile open [minutes]'; accounting_enabled || fail 'Run user init first.'; panel_cmd open "${2:-15}";;
  close) panel_cmd close;;
  status) panel_info; if accounting_enabled; then runhelper account-info list; fi;;
  info) runhelper account-info info "$name";;
  on|off|rotate|revoke)
   [[ $# -le 2 ]] || fail 'profile on|off|rotate|revoke [NAME]'
   accounting_enabled || fail 'Run user init first.'
   runhelper account-candidate "$action" "$name"
   # Profile-only changes do not require restarting proxy. Refuse state/config mismatch.
   cmp -s "$C" "$D/candidate.json" || fail 'Server config differs from manager state; resolve before updating profiles.'
   path=$(backup); mv -f "$D/candidate.state" "$S"; rm -f "$D/candidate.json"
   if ! refresh; then cp -p "$path/state.json" "$S"; refresh || { warn 'Profile refresh rollback failed; closing panel for safety.'; panel_close; }; fail 'Profile change rolled back.'; fi
   runhelper account-info info "$name";;
  *) fail 'profile on|off|rotate|revoke|info [NAME] | open [minutes] | close | status';;
 esac
}
traffic_cmd(){
 managed; accounting_enabled || fail 'Run user init first.'
 case ${1:-} in
  status) systemctl --no-pager status "$TRAFFIC" || true; /usr/bin/python3 "$BIN/traffic.py" report;;
  logs) journalctl -u "$TRAFFIC" -f;;
  *) [[ $# -le 1 ]] || fail 'traffic [NAME]|status|logs'; /usr/bin/python3 "$BIN/traffic.py" report "$@";;
 esac
}
# Optional Cloudflare transport. API credentials are passed on FD 3 only, never persisted.
cdn_configured(){ python3 -c 'import json,sys; sys.exit(0 if "cdn" in json.load(open(sys.argv[1])) else 1)' "$S"; }
cdn_value(){ python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["cdn"][sys.argv[2]])' "$S" "$1"; }
cdn_tool(){ python3 - "$D" "$@" <<'PYCDN'
import base64, hashlib, ipaddress, json, os, pathlib, re, secrets, socket, ssl, subprocess, sys, tempfile
import urllib.request, urllib.parse, urllib.error
D=pathlib.Path(sys.argv[1]); action,*args=sys.argv[2:]
s=json.loads((D/'state.json').read_text()); cdn=s.get('cdn')
class NoRedirect(urllib.request.HTTPRedirectHandler):
 def redirect_request(self,*args,**kwargs): return None
opener=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
def api(method,path,token,body=None):
 req=urllib.request.Request('https://api.cloudflare.com/client/v4'+path,data=None if body is None else json.dumps(body).encode(),headers={'Authorization':'Bearer '+token,'Content-Type':'application/json'},method=method)
 try:
  with opener.open(req,timeout=35) as r: data=json.load(r)
 except urllib.error.HTTPError as e:
  # Report only error codes, never dump credentials or response content.
  try: codes=[x.get('code') for x in json.load(e).get('errors',[])]
  except Exception: codes=[]
  raise SystemExit(f'Cloudflare API HTTP {e.code}; error codes: {codes}')
 if not data.get('success'): raise SystemExit('Cloudflare API failed; codes: '+str([x.get('code') for x in data.get('errors',[])]))
 return data['result']
def run(*a): return subprocess.check_output(a,stderr=subprocess.DEVNULL)
def valid_host(h):
 return len(h)<=253 and re.fullmatch(r'[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)+',h) and all(len(x)<=63 for x in h.split('.'))
def validate_cert(cert,key,h):
 assert b'does match certificate' in run('openssl','x509','-in',str(cert),'-noout','-checkhost',h), 'Certificate hostname mismatch'
 run('openssl','x509','-in',str(cert),'-noout','-checkend','86400')
 certpub=run('openssl','x509','-in',str(cert),'-pubkey','-noout')
 keypub=run('openssl','pkey','-in',str(key),'-passin','pass:','-pubout')
 assert certpub==keypub,'Certificate/private key mismatch'
if action=='preflight':
 h,port=args; assert valid_host(h) and h!=s['domain'],'Invalid or duplicate CDN hostname'
 assert port in ('443','2053','2083','2087','2096','8443'),'Unsupported Cloudflare HTTPS port'
 assert int(port) not in (s['ports']['trojan'],s['ports']['anytls'],s['panel_port'],10085),'CDN TCP port collision'
elif action=='issue':
 h,mode,validity,zone,origin,certsrc,keysrc=args
 assert valid_host(h) and h!=s['domain']
 assert mode in ('origin-ca','import')
 token=os.fdopen(3).read().strip(); record=None; payload=None
 if mode=='origin-ca' or zone: assert token and re.fullmatch(r'[A-Za-z0-9_.-]{10,512}',token),'Missing or invalid API token'
 if zone:
  assert re.fullmatch(r'[a-fA-F0-9]{32}',zone),'Invalid Zone ID'
  ip=ipaddress.IPv4Address(origin); assert ip.is_global,'Use public VPS IPv4'
  path='/zones/'+zone+'/dns_records?'+urllib.parse.urlencode({'name':h,'per_page':100})
  records=api('GET',path,token)
  existing=[r for r in records if r.get('name','').lower()==h and r.get('type') in ('A','AAAA','CNAME')]
  if existing:
   assert len(existing)==1 and existing[0]['type']=='A' and existing[0]['content']==str(ip) and existing[0]['proxied'], 'Existing DNS record differs; change it manually (not overwritten)'
  else: payload={'type':'A','name':h,'content':str(ip),'ttl':1,'proxied':True}
 dest=D/'certs'; dest.mkdir(mode=0o700,exist_ok=True); dest.chmod(0o700)
 with tempfile.TemporaryDirectory(prefix='.issue-',dir=dest) as td:
  t=pathlib.Path(td); key=t/'key.pem'; cert=t/'cert.pem'; csr=t/'request.pem'
  if mode=='origin-ca':
   assert int(validity) in (7,30,90,365,730,1095,5475)
   subprocess.run(['openssl','req','-new','-newkey','rsa:2048','-nodes','-keyout',str(key),'-out',str(csr),'-subj','/CN='+h,'-addext','subjectAltName=DNS:'+h],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
   result=api('POST','/certificates',token,{'csr':csr.read_text(),'hostnames':[h],'request_type':'origin-rsa','requested_validity':int(validity)})
   cert.write_text(result['certificate'].strip()+'\n')
  else:
   for source,target in ((certsrc,cert),(keysrc,key)):
    src=pathlib.Path(source); assert src.is_file() and src.stat().st_size<=1024*1024,'Invalid PEM file'
    target.write_bytes(src.read_bytes())
  validate_cert(cert,key,h)
  if payload:
   api('POST','/zones/'+zone+'/dns_records',token,payload)
   print('Created proxied DNS A record; retained if local setup fails.',file=sys.stderr)
  cid=secrets.token_hex(16)
  for f,ext in ((cert,'.pem'),(key,'.key')):
   f.chmod(0o600); os.replace(f,dest/(cid+ext))
  print(cid)
elif action=='cert-status':
 prefix=D/'certs'/cdn['cert_id']; validate_cert(str(prefix)+'.pem',str(prefix)+'.key',cdn['domain'])
 subprocess.run(['openssl','x509','-in',str(prefix)+'.pem','-noout','-subject','-issuer','-dates','-ext','subjectAltName'],check=True)
elif action=='test':
 h=cdn['domain']; port=cdn['port']; path=cdn['path']; key=base64.b64encode(os.urandom(16)).decode()
 ctx=ssl.create_default_context(); ctx.set_alpn_protocols(['http/1.1'])
 with socket.create_connection((h,port),timeout=12) as conn:
  with ctx.wrap_socket(conn,server_hostname=h) as sock:
   sock.settimeout(15); sock.sendall((f'GET {path} HTTP/1.1\r\nHost: {h}:{port}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n').encode())
   buf=b''
   while b'\r\n\r\n' not in buf and len(buf)<65536:
    b=sock.recv(4096)
    if not b: break
    buf+=b
   lines=buf.split(b'\r\n\r\n',1)[0].decode('latin1').split('\r\n'); print(lines[0]); headers={k.lower():v.strip() for k,v in (l.split(':',1) for l in lines[1:] if ':' in l)}
   expected=base64.b64encode(hashlib.sha1((key+'258EAFA5-E914-47DA-95CA-C5AB0DC85B11').encode()).digest()).decode()
   assert len(lines[0].split())>=2 and lines[0].split()[1]=='101' and headers.get('sec-websocket-accept')==expected,'WebSocket handshake failed'
   assert headers.get('cf-ray'),'No Cloudflare response header; check proxied DNS'
   print('Cloudflare TLS and WebSocket handshake passed (not a proxy/throughput test).')
elif action=='firewall-rules':
 port=cdn['port']; ranges=[]
 for fam in (4,6):
  with opener.open('https://www.cloudflare.com/ips-v'+str(fam),timeout=20) as response: raw=response.read(65536).decode()
  nets=[ipaddress.ip_network(x.strip(),strict=True) for x in raw.splitlines() if x.strip()]
  assert 2<=len(nets)<=100 and all(n.version==fam and n.is_global and n.prefixlen>0 for n in nets),'Invalid Cloudflare IP list'
  ranges.append(', '.join(map(str,nets)))
 print('add table inet sbm_cdn_guard\ndelete table inet sbm_cdn_guard')
 print('table inet sbm_cdn_guard {')
 print(' set cf4 { type ipv4_addr; flags interval; elements = { '+ranges[0]+' } }')
 print(' set cf6 { type ipv6_addr; flags interval; elements = { '+ranges[1]+' } }')
 print(' chain ingress { type filter hook input priority -10; policy accept;')
 print(f'  tcp dport {port} ip saddr @cf4 return\n  tcp dport {port} ip6 saddr @cf6 return\n  tcp dport {port} drop\n }}\n}}')
else: raise SystemExit('Unknown CDN tool operation')
PYCDN
}
cdn_cert_issue(){
 local domain=$1 mode=${2:-} dns=${3:-no} token='' validity=5475 zone='' ip='' cert='' key='' cid choice
 if [[ -z $mode ]]; then
  read -rp 'Certificate: 1=automatic Origin CA, 2=import Origin CA or public PEM [1]: ' choice
  case ${choice:-1} in 1) mode=origin-ca;; 2) mode=import;; *) fail 'Invalid certificate mode';; esac
 fi
 if [[ $mode == origin-ca ]]; then
  read -rp 'Validity in days (7/30/90/365/730/1095/5475) [5475]: ' validity
  validity=${validity:-5475}; [[ $validity =~ ^(7|30|90|365|730|1095|5475)$ ]] || fail 'Invalid validity'
 else
  read -rp 'Certificate/full chain PEM file: ' cert; read -rp 'Unencrypted private key PEM file: ' key
  [[ -n $cert && -n $key ]] || fail 'Specify both files'
 fi
 if [[ $dns == ask ]]; then
  read -rp 'Create proxied A record automatically if absent? [Y/n]: ' choice
  case ${choice,,} in ''|y|yes) read -rp 'Cloudflare Zone ID (dashboard Overview): ' zone; read -rp 'VPS public IPv4: ' ip; [[ -n $zone && -n $ip ]] || fail 'Zone ID and IPv4 required';; n|no) :;; *) fail 'Invalid choice';; esac
 fi
 if [[ $mode == origin-ca || -n $zone ]]; then
  read -rsp 'Cloudflare API Token (not saved): ' token; echo >&2
  [[ -n $token ]] || fail 'API Token required'
 fi
 cid=$(cdn_tool issue "$domain" "$mode" "$validity" "$zone" "$ip" "$cert" "$key" 3<<<"$token") || fail 'Certificate/DNS operation failed. If issued remotely, review Cloudflare dashboard.'
 unset token
 [[ $cid =~ ^[a-f0-9]{32}$ ]] || fail 'Invalid certificate reference'
 printf '%s %s\n' "$cid" "$mode"
}
cdn_firewall(){
 local action=${1:-status} service=sing-box-manager-cdn-firewall.service unit=/etc/systemd/system/sing-box-manager-cdn-firewall.service nft stage
 case $action in
  status) if command -v nft >/dev/null; then nft list table inet sbm_cdn_guard || true; else echo 'nft not installed'; fi; systemctl is-enabled "$service" 2>/dev/null || true;;
  off) if [[ -f $unit ]]; then systemctl disable --now "$service"; rm -f "$unit" "$D/cdn-firewall.nft"; systemctl daemon-reload; fi; if command -v nft >/dev/null && nft list table inet sbm_cdn_guard >/dev/null 2>&1; then nft delete table inet sbm_cdn_guard; fi;;
  on|refresh)
   cdn_configured || fail 'Run cdn setup first.'
   nft=$(command -v nft) || fail 'Install nftables package first; no firewall changes made.'
   stage=$(mktemp "$D/.cdn-firewall-XXXXXX")
   if ! cdn_tool firewall-rules > "$stage" || ! "$nft" -c -f "$stage" || ! "$nft" -f "$stage"; then rm -f "$stage"; fail 'Cloudflare IP guard update failed; existing rules retained.'; fi
   mv -f "$stage" "$D/cdn-firewall.nft"
   cat > "$unit" <<UNITCF
[Unit]
Description=sing-box Manager optional Cloudflare origin IP guard
After=network-pre.target nftables.service firewalld.service ufw.service
Before=$UNIT
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$nft -f $D/cdn-firewall.nft
ExecStop=-$nft delete table inet sbm_cdn_guard
[Install]
WantedBy=multi-user.target
UNITCF
   systemctl daemon-reload; systemctl enable --now "$service"
   log 'Cloudflare source IP guard installed for CDN TCP port only. Recheck after firewall reload; run cdn firewall refresh periodically.'
   warn 'IP allowlist is not zone-specific authentication; existing/provider firewalls must also allow the port.';;
  *) fail 'cdn firewall on|refresh|off|status';;
 esac
}
cdn_cmd(){
 managed; local action=${1:-status} domain port issued cid mode choice
 case $action in
  setup)
   [[ $# == 1 ]] || fail 'Usage: cdn setup'
   ! cdn_configured || fail 'CDN already configured. Use cdn enable/disable or cdn cert renew/import.'
   read -rp 'Dedicated Cloudflare CDN hostname (not direct hostname): ' domain; domain=${domain,,}
   read -rp 'HTTPS port [2053]: ' port; port=${port:-2053}
   cdn_tool preflight "$domain" "$port"; free_port t "$port"
   echo 'Set Cloudflare SSL/TLS to Full (strict), enable WebSockets, and ensure edge certificate covers this hostname. No zone-wide settings will be changed.'
   read -rp 'Continue with this hostname? [y/N]: ' choice; [[ ${choice,,} == y || ${choice,,} == yes ]] || fail 'Cancelled.'
   if accounting_enabled; then install_collector; fi
   issued=$(cdn_cert_issue "$domain" '' ask); read -r cid mode <<< "$issued"
   runhelper cdn-candidate setup "$domain" "$port" "$cid" "$mode"; apply_candidate
   if accounting_enabled; then systemctl restart "$TRAFFIC" || warn 'Collector restart failed; run user init.'; fi
   log 'CDN added; old subscription tokens unchanged. Run cdn test and refresh client subscription. Optional: cdn firewall on.';;
  enable|disable)
   cdn_configured || fail 'Run cdn setup first.'
   if [[ $action == enable ]] && accounting_enabled; then install_collector; fi
   runhelper cdn-candidate "$action"; apply_candidate
   if [[ $action == enable ]] && accounting_enabled; then systemctl restart "$TRAFFIC" || warn 'Collector restart failed; run user init.'; fi;;
  password)
   cdn_configured || fail 'Run cdn setup first.'; [[ $# == 2 ]] || fail 'cdn password NAME'
   runhelper cdn-candidate password "$2"; apply_candidate;;
  status|info)
   if ! cdn_configured; then echo 'CDN not configured.'; return; fi
   printf 'Domain: %s\nPort: %s\nEnabled: %s\nCertificate: %s\n' "$(cdn_value domain)" "$(cdn_value port)" "$(cdn_value enabled)" "$(cdn_value cert_mode)"
   cdn_tool cert-status;;
  test) cdn_configured || fail 'Run cdn setup first.'; [[ $(cdn_value enabled) == True ]] || fail 'CDN disabled.'; cdn_tool test;;
  cert)
   cdn_configured || fail 'Run cdn setup first.'
   case ${2:-status} in
    status) cdn_tool cert-status;;
    renew|import)
     mode=origin-ca; [[ $2 != import ]] || mode=import
     issued=$(cdn_cert_issue "$(cdn_value domain)" "$mode" no); read -r cid mode <<< "$issued"
     runhelper cdn-candidate cert "$cid" "$mode"; apply_candidate;;
    *) fail 'cdn cert status|renew|import';;
   esac;;
  firewall) cdn_firewall "${2:-status}";;
  *) fail 'cdn setup|enable|disable|status|test|password NAME|cert|firewall';;
 esac
}

# Optional client WARP. No tunnel or network route is installed on the VPS.
warp_install() (
 local stage asset digest version=v2.3.1 url
 if [[ -x $BIN/wgcf ]]; then log 'Managed wgcf already installed.'; return; fi
 install -d -m 0755 "$BIN"
 stage=$(mktemp -d "$BIN/.wgcf-XXXXXXXX")
 trap 'rm -rf -- "$stage"' EXIT
 asset="wgcf_${version#v}_linux_${ARCH}"
 url="https://api.github.com/repos/ViRb3/wgcf/releases/tags/$version"
 curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 60 "$url" -o "$stage/release.json"
 # GitHub's release asset SHA256 digest is mandatory; never run unverified binary.
 digest=$(python3 - "$stage/release.json" "$asset" "$version" <<'PYWG'
import json,re,sys
j=json.load(open(sys.argv[1])); assert j['tag_name']==sys.argv[3] and not j['draft'] and not j['prerelease']
a=[a for a in j['assets'] if a['name']==sys.argv[2]]; assert len(a)==1,'Missing wgcf asset'
d=a[0].get('digest') or ''; assert re.fullmatch(r'sha256:[0-9a-f]{64}',d),'Release asset SHA256 unavailable'
print(d[7:])
PYWG
 ) || fail 'Cannot verify wgcf release metadata; use warp client import instead.'
 curl -q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 10 --max-time 90 --max-filesize 50000000 "https://github.com/ViRb3/wgcf/releases/download/$version/$asset" -o "$stage/wgcf"
 printf '%s  %s\n' "$digest" "$stage/wgcf" | sha256sum -c - >/dev/null || fail 'wgcf SHA256 mismatch.'
 install -m 0755 "$stage/wgcf" "$BIN/wgcf.new"; mv -f "$BIN/wgcf.new" "$BIN/wgcf"
 log "Installed wgcf $version (verified SHA256)."
)
warp_apply(){
 local path
 cmp -s "$C" "$D/candidate.json" || fail 'Server config differs from manager state; resolve before updating WARP profiles.'
 path=$(backup); mv -f "$D/candidate.state" "$S"; rm -f "$D/candidate.json"
 if ! refresh; then
  cp -p "$path/state.json" "$S"
  refresh || { warn 'WARP profile rollback refresh failed; closing panel.'; panel_close; }
  fail 'WARP profile change rolled back.'
 fi
 log 'WARP client profiles updated; server not restarted.'
}
warp_register() (
 local name=$1 pending reply
 runhelper warp-info eligible "$name"
 [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]] || fail 'Invalid user name.'
 warn 'wgcf is unofficial. Only register devices you own; WARP availability is not guaranteed.'
 read -rp 'Accept Cloudflare WARP terms and register this device? [y/N]: ' reply
 [[ $reply == [yY] || $reply == [yY][eE][sS] ]] || fail 'Cancelled.'
 warp_install
 install -d -m 0700 "$D/warp-pending"
 pending="$D/warp-pending/$name"
 install -d -m 0700 "$pending"
 cd "$pending"
 # Resume after a failed generate, rather than repeatedly registering devices.
 if [[ ! -s wgcf-account.toml ]]; then
  timeout 120 "$BIN/wgcf" register --accept-tos >"$pending/register.log" 2>&1 || fail 'Registration failed; inspect root-only pending register.log before retrying.'
 fi
 timeout 120 "$BIN/wgcf" generate >"$pending/generate.log" 2>&1 || fail 'wgcf generate failed; pending account and root-only generate.log retained for retry.'
 chmod 600 wgcf-account.toml wgcf-profile.conf
 runhelper warp-candidate register "$name" "$pending/wgcf-profile.conf" '' "$pending/wgcf-account.toml"
 warp_apply
 rm -rf -- "$pending"
 warn 'wgcf profile may lack Cloudflare reserved bytes. If needed, supply actual device bytes with warp client reserved NAME VALUE; do not invent them.'
)
warp_cmd(){
 managed; local action=${1:-list} op=${2:-} name=${3:-} reply
 accounting_enabled || fail 'Run user init first.'
 case $action in
  install) [[ $# == 1 ]] || fail 'warp install'; warp_install;;
  list) [[ $# -le 1 ]] || fail 'warp list'; runhelper warp-info list;;
  client)
   [[ $name =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]] || fail 'Specify a valid user name.'
   case $op in
    status) [[ $# == 3 ]] || fail 'warp client status NAME'; runhelper warp-info status "$name";;
    enable) [[ $# == 3 ]] || fail 'warp client enable NAME'; runhelper warp-info eligible "$name"
     if runhelper warp-info exists "$name"; then runhelper warp-candidate enable "$name"; warp_apply; else warp_register "$name"; fi;;
    disable) [[ $# == 3 ]] || fail 'warp client disable NAME'; runhelper warp-candidate disable "$name"; warp_apply; warn 'Downloaded WARP credentials remain usable until revoked at provider.';;
    reset) [[ $# == 3 ]] || fail 'warp client reset NAME'; runhelper warp-info eligible "$name"
     warn 'Reset registers new credentials; it does not revoke the old Cloudflare device.'
     read -rp 'Continue? Type RESET: ' reply; [[ $reply == RESET ]] || fail 'Cancelled.'; warp_register "$name";;
    forget) [[ $# == 3 ]] || fail 'warp client forget NAME'; warn 'Removes credentials from current manager state only, not from backups or Cloudflare.'
     read -rp 'Type FORGET: ' reply; [[ $reply == FORGET ]] || fail 'Cancelled.'; runhelper warp-candidate forget "$name"; warp_apply;;
    import) [[ $# == 4 || $# == 5 ]] || fail 'warp client import NAME FILE [reserved-base64-or-csv]'; runhelper warp-info eligible "$name"
     if runhelper warp-info exists "$name"; then read -rp 'Replace existing local credentials (not remote revocation)? Type REPLACE: ' reply; [[ $reply == REPLACE ]] || fail 'Cancelled.'; fi
     runhelper warp-candidate import "$name" "$4" "${5:-}"; warp_apply;;
    reserved) [[ $# == 4 ]] || fail 'warp client reserved NAME <base64-or-csv>'; runhelper warp-candidate reserved "$name" "$4"; warp_apply;;
    revoke) fail 'Remote device revocation is not implemented. Revoke with the provider; disable/forget only affect local distribution.';;
    *) fail 'warp client enable|disable|status|reset|forget|import|reserved NAME';;
   esac;;
  *) fail 'warp install|list|client ...';;
 esac
}

cert_cmd(){
 managed; local h; h=$(state domain)
 case ${1:-info} in
  info) certbot certificates --cert-name "$h";;
  renew) certbot renew --cert-name "$h";;
  test) certbot renew --cert-name "$h" --dry-run;;
  *) fail 'cert info|renew|test';;
 esac
}
renew_hook(){
 managed; check_config
 if systemctl is-active --quiet "$UNIT"; then systemctl restart "$UNIT"; wait_active "$UNIT"; fi
 if [[ $(state panel) == True && -s $N/nginx.conf ]]; then
  copy_panel_cert; /usr/sbin/nginx -t -c "$N/nginx.conf"
  if systemctl is-active --quiet "$PANEL"; then systemctl reload "$PANEL"; fi
 fi
}
status(){
 managed; echo "OS: $ID $VERSION_ID / $ARCH"; "$BIN/current/sing-box" version || true
 systemctl --no-pager status "$UNIT" || true
 if [[ $(state panel) == True ]]; then systemctl --no-pager status "$PANEL" || true; fi
 systemctl list-timers "$TIMER" --no-pager || true
 sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc || true
}
doctor(){
 managed; check_config; if [[ $(state panel) == True ]]; then /usr/sbin/nginx -t -c "$N/nginx.conf"; fi
 ss -lntup; cert_cmd info; status
}
uninstall(){
 [[ -f $D/managed ]] || fail 'No managed installation.'
 if systemctl is-active --quiet "$WEBJOB"; then fail 'Web action still running; retry after it completes.'; fi
 local confirm; read -rp 'Remove managed services, config, panel and versions? Type REMOVE: ' confirm
 [[ $confirm == REMOVE ]] || fail 'Cancelled.'
 if [[ -s $S && -s $C && -L $BIN/current ]]; then backup >&2; fi
 cdn_firewall off
 for u in "$TRAFFIC" "$TIMER" sing-box-manager-renew.service "$PANEL" "$WEBAPI" "$UNIT"; do systemctl disable --now "$u" >/dev/null 2>&1 || true; done
 rm -f "$PANEL_DROPIN"; rmdir "$(dirname "$PANEL_DROPIN")" 2>/dev/null || true
 rm -f "/etc/systemd/system/$TIMER" /etc/systemd/system/sing-box-manager-renew.service "/etc/systemd/system/$PANEL" "/etc/systemd/system/$UNIT" "$HOOK" "$SYS" "$SELF" /var/www/sing-box-manager-subscription
 if [[ -s $D/traffic.sqlite3 ]]; then
  local traffic_backup; traffic_backup=$(mktemp -d "$BACK/traffic-XXXXXX")
  /usr/bin/python3 -c 'import sqlite3,sys; a=sqlite3.connect(sys.argv[1]); b=sqlite3.connect(sys.argv[2]); a.backup(b); b.close(); a.close()' "$D/traffic.sqlite3" "$traffic_backup/traffic.sqlite3" || fail 'Traffic database backup failed; files retained.'
 fi
 rm -f "/etc/systemd/system/$TRAFFIC" "/etc/systemd/system/$WEBAPI"
 rm -rf "$D" "$BIN" "$N" "$WEB" "$PROFILE_WEB"
 systemctl daemon-reload
 log 'Removed manager. Backups, certificates, dependencies, added firewall/SELinux rules and current live sysctl values intentionally retained.'
}
# Self-management: fixed upstream, no sourcing or execution of downloaded code.
manager_file_version(){
 local first second
 { IFS= read -r first && IFS= read -r second; } < "$1" || return 1
 [[ $first == '#!/usr/bin/env bash' ]] || return 1
 [[ $second =~ ^\#\ sing-box\ Manager\ ([0-9]+\.[0-9]+\.[0-9]+)\  ]] || return 1
 printf '%s\n' "${BASH_REMATCH[1]}"
}
manager_file_check(){
 local f=$1 size header_version declared_version
 [[ -f $f && ! -L $f && -s $f ]] || return 1
 size=$(stat -c %s -- "$f") || return 1
 (( size <= 1048576 )) || return 1
 header_version=$(manager_file_version "$f") || return 1
 # Require exactly one literal version declaration matching the header.
 declared_version=$(grep '^MANAGER_VERSION=' "$f") || return 1
 [[ $declared_version == "MANAGER_VERSION=$header_version" ]] || return 1
 env -u BASH_ENV -u ENV bash --noprofile --norc -n "$f" || return 1
}
manager_self_change() (
 local action=$1 mode=${2:-} current previous="${SELF}.previous" stage save oldver newver url nonce separator latest
 case "$action:$mode" in
  self-update:|self-update:--check|self-update:--force|self-rollback:) ;;
  *) fail 'Usage: self-update [--check|--force] | self-rollback';;
 esac
 # The caller already holds the global manager lock. Refuse symlinks.
 [[ -f $SELF && ! -L $SELF ]] || fail "No regular installed manager at $SELF. Download and install it first."
 [[ $(stat -c %u -- "$SELF") == 0 ]] || fail 'Installed manager is not root-owned.'
 [[ ! -L $previous && ( ! -e $previous || -f $previous ) ]] || fail 'Unsafe manager backup path.'
 current=$SELF
 manager_file_check "$current" || fail 'Installed manager does not pass validation.'
 oldver=$(manager_file_version "$current")
 stage=$(mktemp -- "${SELF}.new.XXXXXXXX") || fail 'Cannot create staging file.'
 save=''
 trap 'rm -f -- "$stage"; if [[ -n $save ]]; then rm -f -- "$save"; fi' EXIT
 trap 'exit 130' INT
 trap 'exit 143' TERM
 case $action in
  self-update)
   log "Checking manager upstream ($oldver installed)"
   # A unique query string plus revalidation headers avoids ordinary stale CDN caches.
   # These are cache-bypass requests, not a guarantee of upstream freshness.
   nonce="$(date +%s)-${BASHPID}-${RANDOM}-${RANDOM}"
   separator='?'; [[ $SELF_URL != *\?* ]] || separator='&'
   url="${SELF_URL}${separator}t=${nonce}"
   log 'Downloading upstream script (cache bypass requested)'
   curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
     --connect-timeout 10 --max-time 60 --retry 2 --max-filesize 1048576 \
     --header 'Cache-Control: no-cache, no-store, max-age=0' --header 'Pragma: no-cache' \
     --output "$stage" "$url" || fail 'Download failed; installed manager unchanged.'
   ;;
  self-rollback)
   [[ -f $previous && ! -L $previous && $(stat -c %u -- "$previous") == 0 ]] || fail "No root-owned rollback file at $previous."
   cp -- "$previous" "$stage" || fail 'Cannot read rollback file.'
   ;;
  *) fail 'Unknown self-management operation.';;
 esac
 manager_file_check "$stage" || fail 'Candidate failed manager header, size or Bash syntax validation; installed manager unchanged.'
 newver=$(manager_file_version "$stage")
 if [[ $action == self-rollback && ( -s $N/web-api.key || $(systemctl is-active "$WEBJOB" 2>/dev/null || true) == active ) ]]; then fail 'Close the dynamic panel and wait for web actions before rollback.'; fi
 if [[ $action == self-rollback && -s $S ]] && python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("warp") else 1)' "$S"; then
  [[ $(printf '%s\n' 2.0.17 "$newver" | sort -V | tail -n 1) == "$newver" ]] || fail 'Cannot roll back to manager without WARP support.'
 fi
 if [[ $action == self-rollback && -s $S ]] && cdn_configured; then
  [[ $(printf '%s\n' 2.0.16 "$newver" | sort -V | tail -n 1) == "$newver" ]] || fail 'Cannot roll back to manager without CDN state support.'
 fi
 if [[ $action == self-rollback && -s $S ]] && accounting_enabled; then
  [[ $(printf '%s\n' 2.0.14 "$newver" | sort -V | tail -n 1) == "$newver" ]] || fail 'Cannot roll back to a manager that does not support multi-user state.'
 fi
 if [[ $action == self-update ]]; then
  log "Local version: $oldver"
  log "Remote version: $newver"
  log 'Downloaded script passed header, version, size and Bash syntax checks.'
  latest=$(printf '%s\n%s\n' "$oldver" "$newver" | sort -V | tail -n 1)
  if [[ $mode == --check ]]; then
   if [[ $latest != "$newver" ]]; then log 'Upstream is older; downgrade refused.'
   elif [[ $newver != "$oldver" ]]; then log 'Update available. Run sing-box-manager self-update.'
   elif cmp -s -- "$current" "$stage"; then log 'Downloaded file is identical to installed manager.'
   else log 'Same version, different contents. Review upstream; use self-update --force only if intended.'; fi
   log 'Check only: no files replaced and no services restarted.'
   return 0
  fi
  [[ $latest == "$newver" ]] || fail 'Upstream version is older; refusing downgrade (including --force).'
  if cmp -s -- "$current" "$stage"; then
   log "Already at manager v$oldver (downloaded file identical)."
   log 'If GitHub shows a newer commit, retry later or download the exact reviewed commit SHA.'
   return 0
  fi
  if [[ $newver == "$oldver" ]]; then
   [[ $mode == --force ]] || fail 'Upstream changed without a version bump; review it or use self-update --force.'
   warn 'Replacing changed contents at the same version (--force).'
  fi
 elif cmp -s -- "$current" "$stage"; then log "Rollback file is identical to installed manager v$oldver."; return 0; fi
 # Both staging files are in the same directory as the executable; rename is atomic.
 save=$(mktemp -- "${SELF}.backup.XXXXXXXX") || fail 'Cannot create backup staging file.'
 cp -- "$current" "$save" || fail 'Cannot back up current manager.'
 chown root:root "$stage" "$save"
 chmod 0755 "$stage"; chmod 0600 "$save"
 if command -v selinuxenabled >/dev/null && selinuxenabled; then
  chcon --reference="$current" "$stage" "$save" || fail 'Cannot preserve SELinux context.'
 fi
 mv -fT -- "$save" "$previous" || fail 'Cannot publish manager backup.'
 mv -fT -- "$stage" "$SELF" || fail 'Cannot activate manager; previous copy retained.'
 log "Manager v$oldver -> v$newver. Backup: $previous"
 log 'Proxy, panel, TLS and client files unchanged. No services restarted.'
 if [[ $action == self-update ]]; then log 'Run client refresh separately if the new version changes client generation.'; log 'For on-demand panel policy, run panel close or panel open.'; fi
)
menu(){
 cat <<'EOF'
=== sing-box Manager v2.0.20 ===
 1 Install                 2 Status
 3 Start                   4 Stop
 5 Restart                 6 Live logs
 7 Client links/JSON       8 Update version
 9 Rollback version       10 Change proxy password
11 Change port            12 Enable/disable protocol
13 Panel info             14 Refresh panel
15 New panel session      16 Subscription management
17 TLS certificate         18 TCP congestion algorithm
19 Backup config           20 Restore config
21 Diagnostics             22 Uninstall
23 Update manager          24 Rollback manager
25 Check manager update    26 Open temporary panel
27 Close panel              28 Client IPv6 policy
29 Users / accounting       30 Remote profiles
31 Traffic report          32 Cloudflare CDN
33 Client WARP
 0 Exit
EOF
 local n p v; read -rp 'Select: ' n
 case $n in
 1) install_all;; 2) status;; 3) dispatch start;; 4) dispatch stop;; 5) dispatch restart;; 6) dispatch logs;; 7) dispatch client;;
 8) read -rp 'Version (blank=latest): ' v; dispatch update "${v:-latest}";; 9) read -rp 'Version (blank=previous): ' v; dispatch rollback "$v";;
 10) read -rp 'Protocol (trojan/hysteria2/anytls/all; blank=all): ' p || fail 'Cannot read protocol.'; change password "${p:-all}" --prompt;;
 11) read -rp 'Protocol: ' p; read -rp 'New port: ' v; change port "$p" "$v";;
 12) read -rp 'Protocol: ' p; read -rp 'on/off: ' v; change protocol "$p" "$v";;
 13) panel_cmd info;; 14) panel_cmd refresh;; 15) panel_cmd password;;
 16) read -rp 'on/off/rotate/info: ' v; subscription "$v";;
 17) read -rp 'info/renew/test: ' v; cert_cmd "$v";;
 18) read -rp 'bbr/cubic (blank=show): ' v; dispatch congestion "$v";;
 19) backup;; 20) read -rp 'Backup directory: ' v; dispatch restore "$v";;
 21) doctor;; 22) uninstall;; 23) dispatch self-update;; 24) dispatch self-rollback;; 25) dispatch self-update --check;; 26) read -rp 'Minutes (blank=15): ' v; panel_cmd open "${v:-15}";; 27) panel_cmd close;; 28) read -rp 'IPv6 policy (status/test/auto/on/off; blank=status): ' v; dispatch client ipv6 "${v:-status}";; 29) read -rp 'init/list/add/disable/enable/password: ' v; case $v in init|list) user_cmd "$v";; *) read -rp 'User name: ' p; user_cmd "$v" "$p";; esac;; 30) read -rp 'on/off/rotate/revoke/info/open/close/status: ' v; case $v in open) read -rp 'Minutes (blank=15): ' p; profile_cmd open "${p:-15}";; close|status) profile_cmd "$v";; *) read -rp 'User (blank=user): ' p; profile_cmd "$v" "${p:-user}";; esac;; 31) traffic_cmd;; 32) read -rp 'setup/enable/disable/status/test: ' v; cdn_cmd "$v";; 33) read -rp 'install/list/enable/disable/status/reset/import/forget/reserved: ' v; case $v in install|list) warp_cmd "$v";; import) read -rp 'User: ' p; read -rp 'Profile file: ' f; warp_cmd client import "$p" "$f";; reserved) read -rp 'User: ' p; read -rp 'Reserved (base64 or 3 comma-separated bytes): ' f; warp_cmd client reserved "$p" "$f";; *) read -rp 'User: ' p; warp_cmd client "$v" "$p";; esac;; 0) return;; *) fail 'Invalid option.';;
 esac
}
dispatch(){
 local cmd=${1:-menu}; shift || true
 case $cmd in
  menu) menu;; install) install_all "$@";; status) status;; doctor) doctor;;
  start|stop|restart) managed; systemctl "$cmd" "$UNIT";;
  logs) managed; journalctl -u "$UNIT" -f;;
  client) managed; case ${1:-info} in
    info) cat "$D/links.txt"; printf '\nClient profiles (core 1.14+, Rule/Global/Direct, adaptive remote IPv6):\n'; local stem missing=0; for stem in client client-tun client-mixed; do printf '  %s/%s.json\n' "$D" "$stem"; [[ -s $D/$stem.json ]] || missing=1; done; printf '  %s/outbounds.json  Node fragment only\n' "$D"; [[ $missing == 0 ]] || echo 'Run sing-box-manager client refresh to generate all profiles.'; client_ipv6 status;;
    full|tun|mixed) [[ $# == 1 ]] || fail 'Usage: client <full|tun|mixed> (adaptive remote IPv6; use client ipv6 to set policy)'; local profile=client; case $1 in tun) profile=client-tun;; mixed) profile=client-mixed;; esac; profile="$profile.json"; [[ -s $D/$profile ]] || fail 'Run client refresh first.'; cat "$D/$profile";;
    outbounds) cat "$D/outbounds.json";;
    ipv6) shift; client_ipv6 "$@";;
    refresh) refresh; log 'Client files refreshed (proxy not restarted).';;
    *) fail 'client [info|outbounds|refresh|ipv6] | client <full|tun|mixed>';;
   esac;;
  self-update) [[ $# -le 1 ]] || fail 'Usage: self-update [--check|--force]'; manager_self_change "$cmd" "${1:-}";;
  self-rollback) [[ $# == 0 ]] || fail 'Usage: self-rollback'; manager_self_change "$cmd";;
  update) managed; local v; v=$(fetch_version "${1:-latest}") || fail 'Download failed.'; version_change "$v";;
  rollback) managed; local v=${1:-}; if [[ -z $v && -f $D/previous-version ]]; then v=$(cat "$D/previous-version"); fi; version_change "${v#v}";;
  versions) managed; ls -1 "$BIN/versions"; echo "Current: $(readlink "$BIN/current")";;
  password|port|protocol) change "$cmd" "$@";;
  panel) panel_cmd "$@";; subscription) subscription "$@";; user|users) user_cmd "$@";; profile) profile_cmd "$@";; traffic) traffic_cmd "$@";; cdn) cdn_cmd "$@";; warp) warp_cmd "$@";; cert) cert_cmd "$@";;
  congestion) managed; congestion "$@";; backup) backup;;
  restore) managed; [[ -n ${1:-} && -s $1/state.json ]] || fail 'Specify backup directory.'; runhelper restore-candidate "$1"; apply_candidate;;
  uninstall) uninstall;; _renew-hook) renew_hook;; help) usage;; *) usage; fail 'Unknown command.';;
 esac
}
dispatch "$@"
