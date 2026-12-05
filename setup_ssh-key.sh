#!/usr/bin/env bash
set -euo pipefail

KEY_NAME="${1:-${USER}-$(hostname -s)}"
KEY_PATH="$HOME/.ssh/$KEY_NAME"
COMMENT="${USER}@$(hostname -s)"

mkdir -p "$HOME/.ssh"
chmod 700 "$HOME/.ssh"

if [[ -e "$KEY_PATH" ]]; then
    echo "Key already exists: $KEY_PATH" >&2
    exit 1
fi

ssh-keygen -t ed25519 -N "" -C "$COMMENT" -f "$KEY_PATH"

chmod 600 "$KEY_PATH"
chmod 644 "$KEY_PATH.pub"

echo
echo "Private: $KEY_PATH"
echo "Public:  $KEY_PATH.pub"
ssh-keygen -lf "$KEY_PATH.pub"