#!/usr/bin/env bash
# bootstrap-rhel-server.sh — general-purpose web-facing server bootstrap
# Targets: Rocky, AlmaLinux, RHEL, Oracle Linux, CentOS Stream (EL 8/9/10)
#
# Installs/configures: admin user (key-only SSH, NOPASSWD sudo), sshd hardening,
# firewalld, fail2ban, dnf-automatic (+ reboot when needed), sysctl/journald,
# Tailscale, Docker CE, Portainer (agent or server, bound to the Tailscale IP).
#
# Usage:  sudo bash bootstrap-rhel-server.sh --user alice [options]
# Help:   bash bootstrap-rhel-server.sh --help
# Idempotent: safe to re-run.
set -euo pipefail

# ─── Defaults (override with flags) ──────────────────────────────────────────
HOSTNAME_NEW=""                 # empty = keep current
ADMIN_USER=""
ADMIN_UID=""                    # empty = next free UID
ADMIN_SHELL="/bin/bash"
ADMIN_PUBKEY=""
TIMEZONE="UTC"
TS_AUTHKEY=""
TS_EXTRA_ARGS=""
WEB=1                           # open 80/443 publicly
SSH_PUBLIC=1                    # 0 = SSH only via tailscale0
DOCKER=1
PORTAINER="agent"               # agent | server | none
AUTO_UPDATE="security"          # security | all | none
AUTO_REBOOT=1
UPDATE_TIME="04:00"
EXTRA_PACKAGES=""
BASE_PACKAGES=(
  git vim-enhanced tmux htop ncdu tree jq rsync curl wget unzip tar bzip2
  bind-utils nmap-ncat tcpdump mtr lsof strace
  policycoreutils-python-utils dnf-plugins-core dnf-utils
)
OPTIONAL_PACKAGES=(btop zsh borgbackup)   # skipped silently if unavailable

usage() {
  cat <<'EOF'
Usage: sudo bash bootstrap-rhel-server.sh --user NAME [options]

Identity
  --user NAME            admin user (required)
  --uid N                UID for a newly created admin user
  --shell PATH           login shell (default /bin/bash; zsh is installed)
  --pubkey "ssh-ed25519 ..."   public key (repeat for several)
  --pubkey-file PATH     read key(s) from file (repeatable)
                         default: sudo user's, admin's, then root's authorized_keys
  --hostname NAME        set hostname
  --tz ZONE              timezone (default UTC)

Network
  --no-web               do not open 80/443
  --ssh-tailnet-only     close public SSH; SSH only via Tailscale
                         (use on re-run, after Tailscale SSH is verified)
  --ts-authkey KEY       non-interactive Tailscale login
  --ts-args "ARGS"       extra args for 'tailscale up' (e.g. --advertise-exit-node)

Containers
  --no-docker            skip Docker (implies --portainer none)
  --portainer MODE       agent | server | none   (default agent)

Updates
  --updates MODE         security | all | none   (default security)
  --no-auto-reboot       never reboot automatically
  --update-time HH:MM    daily update time (default 04:00, ±30 min jitter)

Misc
  --packages "a b c"     additional packages
  -h, --help
EOF
}

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
home_of() { getent passwd "$1" | cut -d: -f6; }
KEYRE='^(ssh-|ecdsa-|sk-)'

# ─── Arguments ───────────────────────────────────────────────────────────────
PUBKEY_LINES=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)             ADMIN_USER="$2"; shift 2 ;;
    --uid)              ADMIN_UID="$2"; shift 2 ;;
    --shell)            ADMIN_SHELL="$2"; shift 2 ;;
    --pubkey)           PUBKEY_LINES+=("$2"); shift 2 ;;
    --pubkey-file)      [[ -r "$2" ]] || die "cannot read $2"
                        mapfile -t -O "${#PUBKEY_LINES[@]}" PUBKEY_LINES < <(grep -E "$KEYRE" "$2")
                        shift 2 ;;
    --hostname)         HOSTNAME_NEW="$2"; shift 2 ;;
    --tz)               TIMEZONE="$2"; shift 2 ;;
    --no-web)           WEB=0; shift ;;
    --ssh-tailnet-only) SSH_PUBLIC=0; shift ;;
    --ts-authkey)       TS_AUTHKEY="$2"; shift 2 ;;
    --ts-args)          TS_EXTRA_ARGS="$2"; shift 2 ;;
    --no-docker)        DOCKER=0; PORTAINER="none"; shift ;;
    --portainer)        PORTAINER="$2"; shift 2 ;;
    --updates)          AUTO_UPDATE="$2"; shift 2 ;;
    --no-auto-reboot)   AUTO_REBOOT=0; shift ;;
    --update-time)      UPDATE_TIME="$2"; shift 2 ;;
    --packages)         EXTRA_PACKAGES="$2"; shift 2 ;;
    -h|--help)          usage; exit 0 ;;
    *)                  usage; die "unknown option: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "run as root or via sudo"
