#!/usr/bin/env bash
set -euo pipefail

SCRIPT_URL="${SCRIPT_URL:-https://raw.githubusercontent.com/wind9983-design/pve_shell/main/pve9-auto-install-windows.sh}"
INSTALL_PATH="${INSTALL_PATH:-/usr/local/sbin/pve9-auto-install-windows}"

die() {
  echo "ERROR: $*" >&2
  exit 1
}

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  if command -v sudo >/dev/null 2>&1; then
    SUDO="sudo"
  else
    die "Please run as root, or install sudo first"
  fi
else
  SUDO=""
fi

download_to_stdout() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL "$SCRIPT_URL"
    return
  fi

  if command -v wget >/dev/null 2>&1; then
    wget -qO- "$SCRIPT_URL"
    return
  fi

  die "Need curl or wget to download $SCRIPT_URL"
}

TMP_FILE="$(mktemp)"
cleanup() {
  rm -f "$TMP_FILE"
}
trap cleanup EXIT

download_to_stdout >"$TMP_FILE"
[[ -s "$TMP_FILE" ]] || die "Downloaded file is empty: $SCRIPT_URL"

if ! grep -q '^#!/usr/bin/env bash' "$TMP_FILE"; then
  die "Downloaded file does not look like the expected shell script"
fi

$SUDO install -d "$(dirname "$INSTALL_PATH")"
$SUDO install -m 0755 "$TMP_FILE" "$INSTALL_PATH"

cat <<EOF
Installed successfully.

Path: $INSTALL_PATH
Source: $SCRIPT_URL

Next:
  $(basename "$INSTALL_PATH") --help
EOF
