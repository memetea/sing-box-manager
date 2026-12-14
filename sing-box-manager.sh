#!/usr/bin/env bash
# sing-box Manager 2.0.17 — native deployment, dedicated VPS, systemd.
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
MANAGER_VERSION=2.0.17
C=$D/config.json
S=$D/state.json
UNIT=sing-box-manager-proxy.service
PANEL=sing-box-manager-panel.service
PANEL_DROPIN=/etc/systemd/system/$PANEL.d/90-on-demand.conf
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
sing-box-manager v2.0.17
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
    Optional client-only WARP (unofficial wgcf); manual Proxy selection, no VPS accounting.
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
   links='\n'.join(e[2] for e in entries)+'\n'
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
 return '<div class="downloads"><h2>独立用户与远程订阅（仅管理员）</h2><p>每个用户独立代理凭证和订阅 Token。WARP（如启用）仅加入完整 JSON，手动选择；不经过 VPS，不计入流量统计。复制对应链接到 SFM Remote Profile；仅面板开放期间可更新。链接含密码权限，请勿分享。</p><div class="table-scroll"><table><tr><th>用户</th><th>状态</th><th>远程配置</th></tr>'+''.join(rows)+'</table></div><h3>流量快照（GiB 上传 / 下载，UTC）</h3><p>生成时快照，非实时；连接事件采集可能漏记，不等同于服务商计费。CLI: sing-box-manager traffic。</p><div class="table-scroll"><table><tr><th>用户</th><th>今日</th><th>本月</th><th>累计</th></tr>'+(traffic or '<tr><td colspan="4">暂无统计</td></tr>')+'</table></div></div>'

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
 if token: put(W.parent/'sing-box-manager-subscription',base64.b64encode(links.encode()).decode()+'\n',0o640,gid)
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
 local h p token='' sub=''; h=$(state domain); p=$(state panel_port)
 if [[ -s $D/subscription.token ]]; then
  token=$(cat "$D/subscription.token"); [[ $token =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid token.'
  sub="location = /sub/$token { auth_basic off; alias /var/www/sing-box-manager-subscription; default_type text/plain; }"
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
        add_header Content-Security-Policy "default-src 'none'; script-src 'self'; style-src 'self'; img-src data:; base-uri 'none'; frame-ancestors 'none'; form-action 'none'" always;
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
    }
}
EOF
 chmod 0600 "$N/nginx.conf"
 /usr/sbin/nginx -t -c "$N/nginx.conf"
}
# Systemd enforces the deadline even after the SSH session exits. No persistent plaintext password.
panel_policy(){
 local minutes=$1
 install -d -m 0755 "$(dirname "$PANEL_DROPIN")"
 cat > "$PANEL_DROPIN" <<EOF
[Service]
Restart=no
RuntimeMaxSec=${minutes}min
KillSignal=SIGTERM
TimeoutStopSec=5s
ExecStartPre=/usr/bin/test -s $N/htpasswd
ExecStopPost=/usr/bin/rm -f $N/htpasswd $D/panel-login.txt
EOF
 chmod 0644 "$PANEL_DROPIN"
 systemctl daemon-reload
}
panel_close(){
 # Stop first, then invalidate any legacy login and disable startup on boot.
 systemctl disable --now "$PANEL" || fail 'Cannot stop/disable panel; inspect systemctl status.'
 rm -f "$N/htpasswd" "$D/panel-login.txt"
 panel_policy 15
 systemctl reset-failed "$PANEL" 2>/dev/null || true
 log 'Panel closed; previous login invalidated. Proxy and certificate timer unchanged.'
}
panel_open() (
 local minutes=${1:-15} password h p code path ok=0
 [[ $# -le 1 && $minutes =~ ^[1-9][0-9]{0,2}$ ]] && (( minutes <= 120 )) || fail 'Use panel open [minutes], 1-120.'
 h=$(state domain); p=$(state panel_port)
 panel_close
 # Never leave a running panel or reusable login after a failed open.
 trap 'if [[ $ok != 1 ]]; then systemctl stop "$PANEL" || warn "Cannot stop panel; inspect systemctl status immediately."; rm -f "$N/htpasswd" "$D/panel-login.txt"; fi' EXIT
 trap 'exit 130' INT
 trap 'exit 143' TERM
 free_port t "$p"
 panel_policy "$minutes"
 password=$(openssl rand -hex 18)
 printf '%s\n' "$password" | htpasswd -i -B -C 10 -c "$N/htpasswd" admin >/dev/null
 chown root:"$NGROUP" "$N/htpasswd"; chmod 0640 "$N/htpasswd"
 if command -v restorecon >/dev/null; then restorecon -F "$N/htpasswd"; fi
 copy_panel_cert; refresh; nginx_conf
 firewall "$p/tcp"
 systemctl start "$PANEL"; wait_active "$PANEL" || fail 'Panel did not start.'
 local paths=(/ /outbounds.json /client.json /client-tun.json /client-mixed.json)
 for path in "${paths[@]}"; do
  code=$(curl -q -sS --max-time 10 --resolve "$h:$p:127.0.0.1" --noproxy '*' -o /dev/null -w '%{http_code}' "https://$h:$p$path")
  [[ $code == 401 ]] || fail "Panel authentication check failed ($path: $code)."
 done
 code=$(printf 'user = "admin:%s"\n' "$password" | curl -q --config - -sS --max-time 10 --resolve "$h:$p:127.0.0.1" --noproxy '*' -o /dev/null -w '%{http_code}' "https://$h:$p/")
 [[ $code == 200 ]] || fail 'Authenticated page check failed.'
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
 local confirm; read -rp 'Remove managed services, config, panel and versions? Type REMOVE: ' confirm
 [[ $confirm == REMOVE ]] || fail 'Cancelled.'
 if [[ -s $S && -s $C && -L $BIN/current ]]; then backup >&2; fi
 cdn_firewall off
 for u in "$TRAFFIC" "$TIMER" sing-box-manager-renew.service "$PANEL" "$UNIT"; do systemctl disable --now "$u" >/dev/null 2>&1 || true; done
 rm -f "$PANEL_DROPIN"; rmdir "$(dirname "$PANEL_DROPIN")" 2>/dev/null || true
 rm -f "/etc/systemd/system/$TIMER" /etc/systemd/system/sing-box-manager-renew.service "/etc/systemd/system/$PANEL" "/etc/systemd/system/$UNIT" "$HOOK" "$SYS" "$SELF" /var/www/sing-box-manager-subscription
 if [[ -s $D/traffic.sqlite3 ]]; then
  local traffic_backup; traffic_backup=$(mktemp -d "$BACK/traffic-XXXXXX")
  /usr/bin/python3 -c 'import sqlite3,sys; a=sqlite3.connect(sys.argv[1]); b=sqlite3.connect(sys.argv[2]); a.backup(b); b.close(); a.close()' "$D/traffic.sqlite3" "$traffic_backup/traffic.sqlite3" || fail 'Traffic database backup failed; files retained.'
 fi
 rm -f "/etc/systemd/system/$TRAFFIC"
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
=== sing-box Manager v2.0.17 ===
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