[[ -n "$ADMIN_USER" ]] || { usage; die "--user is required"; }
[[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "invalid user name: $ADMIN_USER"
[[ "$PORTAINER" =~ ^(agent|server|none)$ ]] || die "--portainer: agent|server|none"
[[ "$AUTO_UPDATE" =~ ^(security|all|none)$ ]] || die "--updates: security|all|none"
[[ "$UPDATE_TIME" =~ ^[0-2][0-9]:[0-5][0-9]$ ]] || die "--update-time: HH:MM"
[[ $DOCKER -eq 1 || "$PORTAINER" == "none" ]] || die "Portainer requires Docker"

# ─── Distribution detection ──────────────────────────────────────────────────
. /etc/os-release
case "$ID" in
  rocky|almalinux|rhel|ol|centos) ;;
  *) [[ "${ID_LIKE:-}" == *rhel* ]] || die "unsupported distribution: $ID" ;;
esac
EL=$(rpm -E %rhel)
[[ "$EL" =~ ^(8|9|10)$ ]] || die "unsupported EL major version: $EL"
log "Detected $PRETTY_NAME (EL$EL)"

INVOKER="${SUDO_USER:-}"; [[ "$INVOKER" == "root" ]] && INVOKER=""

# ─── Pre-flight: SSH key must exist before any lockdown ─────────────────────
if [[ ${#PUBKEY_LINES[@]} -gt 0 ]]; then
  ADMIN_PUBKEY=$(printf '%s\n' "${PUBKEY_LINES[@]}")
else
  ADMIN_HOME_GUESS="/home/$ADMIN_USER"
  id "$ADMIN_USER" &>/dev/null && ADMIN_HOME_GUESS=$(home_of "$ADMIN_USER")
  for f in ${INVOKER:+"$(home_of "$INVOKER")/.ssh/authorized_keys"} \
           "$ADMIN_HOME_GUESS/.ssh/authorized_keys" \
           /root/.ssh/authorized_keys; do
    if [[ -s "$f" ]] && grep -qE "$KEYRE" "$f"; then
      ADMIN_PUBKEY=$(grep -E "$KEYRE" "$f"); log "Using SSH key(s) from $f"; break
    fi
  done
fi
[[ -n "$ADMIN_PUBKEY" ]] || die "no SSH public key found — pass --pubkey/--pubkey-file"
grep -qE "$KEYRE" <<<"$ADMIN_PUBKEY" || die "provided key does not look like an SSH public key"

[[ -n "$INVOKER" && "$INVOKER" != "$ADMIN_USER" ]] \
  && warn "invoked by '$INVOKER'; afterwards only '$ADMIN_USER' may log in via SSH"
[[ "$(getenforce 2>/dev/null || echo Disabled)" == "Enforcing" ]] \
  || warn "SELinux is not enforcing"

# ─── Base system ─────────────────────────────────────────────────────────────
[[ -n "$HOSTNAME_NEW" ]] && { log "Hostname: $HOSTNAME_NEW"; hostnamectl set-hostname "$HOSTNAME_NEW"; }
timedatectl set-timezone "$TIMEZONE"

log "Repositories (EPEL, CRB/PowerTools)"
dnf install -y dnf-plugins-core
case "$ID" in
  rhel)
    rpm -q epel-release &>/dev/null || dnf install -y \
      "https://dl.fedoraproject.org/pub/epel/epel-release-latest-${EL}.noarch.rpm"
    subscription-manager repos --enable "codeready-builder-for-rhel-${EL}-$(arch)-rpms" \
      || warn "could not enable CodeReady Builder (subscription?)" ;;
  ol)
    dnf install -y "oracle-epel-release-el${EL}"
    dnf config-manager --set-enabled "ol${EL}_codeready_builder" \
      || warn "could not enable ol${EL}_codeready_builder" ;;
  *)
    dnf install -y epel-release
    if command -v crb &>/dev/null; then crb enable
    elif [[ $EL -eq 8 ]]; then dnf config-manager --set-enabled powertools
    else dnf config-manager --set-enabled crb
    fi ;;
