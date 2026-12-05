#!/usr/bin/env bash
# setup-ssh-tpm.sh — install ssh-tpm-agent on Fedora and create a TPM-sealed SSH key.
# Idempotent: safe to re-run. Run as normal user (uses sudo where needed).
# Does NOT modify any authorized_keys file.
#
# Usage:
#   ./setup-ssh-tpm.sh            # full setup (terminal + GUI session)
#   ./setup-ssh-tpm.sh --update   # rebuild latest ssh-tpm-agent and restart service
#
# Env overrides: KEY=~/.ssh/id_ecdsa  COMMENT="$USER@$(hostname -s)-tpm"

set -euo pipefail

KEY="${KEY:-$HOME/.ssh/id_ecdsa}"
COMMENT="${COMMENT:-$USER@$(hostname -s)-tpm}"
GOBIN="${GOBIN:-$HOME/go/bin}"
PKG="github.com/foxboron/ssh-tpm-agent/cmd/...@latest"
MARK="# >>> ssh-tpm-agent >>>"
MARK_END="# <<< ssh-tpm-agent <<<"

# Fedora packages:
#   golang         Go toolchain for 'go install'
#   gcc            C compiler for cgo (go-tpm-tools simulator)
#   openssl-devel  headers; fixes 'openssl/aes.h: No such file or directory'
#   tpm2-tools     diagnostics (tpm2_getcap etc.)
#   openssh-clients ssh, ssh-add, ssh-keygen
PACKAGES=(golang gcc openssl-devel tpm2-tools openssh-clients)

UPDATE=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --update)   UPDATE=1 ;;
    -h|--help)  sed -n '2,10p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

log()  { printf '\e[1;34m==>\e[0m %s\n' "$*"; }
warn() { printf '\e[1;33m!!\e[0m %s\n' "$*" >&2; }
die()  { printf '\e[1;31mxx\e[0m %s\n' "$*" >&2; exit 1; }

[[ $EUID -ne 0 ]] || die "Run as your normal user, not root."

install_packages() {
  local missing=()
  for p in "${PACKAGES[@]}"; do rpm -q "$p" &>/dev/null || missing+=("$p"); done
  if [[ ${#missing[@]} -gt 0 ]]; then
    log "Installing: ${missing[*]}"
    sudo dnf install -y "${missing[@]}"
  else
    log "All packages present: ${PACKAGES[*]}"
  fi
}

build() {
  log "Building ssh-tpm-agent ($PKG)"
  go install "$PKG"
  for b in ssh-tpm-agent ssh-tpm-keygen ssh-tpm-add; do
    [[ -x "$GOBIN/$b" ]] || die "Build failed: $GOBIN/$b missing."
  done
}

export PATH="$GOBIN:$PATH"

# --- update mode -------------------------------------------------------------
if [[ $UPDATE -eq 1 ]]; then
  install_packages
  build
  systemctl --user restart ssh-tpm-agent.service 2>/dev/null || true
  log "Updated."
  exit 0
fi

# --- 1. TPM device -----------------------------------------------------------
log "Checking TPM"
[[ -c /dev/tpmrm0 ]] || die "/dev/tpmrm0 missing. Enable TPM 2.0 in BIOS (Security → Security Chip)."

# --- 2. tss group ------------------------------------------------------------
if ! id -nG "$USER" | tr ' ' '\n' | grep -qx tss; then
  log "Adding $USER to group tss"
  sudo usermod -aG tss "$USER"
  warn "Group added. Log out and back in, then re-run this script."
  exit 0
fi
if ! id -nG | tr ' ' '\n' | grep -qx tss; then
  warn "You are in group tss, but this session is not. Log out/in, then re-run."
  exit 0
fi

# --- 3. Packages -------------------------------------------------------------
install_packages

# --- 4. Build ----------------------------------------------------------------
if [[ -x "$GOBIN/ssh-tpm-agent" ]]; then
  log "ssh-tpm-agent already built (use --update to rebuild)"
else
  build
fi

# --- 5. Key ------------------------------------------------------------------
mkdir -p "$HOME/.ssh" && chmod 700 "$HOME/.ssh"
if [[ -f "$KEY.tpm" ]]; then
  log "TPM key exists: $KEY.tpm"
else
  [[ -e "$KEY" ]] && die "$KEY exists (non-TPM key). Set KEY=~/.ssh/<name> and re-run."
  log "Generating TPM key $KEY.tpm — press Enter at the PIN prompt for no PIN"
  ssh-tpm-keygen -f "$KEY" -C "$COMMENT"
fi
[[ -f "$KEY.pub" ]] || die "Public key $KEY.pub missing."

# --- 6. systemd user units ('Unit ... does not exist' fix = daemon-reload) ---
log "Installing systemd user units"
ssh-tpm-agent --install-user-units >/dev/null
systemctl --user daemon-reload
systemctl --user enable --now ssh-tpm-agent.socket
systemctl --user restart ssh-tpm-agent.service 2>/dev/null || true

# --- 7. Shell rc (terminals) -------------------------------------------------
block="$MARK
export PATH=\"\$HOME/go/bin:\$PATH\"
export SSH_AUTH_SOCK=\"\$(ssh-tpm-agent --print-socket)\"
$MARK_END"

for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
  [[ -f "$rc" ]] || continue
  if grep -qF "$MARK" "$rc"; then
    log "$rc already configured"
  else
    log "Configuring $rc"
    printf '\n%s\n' "$block" >> "$rc"
  fi
done

# --- 8. GUI session (VSCode, Git GUIs, file managers) ------------------------
log "Exporting socket to GUI session (environment.d)"
mkdir -p "$HOME/.config/environment.d"
cat > "$HOME/.config/environment.d/50-ssh-tpm-agent.conf" <<'EOF'
SSH_AUTH_SOCK=${XDG_RUNTIME_DIR}/ssh-tpm-agent.sock
PATH=${HOME}/go/bin:${PATH}
EOF
systemctl --user import-environment 2>/dev/null || true
systemctl --user set-environment SSH_AUTH_SOCK="$XDG_RUNTIME_DIR/ssh-tpm-agent.sock"

# --- 9. Verify ---------------------------------------------------------------
export SSH_AUTH_SOCK="$(ssh-tpm-agent --print-socket)"
log "Verifying agent ($SSH_AUTH_SOCK)"
if ssh-add -L | grep -qF "$(cut -d' ' -f2 "$KEY.pub")"; then
  log "OK — key loaded:"
  ssh-keygen -lf "$KEY.pub"
else
  warn "Key not listed by agent. Try: ssh-tpm-add $KEY.tpm ; journalctl --user -u ssh-tpm-agent"
  exit 1
fi

cat <<EOF

Done.
  Terminal: open a new terminal (or: source ~/.bashrc / ~/.zshrc)
  GUI:      log out and back in, then check in a GUI app's terminal:
              echo \$SSH_AUTH_SOCK   # expected: $XDG_RUNTIME_DIR/ssh-tpm-agent.sock
            If GNOME still shows the gcr socket, add to ~/.ssh/config:
              Host *
                  IdentityAgent \${XDG_RUNTIME_DIR}/ssh-tpm-agent.sock
  Public key (deploy manually): $KEY.pub
EOF
