#!/usr/bin/env bash
# install-displaylink.sh
# DisplayLink (evdi akmod from negativo17) on Fedora with Secure Boot enabled.
#
# Two-phase, idempotent:
#   Run 1: creates akmods signing key, queues MOK enrollment, asks for reboot.
#   Run 2: (after enrolling the key in MokManager) installs and starts the driver.
# Re-running at any point is safe.

set -euo pipefail

REPO_URL="https://negativo17.org/repos/fedora-multimedia.repo"
REPO_ID="fedora-multimedia"
REPO_FILE="/etc/yum.repos.d/${REPO_ID}.repo"
INCLUDE_PKGS="displaylink*,*evdi*"
KEY_DER="/etc/pki/akmods/certs/public_key.der"

log()  { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m!!\033[0m  %s\n' "$*" >&2; }
die()  { printf '\033[1;31mxx\033[0m  %s\n' "$*" >&2; exit 1; }

# --- Preconditions ----------------------------------------------------------
[[ $EUID -eq 0 ]] || die "Run as root: sudo $0"
# shellcheck source=/dev/null
. /etc/os-release
[[ ${ID:-} == fedora ]] || die "Fedora only (detected: ${ID:-unknown})."
[[ $(uname -m) == x86_64 ]] || die "x86_64 only."

KREL=$(uname -r)
LATEST_KERNEL=$(rpm -q kernel-core --qf '%{INSTALLTIME} %{VERSION}-%{RELEASE}.%{ARCH}\n' 2>/dev/null \
                | sort -n | tail -n1 | cut -d' ' -f2 || true)
if [[ -n $LATEST_KERNEL && $LATEST_KERNEL != "$KREL" ]]; then
    die "Running kernel $KREL is not the newest installed ($LATEST_KERNEL). Reboot into it first."
fi

log "Installing prerequisites"
dnf install -y akmods mokutil openssl dnf5-plugins "kernel-devel-${KREL}"

# --- Phase 1: signing key + MOK enrollment ----------------------------------
sb_enabled() { mokutil --sb-state 2>/dev/null | grep -q 'SecureBoot enabled'; }

if [[ ! -e $KEY_DER ]]; then
    log "Generating akmods signing key"
    kmodgenca -a
fi
[[ -e $KEY_DER ]] || die "Signing key not found at $KEY_DER after kmodgenca."

if sb_enabled; then
    KEY_STATE=$(mokutil --test-key "$KEY_DER" 2>&1 || true)
    if grep -q 'already enrolled' <<<"$KEY_STATE"; then
        log "Signing key is enrolled in MOK"
    elif grep -q 'enrollment request' <<<"$KEY_STATE"; then
        warn "Key enrollment is pending. Reboot, complete MokManager, then re-run this script."
        exit 0
    else
        log "Queueing key for MOK enrollment (choose a one-time password)"
        mokutil --import "$KEY_DER"
        cat <<'EOF'

Next:
  1. Reboot.
  2. MokManager (blue screen): Enroll MOK -> Continue -> Yes -> password -> Reboot.
  3. Re-run this script.
EOF
        exit 0
    fi
else
    warn "Secure Boot is disabled. Skipping enrollment; module will still be signed."
fi

# --- Phase 2: repository ----------------------------------------------------
if [[ ! -f $REPO_FILE ]]; then
    log "Adding negativo17 ${REPO_ID} repository"
    dnf config-manager addrepo --from-repofile="$REPO_URL"
fi
log "Restricting ${REPO_ID} to: ${INCLUDE_PKGS}"
dnf config-manager setopt "${REPO_ID}.includepkgs=${INCLUDE_PKGS}"
dnf makecache --repo="$REPO_ID" -q

if [[ -z $(dnf repoquery --repo="$REPO_ID" -q akmod-evdi 2>/dev/null) ]]; then
    die "akmod-evdi not available in ${REPO_ID} for Fedora ${VERSION_ID}."
fi

# --- Phase 3: install, build, load ------------------------------------------
log "Installing displaylink and akmod-evdi"
dnf install -y displaylink akmod-evdi

log "Building evdi for ${KREL}"
akmods --force --kernels "$KREL" --kmod evdi

log "Loading evdi"
modprobe evdi || die "modprobe evdi failed. Check: dmesg | grep -i -e evdi -e 'key'"

SIGNER=$(modinfo -F signer evdi 2>/dev/null || true)
[[ -n $SIGNER ]] && log "evdi signed by: $SIGNER" || warn "evdi carries no signature."

# --- Phase 4: service -------------------------------------------------------
UNIT=$(systemctl list-unit-files --no-legend 'displaylink*.service' | awk 'NR==1{print $1}')
[[ -n $UNIT ]] || die "No displaylink systemd unit found."
log "Enabling ${UNIT}"
systemctl enable --now "$UNIT"

systemctl --no-pager --lines=5 status "$UNIT" || true
log "Done. Connect the DisplayLink device."