esac

log "System upgrade"
dnf -y upgrade --refresh

log "Packages"
dnf install -y "${BASE_PACKAGES[@]}" chrony firewalld fail2ban fail2ban-firewalld dnf-automatic
# shellcheck disable=SC2086
dnf install -y --setopt=strict=0 "${OPTIONAL_PACKAGES[@]}" $EXTRA_PACKAGES
systemctl enable --now chronyd
[[ -x "$ADMIN_SHELL" ]] || { warn "$ADMIN_SHELL missing, using /bin/bash"; ADMIN_SHELL=/bin/bash; }

# ─── Admin user ──────────────────────────────────────────────────────────────
log "Admin user: $ADMIN_USER"
if ! id "$ADMIN_USER" &>/dev/null; then
  useradd -m ${ADMIN_UID:+-u "$ADMIN_UID"} -G wheel -s "$ADMIN_SHELL" "$ADMIN_USER"
fi
usermod -aG wheel -s "$ADMIN_SHELL" "$ADMIN_USER"
ADMIN_HOME=$(home_of "$ADMIN_USER")

# sudoers first: if the script dies later, the admin keeps sudo
SUDOERS_TMP=$(mktemp)
echo "$ADMIN_USER ALL=(ALL) NOPASSWD: ALL" > "$SUDOERS_TMP"
visudo -cf "$SUDOERS_TMP" >/dev/null || die "sudoers syntax"
install -m 440 -o root -g root "$SUDOERS_TMP" "/etc/sudoers.d/$ADMIN_USER"
rm -f "$SUDOERS_TMP"

# Merge keys — never overwrite keys the admin already uses
AK="$ADMIN_HOME/.ssh/authorized_keys"
install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$ADMIN_HOME/.ssh"
touch "$AK"
{ cat "$AK"; printf '%s\n' "$ADMIN_PUBKEY"; } | awk 'NF && !seen[$0]++' > "$AK.new"
mv "$AK.new" "$AK"
chmod 600 "$AK"; chown "$ADMIN_USER:$ADMIN_USER" "$AK"
restorecon -R "$ADMIN_HOME/.ssh"
if [[ "$ADMIN_SHELL" == */zsh && ! -e "$ADMIN_HOME/.zshrc" ]]; then
  install -m 644 -o "$ADMIN_USER" -g "$ADMIN_USER" /dev/null "$ADMIN_HOME/.zshrc"
fi
passwd -l "$ADMIN_USER" >/dev/null           # key-only; sudo via NOPASSWD

# ─── SSH hardening ───────────────────────────────────────────────────────────
log "sshd hardening"
# EL8 ships without the Include directive; sshd uses the FIRST value read,
# so the drop-in dir must be included at the top and our file sorts first.
install -d -m 755 /etc/ssh/sshd_config.d
grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config \
  || sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
cat > /etc/ssh/sshd_config.d/00-hardening.conf <<EOF
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
ChallengeResponseAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowUsers $ADMIN_USER
MaxAuthTries 3
LoginGraceTime 30
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
chmod 600 /etc/ssh/sshd_config.d/00-hardening.conf
sshd -t || die "sshd config invalid"
systemctl reload sshd                        # existing sessions stay open

