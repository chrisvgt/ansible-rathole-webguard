#!/usr/bin/env bash
# Full run of site.yml against a server and a client container (Debian,
# Ubuntu or Arch Linux with systemd, own network), then checks from the
# outside: site through the tunnel, CrowdSec bouncer, firewall, Caddy sandbox.
# A second run must change nothing, a check-mode run must pass, and turning the
# firewall off must remove it.
# The playbook runs like on real hosts: through run-playbook.sh, over
# SSH with host key checking, as a user with sudo on Debian and Ubuntu and as
# root on Arch Linux.
# SERVER_OS and CLIENT_OS choose the system of each host: debian13 (default),
# debian12, ubuntu2204, ubuntu2404 or arch.
# Needs Docker with --privileged, network access and ssh.
set -euo pipefail

cd "$(dirname "$0")/.."
server_os=${SERVER_OS:-debian13}
client_os=${CLIENT_OS:-debian13}
# Arch Linux as published, with systemd but without Python, sudo and sshd
# renovate: datasource=docker depName=archlinux versioning=regex:^base-(?<major>\d+)\.(?<minor>\d+)\.(?<patch>\d+)$
arch_image=archlinux:base-20261213.0.638843@sha256:41533ff3bb032b592d715e3b9cb77853bb2135778af096eb618cec6e80eac08c
net=webguard-it
server=it-server
client=it-client

cleanup() {
  docker exec "$server" swapoff /swap/swapfile >/dev/null 2>&1 || true
  docker rm -f -v "$server" "$client" >/dev/null 2>&1 || true
  docker network rm "$net" >/dev/null 2>&1 || true
}
cleanup # Leftovers of an aborted run
logs=$(mktemp -d)
trap 'cleanup; rm -rf "$logs" 2>/dev/null || true' EXIT # The swap file belongs to root