# ─── Kernel / journald ──────────────────────────────────────────────────────
log "sysctl, journald"
cat > /etc/sysctl.d/90-hardening.conf <<'EOF'
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
kernel.kptr_restrict = 2
kernel.dmesg_restrict = 1
fs.protected_hardlinks = 1
fs.protected_symlinks = 1
# Docker + Tailscale need forwarding
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
# Allow binding to the Tailscale IP before tailscale0 is up at boot
net.ipv4.ip_nonlocal_bind = 1
net.ipv6.ip_nonlocal_bind = 1
EOF
sysctl --system >/dev/null
install -d /etc/systemd/journald.conf.d
printf '[Journal]\nSystemMaxUse=500M\n' > /etc/systemd/journald.conf.d/size.conf
systemctl restart systemd-journald

# ─── firewalld ───────────────────────────────────────────────────────────────
log "firewalld"
systemctl enable --now firewalld
firewall-cmd --set-default-zone=public
firewall-cmd --permanent --zone=public --add-port=41641/udp
for svc in cockpit dhcpv6-client; do
  firewall-cmd --permanent --zone=public --remove-service="$svc" &>/dev/null || true
done
if [[ $WEB -eq 1 ]]; then
  firewall-cmd --permanent --zone=public --add-service=http
  firewall-cmd --permanent --zone=public --add-service=https
else
  firewall-cmd --permanent --zone=public --remove-service=http  &>/dev/null || true
  firewall-cmd --permanent --zone=public --remove-service=https &>/dev/null || true
fi
firewall-cmd --permanent --zone=trusted --add-interface=tailscale0
# SSH: public now; restricted only at the end, after Tailscale is verified
firewall-cmd --permanent --zone=public --add-service=ssh
firewall-cmd --reload

# ─── fail2ban ────────────────────────────────────────────────────────────────
log "fail2ban"
cat > /etc/fail2ban/jail.d/sshd.local <<'EOF'
[DEFAULT]
bantime  = 1h
bantime.increment = true
findtime = 10m
maxretry = 5
backend  = systemd
ignoreip = 127.0.0.1/8 ::1 100.64.0.0/10 fd7a:115c:a1e0::/48

[sshd]
enabled = true
EOF
systemctl enable fail2ban
systemctl restart fail2ban

# ─── Automatic updates ──────────────────────────────────────────────────────
if [[ "$AUTO_UPDATE" != "none" ]]; then
  log "dnf-automatic ($AUTO_UPDATE)"
  AUTO=/etc/dnf/automatic.conf
  UTYPE=$([[ "$AUTO_UPDATE" == "security" ]] && echo security || echo default)
  sed -i -E \
    -e "s/^upgrade_type\s*=.*/upgrade_type = $UTYPE/" \
    -e 's/^apply_updates\s*=.*/apply_updates = yes/' \
    -e 's/^download_updates\s*=.*/download_updates = yes/' \
    -e 's/^emit_via\s*=.*/emit_via = stdio/' \
    "$AUTO"
  install -d /etc/systemd/system/dnf-automatic.timer.d
  cat > /etc/systemd/system/dnf-automatic.timer.d/override.conf <<EOF
[Timer]
OnCalendar=
OnCalendar=*-*-* ${UPDATE_TIME}
RandomizedDelaySec=30m
Persistent=true
EOF
  # Version-independent reboot handling (EL8's dnf-automatic has no 'reboot' option)
  install -d /etc/systemd/system/dnf-automatic.service.d
  if [[ $AUTO_REBOOT -eq 1 ]]; then
    cat > /etc/systemd/system/dnf-automatic.service.d/reboot.conf <<'EOF'
[Service]
ExecStartPost=/bin/sh -c '/usr/bin/needs-restarting -r >/dev/null || /usr/bin/systemctl reboot'
EOF
  else
    rm -f /etc/systemd/system/dnf-automatic.service.d/reboot.conf
  fi
  systemctl daemon-reload
  systemctl enable --now dnf-automatic.timer
else
  systemctl disable --now dnf-automatic.timer &>/dev/null || true
fi

# ─── Tailscale ───────────────────────────────────────────────────────────────
log "Tailscale"
[[ -f /etc/yum.repos.d/tailscale.repo ]] || dnf config-manager --add-repo \
  "https://pkgs.tailscale.com/stable/rhel/${EL}/tailscale.repo"
dnf install -y tailscale
systemctl enable --now tailscaled
if ! tailscale ip -4 &>/dev/null; then
  TS_ARGS=(--ssh=false)
  [[ -n "$HOSTNAME_NEW" ]] && TS_ARGS+=(--hostname="$HOSTNAME_NEW")
  [[ -n "$TS_AUTHKEY" ]] && TS_ARGS+=(--authkey="$TS_AUTHKEY")
  # shellcheck disable=SC2206
  [[ -n "$TS_EXTRA_ARGS" ]] && TS_ARGS+=($TS_EXTRA_ARGS)
  tailscale up "${TS_ARGS[@]}"               # prints login URL without auth key
fi
TS_IP=$(tailscale ip -4) || die "Tailscale has no IPv4 address"
log "Tailscale IP: $TS_IP"

# ─── Docker ──────────────────────────────────────────────────────────────────
if [[ $DOCKER -eq 1 ]]; then
  log "Docker CE"
  rpm -q docker-ce &>/dev/null || dnf remove -y podman-docker podman buildah runc &>/dev/null || true
  [[ -f /etc/yum.repos.d/docker-ce.repo ]] || dnf config-manager --add-repo \
    https://download.docker.com/linux/rhel/docker-ce.repo
  dnf install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  install -d /etc/docker
  [[ -f /etc/docker/daemon.json ]] || cat > /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "local",
  "log-opts": { "max-size": "20m", "max-file": "3" },
  "live-restore": true
}
EOF
  install -d /etc/systemd/system/docker.service.d
  printf '[Unit]\nAfter=tailscaled.service\nWants=tailscaled.service\n' \
    > /etc/systemd/system/docker.service.d/tailscale.conf
  systemctl daemon-reload
  systemctl enable --now docker
  usermod -aG docker "$ADMIN_USER"

  case "$PORTAINER" in
    agent)
      log "Portainer Agent on ${TS_IP}:9001"
      docker rm -f portainer_agent &>/dev/null || true
      docker run -d --name portainer_agent --restart=always \
        -p "${TS_IP}:9001:9001" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v /var/lib/docker/volumes:/var/lib/docker/volumes \
        -v /:/host \
        portainer/agent:lts ;;
    server)
      log "Portainer CE on https://${TS_IP}:9443"
      docker volume create portainer_data >/dev/null
      docker rm -f portainer &>/dev/null || true
      docker run -d --name portainer --restart=always \
        -p "${TS_IP}:9443:9443" -p "${TS_IP}:8000:8000" \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -v portainer_data:/data \
        portainer/portainer-ce:lts ;;
  esac
fi

# ─── Optional: restrict SSH to the tailnet ──────────────────────────────────
if [[ $SSH_PUBLIC -eq 0 ]]; then
  log "Restricting SSH to tailscale0"
  firewall-cmd --permanent --zone=public --remove-service=ssh
  firewall-cmd --reload
fi

# ─── Summary ─────────────────────────────────────────────────────────────────
log "Done"
cat <<EOF
Host:           $(hostname)  ($PRETTY_NAME)
Admin user:     $ADMIN_USER  (key-only, NOPASSWD sudo, root login disabled)
Tailscale IP:   $TS_IP
Public ports:   $([[ $SSH_PUBLIC -eq 1 ]] && echo "22/tcp ")$([[ $WEB -eq 1 ]] && echo "80/tcp 443/tcp ")41641/udp
Updates:        $AUTO_UPDATE at ${UPDATE_TIME}±30m, auto-reboot: $([[ $AUTO_REBOOT -eq 1 ]] && echo yes || echo no)
Docker:         $([[ $DOCKER -eq 1 ]] && echo yes || echo no)   Portainer: $PORTAINER

Before closing this session, test in a SECOND terminal:
  ssh ${ADMIN_USER}@${TS_IP}  &&  sudo -v

Notes:
  - Docker-published ports bypass firewalld. Bind container ports to ${TS_IP}
    or 127.0.0.1 unless they are meant to be public (e.g. the reverse proxy).
  - Once Tailscale SSH works, re-run with --ssh-tailnet-only and close 22/tcp
    in any provider firewall.
  - Reboot once to load a new kernel: systemctl reboot
EOF