# Debian or Ubuntu like a minimal server image: systemd, sshd and sudo, but no
# Python, the playbook installs it itself (built once per release, reused)
apt_image() { # image, e.g. debian:13
  local image=webguard-integration:${1/:/}-ssh
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    docker rm -f it-build >/dev/null 2>&1 || true
    docker run --name it-build -e DEBIAN_FRONTEND=noninteractive "$1" sh -c 'apt-get update -qq &&
      apt-get install -y -qq --no-install-recommends systemd systemd-sysv openssh-server sudo >/dev/null &&
      rm -rf /var/lib/apt/lists/*' >&2 || return
    docker commit it-build "$image" >/dev/null || return
    docker rm it-build >/dev/null
  fi
  echo "$image"
}

# Swap needs a real filesystem (not overlayfs) and changes the host kernel, so
# it is only tested in CI, where the host is a throwaway VM
extra=()
mounts=()
if [[ -n ${CI:-} ]]; then
  mkdir -p "$logs/swap"
  mounts=(-v "$logs/swap:/swap")
  # Only the server has the mount
  extra=(-e '{"system_swap_enabled": "{{ inventory_hostname == \"it-server\" }}"}'
    -e system_swap_file=/swap/swapfile -e system_swap_size=64M)
fi

image_for() {
  case $1 in
    debian12 | debian13) apt_image "debian:${1#debian}" ;;
    ubuntu2204 | ubuntu2404) apt_image "ubuntu:${1:6:2}.${1:8:2}" ;;
    arch) echo "$arch_image" ;;
    *)
      echo "unknown OS: $1 (debian12, debian13, ubuntu2204, ubuntu2404 or arch)" >&2
      exit 2
      ;;
  esac
}
server_image=$(image_for "$server_os")
client_image=$(image_for "$client_os")
echo "== server: $server_os, client: $client_os"

docker network create "$net" >/dev/null
# /var/lib/containers as a volume: Podman cannot put its overlay storage on the
# container's overlayfs (fails on Arch Linux), a real host has no such problem
docker run -d --name "$server" --hostname "$server" --network "$net" --privileged \
  --tmpfs /run --tmpfs /run/lock -v /var/lib/containers ${mounts[@]+"${mounts[@]}"} "$server_image" /lib/systemd/systemd >/dev/null
docker run -d --name "$client" --hostname "$client" --network "$net" --privileged \
  --tmpfs /run --tmpfs /run/lock "$client_image" /lib/systemd/systemd >/dev/null
for host in "$server" "$client"; do
  for _ in $(seq 60); do
    state=$(docker exec "$host" systemctl is-system-running 2>/dev/null || true)
    [[ $state == running || $state == degraded ]] && break
    sleep 1
  done
done

# Test network only: Arch Linux resolves names with systemd-resolved, which
# does not know Docker's DNS for the container names (it-server)
for pair in "$server:$server_os" "$client:$client_os"; do
  [[ ${pair#*:} == arch ]] || continue
  docker exec "${pair%%:*}" sh -c 'mkdir -p /etc/systemd/resolved.conf.d &&
    printf "[Resolve]\nDNS=127.0.0.11\nResolveUnicastSingleLabel=yes\n" >/etc/systemd/resolved.conf.d/docker.conf &&
    systemctl restart systemd-resolved'
done

on() { docker exec "$1" bash -c "$2"; }
ip_of() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }

# SSH access like on real hosts: a key for this run, a user with sudo on
# Debian and Ubuntu and root on Arch Linux. The hosts are reached through an
# own SSH config, so ~/.ssh/config and known_hosts of this computer are not used.
ssh-keygen -q -t ed25519 -N '' -C integration -f "$logs/id_ed25519"
: >"$logs/known_hosts"
: >"$logs/ssh_config"
for pair in "$server:$server_os" "$client:$client_os"; do
  host=${pair%%:*}
  if [[ ${pair#*:} == arch ]]; then
    user=root
    on "$host" 'pacman -Syu --noconfirm --needed openssh >/dev/null && systemctl enable --quiet --now sshd'
  else
    user=ansible
    on "$host" "useradd -m -s /bin/bash $user && echo '$user ALL=(ALL) NOPASSWD: ALL' >/etc/sudoers.d/$user &&
      chmod 0440 /etc/sudoers.d/$user && systemctl enable --quiet --now ssh"
  fi
  home=$(on "$host" "getent passwd $user | cut -d: -f6")
  on "$host" "install -d -m 0700 -o $user -g $user $home/.ssh"
  docker cp "$logs/id_ed25519.pub" "$host:$home/.ssh/authorized_keys"
  on "$host" "chown $user:$user $home/.ssh/authorized_keys && chmod 0600 $home/.ssh/authorized_keys"
  ip=$(ip_of "$host")
  for _ in $(seq 30); do
    keys=$(ssh-keyscan -T 2 "$ip" 2>/dev/null || true)
    [[ -n $keys ]] && break
    sleep 1
  done
  echo "$keys" >>"$logs/known_hosts"
  printf 'Host %s\n  HostName %s\n  User %s\n' "$host" "$ip" "$user" >>"$logs/ssh_config"
done
printf 'Host *\n  IdentityFile %s\n  IdentitiesOnly yes\n  UserKnownHostsFile %s\n' \
  "$logs/id_ed25519" "$logs/known_hosts" >>"$logs/ssh_config"

playbook() {
  ANSIBLE_FORCE_COLOR=0 ANSIBLE_SSH_COMMON_ARGS="-F $logs/ssh_config" \
    ./run-playbook.sh --no-vault --inventory tests/integration/hosts.ini ${extra[@]+"${extra[@]}"} "$@"
}

fail=0
# Without pipefail: grep -q stops reading at the first match, and the writer
# then fails with SIGPIPE although the check passed
check() {
  if (set +o pipefail; eval "$2") >/dev/null 2>&1; then echo "ok   $1"; else
    echo "FAIL $1"
    fail=1
  fi
}

# The Caddy GeoIP setup of earlier versions: removed by the first run
on "$server" 'mkdir -p /var/lib/caddy/geoip && touch /var/lib/caddy/geoip/dbip-country-lite.mmdb &&
  printf "[Service]\nType=oneshot\nExecStart=/bin/true\n" >/etc/systemd/system/webguard-caddy-geoip-update.service &&
  printf "[Timer]\nOnCalendar=weekly\n[Install]\nWantedBy=timers.target\n" >/etc/systemd/system/webguard-caddy-geoip-update.timer &&
  systemctl daemon-reload && systemctl enable --quiet --now webguard-caddy-geoip-update.timer'

# Left behind by an interrupted earlier run: must not be installed
on "$server" 'printf "#!/bin/sh\necho v0.0.1\n" >/tmp/xcaddy && chmod +x /tmp/xcaddy'

echo "== first run"
if ! playbook | tee "$logs/run1.log"; then
  echo "FAIL first run (ansible-playbook exit code ${PIPESTATUS[0]})"
  for host in "$server" "$client"; do
    echo "--- failed units on $host"
    on "$host" 'for unit in $(systemctl list-units --failed --plain --no-legend | cut -d" " -f1); do journalctl -u "$unit" --no-pager -n 20; done' || true
  done
  exit 1
fi

# The service behind the tunnel, on the client. Started after the first run,
# which installs Python; Rathole connects to it on demand.
docker cp tests/integration/app.py "$client:/opt/app.py"
on "$client" 'systemd-run --unit it-app python3 /opt/app.py' >/dev/null
for _ in $(seq 30); do
  on "$client" 'curl -s --max-time 2 http://127.0.0.1:8080/' >/dev/null 2>&1 && break
  sleep 1
done

server_ip=$(ip_of "$server")
client_ip=$(ip_of "$client")
https() { on "$client" "curl -sk --max-time 5 --resolve web.test:443:$server_ip $* https://web.test/"; }

# Shown when the site does not answer through the tunnel
diagnose() {
  echo "--- diagnostics"
  echo "HTTP status: $(https -o /dev/null -w '%{http_code}' || true)"
  echo "Caddy on the server:"
  on "$server" 'systemctl is-active caddy; journalctl -u caddy --no-pager -n 30' || true
  echo "server, Rathole port on 127.0.0.1:18080:"
  on "$server" 'curl -s --max-time 3 http://127.0.0.1:18080/' || true
  echo "client, app on 127.0.0.1:8080:"
  on "$client" 'curl -s --max-time 3 http://127.0.0.1:8080/; systemctl is-active it-app' || true
  on "$server" 'journalctl -u rathole --no-pager -n 15' || true
  on "$client" 'journalctl -u rathole --no-pager -n 15' || true
  on "$server" 'tail -n 3 /var/log/caddy/*.access.log' || true
  echo "---"
}

echo "== checks"
check "server services are active" "on $server 'systemctl is-active caddy crowdsec crowdsec-firewall-bouncer crowdsec-web-ui rathole'"
check "client tunnel is active" "on $client 'systemctl is-active rathole'"
# Rathole may still be reconnecting after the handlers of the run
site_up() { for _ in $(seq 15); do https | grep -q 'hello from the client' && return 0; sleep 2; done; return 1; }
check "site answers through the tunnel" "site_up"
https | grep -q 'hello from the client' || diagnose
headers=$(on "$client" "curl -sk --max-time 5 --resolve web.test:443:$server_ip https://web.test/headers" || true)
check "the app sees the client IP, the scheme and the host" \
  "grep -qx 'X-Forwarded-For: $client_ip' <<<\"\$headers\" && grep -qx 'X-Forwarded-Proto: https' <<<\"\$headers\" && grep -qx 'X-Forwarded-Host: web.test' <<<\"\$headers\""
check "HSTS is sent" "https -I | grep -qi '^strict-transport-security: max-age=31536000'"
check "no Server header" "! https -I | grep -qi '^server:'"
check "the GeoIP table is loaded" "on $server 'nft list table inet webguard_geoip' | grep -q 'tcp dport { 80, 443 } ip saddr != @allow4'"
check "the GeoIP allowlist covers the passed-through UDP port" "on $server 'nft list table inet webguard_geoip' | grep -q 'udp dport { 443, 51820 } ip saddr != @allow4'"
check "the GeoIP allowlist leaves SSH and Rathole open" "! on $server 'nft list table inet webguard_geoip' | grep -qE 'dport \\{[^}]*\\b(22|2333)\\b'"
check "the GeoIP ranges are downloaded" "on $server 'test -s /var/lib/webguard-geoip/countries.nft'"
check "the GeoIP allowlist has the ranges of the country" "test \"\$(on $server 'nft list set inet webguard_geoip allow4' | wc -l)\" -gt 1000"
check "an address outside the allowlist is not in the set" "! on $server 'nft get element inet webguard_geoip allow4 \"{ 203.0.113.7 }\"'"
check "the GeoIP rules are loaded at boot" "on $server 'systemctl is-enabled webguard-geoip'"
check "the GeoIP ranges are refreshed weekly" "on $server 'systemctl is-enabled webguard-geoip-update.timer'"
check "a private address passes the GeoIP allowlist" "https | grep -q 'hello from the client'"
check "the Caddy GeoIP setup of earlier versions is removed" "on $server '! test -e /etc/systemd/system/webguard-caddy-geoip-update.timer && ! test -e /var/lib/caddy/geoip'"
check "Caddy is built without the GeoIP matcher" "! on $server 'caddy list-modules' | grep -q maxmind"
check "Caddy admin API only on its socket" "on $server 'test -S /run/caddy/admin.sock && ! curl -s --max-time 2 http://localhost:2019/config/'"
check "Caddy sandbox exposure below 2" "on $server \"systemd-analyze security caddy.service | tail -1 | grep -qE 'level for caddy.service: [01]\\.'\""
# Reverse service: the client listens, the server connects to its own Local API,
# which answers without a bouncer key with 401 or 403
lapi_status() { on "$client" "curl -s -o /dev/null -w '%{http_code}' --max-time 3 http://127.0.0.1:18443/v1/decisions"; }
check "a reverse service reaches the server's Local API" "lapi_status | grep -qE '^40[13]\$'"
check "the reverse service does not listen on the server" "! on $server 'exec 3<>/dev/tcp/127.0.0.1/18443'"
check "the reverse service opens no port on the server" "! on $server 'nft list table inet webguard' | grep -q 18443"
# CrowdSec Web UI: a Podman container on the server, reached through the reverse
# service 'crowdsec-web-ui' (server port 13000, client port 13001 on all addresses)
ui_health() { curl -s --max-time 5 "http://$1/api/health" | grep -q '"status":"ok"'; }
ui_listeners() { on "$server" "ss -ltnH 'sport = :13000'" | awk '{print $4}'; }
ui_files() { on "$server" 'stat -c %a:%U /etc/crowdsec-web-ui/env /etc/crowdsec/web-ui.machine.password' | tr '\n' ' '; }
ui_user() { on "$server" "podman exec crowdsec-web-ui grep -E '^(Uid|CapEff)' /proc/1/status" | awk '{printf "%s ", $2}'; }
ui_logs() { on "$server" 'journalctl -u crowdsec-web-ui --no-pager'; }
check "the Web UI answers on the client through the tunnel" "on $client 'curl -s --max-time 5 http://127.0.0.1:13001/api/health' | grep -q '\"status\":\"ok\"'"
check "the Web UI answers on the client's LAN address" "on $server 'curl -s --max-time 5 http://$client_ip:13001/api/health' | grep -q '\"status\":\"ok\"'"
check "the Web UI listens on the server's loopback only" "test \"\$(ui_listeners)\" = 127.0.0.1:13000"
check "the Web UI port is closed to the network" "! on $client 'curl -s --max-time 3 http://$server_ip:13000/api/health'"
check "the Web UI runs without root and capabilities" "test \"\$(ui_user)\" = '62500 0000000000000000 '"
check "the Web UI has its own LAPI machine" "on $server 'cscli machines list -o raw' | grep -q '^crowdsec-web-ui,'"
# The UI sends a heartbeat every 30s after a successful login; the Local API
# records it on the machine, so a heartbeat proves the connection
ui_heartbeat() {
  on "$server" "cscli machines list -o json" | python3 -c '
import json, sys
m = [x for x in json.load(sys.stdin) if x.get("machineId") == "crowdsec-web-ui"]
sys.exit(0 if m and m[0].get("last_heartbeat") else 1)'
}
ui_connected() { for _ in $(seq 1 12); do ui_heartbeat && return 0; sleep 5; done; return 1; }
check "the Web UI is connected to the Local API (heartbeat)" "ui_connected"
# With the blocklist import on, the UI loads only the engine's alerts and manual bans
check "the Web UI skips the imported blocklists" "ui_logs | grep -q 'CONFIG_CROWDSEC_ALERT_FILTERS_INCLUDE_ORIGINS'"
# The log goes to the unit's journal once (the journald log driver wrote every line twice)
check "the Web UI logs each line once" "test \"\$(ui_logs | grep -c 'Loaded application configuration')\" -ge 1 && ! ui_logs | grep 'Loaded application configuration' | sed 's/^.*crowdsec-web-ui\\[[0-9]*\\]: //' | sort | uniq -d | grep -q ."
check "the Web UI keeps only the configured image" "test \"\$(on $server 'podman images --quiet ghcr.io/theduffman85/crowdsec-web-ui' | sort -u | wc -l)\" = 1"
check "the Web UI env file and password file are root only" "test \"\$(ui_files)\" = '600:root 600:root '"
check "the Web UI opens no port in the firewall" "! on $server 'nft list table inet webguard' | grep -qE '1300[01]'"
check "firewall opens the passed-through UDP port" "on $server 'nft list table inet webguard' | grep -q 'udp dport { 443, 51820 }'"
on "$server" "systemd-run --unit it-probe python3 -m http.server 9000" >/dev/null
check "firewall drops other ports" "! on $client 'curl -s --max-time 3 http://$server_ip:9000/'"
check "firewall leaves local access" "on $server 'curl -s --max-time 3 http://127.0.0.1:9000/'"
# A script that logs in over and over without a persistent connection must not hit
# the new-connection limit (burst 120, 120/minute); 150 is clearly above the old
# burst of 20 and above the burst, and the logins take long enough to refill it
many_logins() {
  local i
  for i in $(seq 150); do
    ssh -F "$logs/ssh_config" -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=5 "$server" true || return 1
  done
}
check "many quick SSH logins pass the limit" many_logins
check "Caddy bouncer is registered" "on $server 'cscli bouncers list -o raw' | grep -q caddy-bouncer"
check "failed login scenario is loaded" "on $server 'cscli scenarios list -o raw' | grep -q local/login-bf"
# A failed handshake on the Rathole port as CrowdSec reads it from the journal; the
# client's private IP is replaced, since private IPs are never banned
on "$client" "exec 3<>/dev/tcp/$server_ip/2333; printf garbage >&3" >/dev/null 2>&1 || true
sleep 2
rathole_handshake() {
  on "$server" "journalctl -u rathole --no-pager | grep 'Handshake from $client_ip failed' | tail -1 |
    sed 's/$client_ip/198.51.100.70/g' >/tmp/rathole.log && cscli explain --file /tmp/rathole.log --type syslog" |
    grep -q local/rathole-bf
}
check "a failed Rathole handshake reaches the ban scenario" rathole_handshake
check "app whitelists are installed" "on $server 'cscli parsers list -o raw' | grep -q crowdsecurity/nextcloud-whitelist"
check "hub updates are scheduled" "on $server 'systemctl is-enabled crowdsec-hubupdate.timer'"
check "blocklist import is scheduled" "on $server 'systemctl is-active crowdsec-blocklist-import.timer'"
check "blocklist import ran successfully" "test \"\$(on $server 'systemctl show -p Result --value crowdsec-blocklist-import.service')\" = success"
on "$server" 'systemctl is-active crowdsec-blocklist-import.timer && test "$(systemctl show -p Result --value crowdsec-blocklist-import.service)" = success' >/dev/null 2>&1 ||
  on "$server" 'systemctl status --no-pager -n 20 crowdsec-blocklist-import.timer crowdsec-blocklist-import.service' || true
# A CrowdSec restart during the import invalidates its login
start_of() { on "$server" "systemctl show -p ExecMainStartTimestampMonotonic --value $1"; }
check "blocklist import started after the last CrowdSec restart" \
  "test \$(start_of crowdsec-blocklist-import.service) -gt \$(start_of crowdsec.service)"
check "blocklist import ran once" \
  "test \$(on $server 'journalctl -u crowdsec-blocklist-import.service --no-pager' | grep -c 'Completed in') -eq 1"
# The installed programs have the versions of the role defaults
default_of() { sed -n "s/^$2: \"v\{0,1\}\([^\"]*\)\".*/\1/p" "roles/$1/defaults/main.yml"; }
has_version() { # host, command, version
  [[ -n $3 ]] && on "$1" "$2" 2>&1 | grep -qE "(^|[^0-9.])v?${3//./\\.}([^0-9.]|$)"
}
version=$(default_of rathole rathole_version)
check "Rathole $version on the server" "has_version $server '/usr/local/bin/rathole --version' $version"
check "Rathole $version on the client" "has_version $client '/usr/local/bin/rathole --version' $version"
version=$(default_of caddy caddy_version)
check "Caddy $version" "has_version $server '/usr/local/bin/caddy version' $version"
version=$(default_of go_lang go_lang_version)
check "Go $version" "has_version $server '/usr/local/go/bin/go version' $version"
version=$(default_of xcaddy xcaddy_version)
check "xcaddy $version" "has_version $server '/usr/local/bin/xcaddy --version' $version"
check "no download leftovers" "on $server '! ls -d /tmp/go*.tar.gz /tmp/xcaddy_temp.tar.gz /var/tmp/ansible.* 2>/dev/null | grep -q .'"
check "Go is not set up for every login shell" "on $server '! test -e /etc/profile.d/go_env.sh'"
crowdsec_versions() { # label, CrowdSec version, firewall bouncer version
  check "CrowdSec $2$1" "has_version $server 'crowdsec -version' $2"
  check "CrowdSec firewall bouncer $3$1" "has_version $server 'crowdsec-firewall-bouncer -V' $3"
}
crowdsec_versions "" "$(default_of crowdsec crowdsec_version)" "$(default_of crowdsec crowdsec_firewall_bouncer_version)"
version=$(default_of crowdsec_import crowdsec_import_version)
check "blocklist import $version" \
  "has_version $server '/opt/crowdsec-blocklist-import/bin/crowdsec-blocklist-import --version' $version"
if [[ -n ${CI:-} ]]; then
  check "swap file is active" "on $server 'swapon --show=NAME --noheadings' | grep -q /swap/swapfile"
fi

on "$server" "cscli decisions add --ip $client_ip --duration 10m" >/dev/null
sleep 20 # Caddy bouncer polls every 15 s
check "a banned IP is blocked" "! https | grep -q 'hello from the client'"
on "$server" "cscli decisions delete --ip $client_ip" >/dev/null
sleep 20
check "the IP is allowed again after unbanning" "https | grep -q 'hello from the client'"

echo "== second run (nothing may change)"
if ! playbook | tee "$logs/run2.log"; then
  echo "FAIL second run (ansible-playbook exit code ${PIPESTATUS[0]})"
  fail=1
fi
# Packages published since the first run are a real change of the system
# upgrade, not of the playbook: Arch Linux is a rolling release, Debian and
# Ubuntu publish updates at any time
changed_tasks() {
  awk '/^(TASK|RUNNING HANDLER) \[/ { task = $0 }
    /^changed: / && task !~ /Upgrade the system \(Arch Linux\)|perform a system upgrade \(Debian-based systems\)/ { print task }' "$1" | uniq
}
changed=$(changed_tasks "$logs/run2.log" | wc -l)
if [[ $changed -ne 0 ]]; then
  echo "FAIL second run changed $changed task(s):"
  changed_tasks "$logs/run2.log"
  fail=1
else
  echo "ok   second run changed nothing"
fi

echo "== check mode"
# A new ntfy token changes its file, so --diff would show it. From a file:
# run-playbook.sh prints its command line.
echo 'ntfy_auth_token: LEAKCHECK-NTFY' >"$logs/ntfy.yml"
if playbook --check --diff -e "@$logs/ntfy.yml" >"$logs/check.log" 2>&1; then echo "ok   --check --diff passes"; else
  echo "FAIL --check --diff"
  grep -E '^(fatal|failed):' -A3 "$logs/check.log" | head -40
  fail=1
fi
check "--diff does not show the ntfy token" "! grep -q LEAKCHECK-NTFY '$logs/check.log'"

# Updates (older versions here) are previewed without being downloaded
if playbook --check -e go_lang_version=1.27.2 -e xcaddy_version=0.4.5 -e rathole_version=0.6.0 \
  -e crowdsec_firewall_bouncer_version=0.0.34 >"$logs/check-update.log" 2>&1; then
  echo "ok   --check passes with pending updates"
else
  echo "FAIL --check passes with pending updates"
  grep -E '^(fatal|failed):' -A3 "$logs/check-update.log" | head -40
  fail=1
fi
for host in "$server" "$client"; do
  check "--check leaves no download directories on $host" "on $host '! ls -d /var/tmp/ansible.* /tmp/rathole_* 2>/dev/null | grep -q .'"
done

# Versions before the role defaults; also available on the APT repository.
# CrowdSec: the previous default, as on hosts that update. Much older versions
# get an older hub index, which lacks whitelists the role installs.
# Before the key change: that key is only passed with -e, these runs use the
# stored one.
echo "== CrowdSec version change"
# Arch Linux: the role keeps an existing config.yaml, and 1.8.1 cannot read the
# pprof block that 1.8.3 added. Delete the file as the README describes for a
# downgrade, so the older archive installs the configuration of that version.
if [[ $server_os == arch ]]; then
  on "$server" 'rm -f /etc/crowdsec/config.yaml'
fi
playbook -e crowdsec_version=1.8.1 -e crowdsec_firewall_bouncer_version=0.0.34 --tags crowdsec >"$logs/older.log" 2>&1 || {
  tail -30 "$logs/older.log"
  fail=1
}
crowdsec_versions " after the change to an older version" 1.8.1 0.0.34
playbook --tags crowdsec >"$logs/newer.log" 2>&1 || {
  tail -30 "$logs/newer.log"
  fail=1
}
crowdsec_versions " after the update" "$(default_of crowdsec crowdsec_version)" "$(default_of crowdsec crowdsec_firewall_bouncer_version)"
check "CrowdSec runs after the update" "on $server 'systemctl is-active crowdsec crowdsec-firewall-bouncer'"
check "the site answers after the update" "https | grep -q 'hello from the client'"

echo "== new Caddy bouncer key"
new_key=$(head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 32)
playbook -e "crowdsec_api_key=$new_key" --tags caddy,crowdsec >"$logs/key.log" 2>&1 || {
  tail -30 "$logs/key.log"
  fail=1
}
check "Caddy uses the new key" "on $server 'grep -q \"api_key $new_key\" /etc/caddy/Caddyfile'"
check "the Local API accepts the new key" "on $server \"curl -s -o /dev/null -w '%{http_code}' -I -H 'X-Api-Key: $new_key' http://127.0.0.1:8080/v1/decisions\" | grep -q 200"
check "the site answers with the new key" "https | grep -q 'hello from the client'"

# The key above is only passed with -e; the stored file still holds the generated
# key. A run without it registers that key again, so the runs below (some only
# tag caddy and would otherwise render a key the Local API has replaced) work.
playbook >"$logs/key-stored.log" 2>&1 || {
  tail -30 "$logs/key-stored.log"
  fail=1
}
check "the generated key is used again without crowdsec_api_key" "! on $server 'grep -q \"api_key $new_key\" /etc/caddy/Caddyfile'"
check "the site answers with the stored key" "https | grep -q 'hello from the client'"

echo "== firewall removed from the running system"
on "$server" 'nft delete table inet webguard'
playbook --tags rathole,firewall >"$logs/reload.log" 2>&1 || {
  tail -30 "$logs/reload.log"
  fail=1
}
check "a removed firewall is loaded again" "on $server 'nft list table inet webguard' >/dev/null"

# Rules that lock out the SSH connection must be rolled back. A limit of one new
# connection per hour does that: with a connection per module call (no
# ControlMaster), the first new connection after loading passes (the reconnect
# check), the next one (cancelling the rollback) is dropped, so the playbook
# fails and the timer removes the table again.
echo "== rollback on lockout"
ssh_server() { ssh -F "$logs/ssh_config" -o ControlMaster=no -o ControlPath=none -o ConnectTimeout=5 "$server" "$@"; }
if ANSIBLE_SSH_ARGS='-o ControlMaster=no -o ControlPath=none' \
  playbook --tags rathole,firewall -e firewall_rollback_seconds=30 \
  -e firewall_conn_limit_rate=1/hour -e firewall_conn_limit_burst=1 >"$logs/lockout.log" 2>&1; then
  echo "FAIL lockout: the playbook fails"
  fail=1
else
  echo "ok   lockout: the playbook fails"
fi
# The rollback runs 30 s after loading
back=0
for _ in $(seq 30); do
  if ssh_server true >/dev/null 2>&1; then
    back=1
    break
  fi
  sleep 2
done
check "lockout: SSH works again after the rollback" "test $back -eq 1"
check "lockout: rules removed" "! on $server 'nft list table inet webguard'"
check "lockout: not loaded at boot" "! on $server 'systemctl is-enabled webguard-firewall'"
if [[ $back -eq 0 ]]; then
  tail -30 "$logs/lockout.log"
  # Never leave the server locked out for the next sections
  on "$server" 'nft delete table inet webguard' || true
fi
# Restore: the rules file still has the limit of one per hour, so this changes it
playbook --tags rathole,firewall >"$logs/restore.log" 2>&1 || {
  tail -30 "$logs/restore.log"
  fail=1
}
check "the firewall is loaded again after the lockout test" "on $server 'nft list table inet webguard' | grep -q 'rate over 120/minute'"
check "the firewall is loaded at boot again" "on $server 'systemctl is-enabled webguard-firewall'"
check "the site answers after the lockout test" "https | grep -q 'hello from the client'"

echo "== firewall off"
playbook -e enable_firewall=false --tags rathole,firewall >"$logs/off.log" 2>&1 || {
  tail -30 "$logs/off.log"
  fail=1
}
check "turning the firewall off removes it" "! on $server 'nft list tables' | grep -qx 'table inet webguard'"
check "turning the firewall off keeps the GeoIP allowlist" "on $server 'nft list tables' | grep -qx 'table inet webguard_geoip'"
check "the site still answers" "https | grep -q 'hello from the client'"

echo "== GeoIP without the private bypass"
# The client is private; without the bypass it counts as a country outside the
# allowlist. SSH and the tunnel keep working, the web ports are dropped.
playbook --tags rathole,firewall -e firewall_geoip_allow_private=false >"$logs/geoip-strict.log" 2>&1 || {
  tail -30 "$logs/geoip-strict.log"
  fail=1
}
check "a client outside the allowlist is dropped on 443" "! https"
check "the drop is counted" "on $server 'nft list table inet webguard_geoip' | grep -qE 'counter packets [1-9]'"
check "the tunnel stays up for a client outside the allowlist" "on $client 'systemctl is-active rathole'"
playbook --tags rathole,firewall \
  -e "{\"firewall_geoip_allow_private\": false, \"firewall_geoip_allowed_ips\": [\"$client_ip\"]}" >"$logs/geoip-listed.log" 2>&1 || {
  tail -30 "$logs/geoip-listed.log"
  fail=1
}
check "a listed address passes the allowlist" "site_up"

echo "== GeoIP off"
playbook -e enable_geoip=false --tags rathole,firewall >"$logs/geoip-off.log" 2>&1 || {
  tail -30 "$logs/geoip-off.log"
  fail=1
}
check "turning the GeoIP allowlist off removes the table" "! on $server 'nft list tables' | grep -q webguard_geoip"
check "turning the GeoIP allowlist off removes the units" "! on $server 'systemctl is-enabled webguard-geoip-update.timer' && on $server '! test -e /etc/systemd/system/webguard-geoip.service'"
check "turning the GeoIP allowlist off removes the script, rules and ranges" "on $server '! test -e /usr/local/sbin/webguard-geoip-update && ! test -e /etc/nftables.d/webguard-geoip.nft && ! test -e /var/lib/webguard-geoip'"
check "the site answers without the GeoIP allowlist" "site_up"

echo "== CrowdSec Web UI image of an earlier version"
# A tiny image under the same repository (no download) stands for the old version
# (an empty import: podman build mounts an overlay over its context, which fails
# on Arch in CI)
on "$server" "tar -cf - --files-from /dev/null | podman import --quiet - ghcr.io/theduffman85/crowdsec-web-ui:old" >/dev/null
playbook --tags crowdsec_web_ui >"$logs/web-ui-old-image.log" 2>&1 || {
  tail -30 "$logs/web-ui-old-image.log"
  fail=1
}
check "an image of an earlier version is removed" "! on $server 'podman images --format {{.Tag}} ghcr.io/theduffman85/crowdsec-web-ui' | grep -qx old"
check "the configured image stays" "on $server 'curl -s --max-time 5 http://127.0.0.1:13000/api/health' | grep -q '\"status\":\"ok\"'"

echo "== CrowdSec Web UI off"
playbook -e enable_crowdsec_web_ui=false --tags crowdsec_web_ui,rathole >"$logs/web-ui-off.log" 2>&1 || {
  tail -30 "$logs/web-ui-off.log"
  fail=1
}
check "turning the Web UI off stops the service" "! on $server 'systemctl is-active crowdsec-web-ui'"
check "turning the Web UI off removes the unit and the config" "on $server '! test -e /etc/systemd/system/crowdsec-web-ui.service && ! test -e /etc/crowdsec-web-ui'"
check "turning the Web UI off removes the container" "! on $server 'podman ps -a --format {{.Names}}' | grep -q crowdsec-web-ui"
check "turning the Web UI off removes its LAPI machine" "! on $server 'cscli machines list -o raw' | grep -q '^crowdsec-web-ui,'"
check "turning the Web UI off removes its image" "test -z \"\$(on $server 'podman images --quiet ghcr.io/theduffman85/crowdsec-web-ui')\""
check "turning the Web UI off keeps its data" "on $server 'test -d /var/lib/crowdsec-web-ui'"
check "turning the Web UI off closes the client port" "! on $client 'curl -s --max-time 3 http://127.0.0.1:13001/api/health'"
# The Rathole config changed, so both ends restarted; the client reconnects
# with a backoff, give it time before checking the site
check "the site still answers without the Web UI" "site_up"

exit $fail
