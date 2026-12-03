#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: configure-local-hostname.sh [hostname] [network-interface]

Configure a Debian or Ubuntu host for LAN access over mDNS. The defaults are
the hostname "homelab" and the interface carrying the first IPv4 default route.

Examples:
  sudo ./scripts/configure-local-hostname.sh
  sudo ./scripts/configure-local-hostname.sh homelab wlp1s0
EOF
}

if [[ ${1:-} == "--help" || ${1:-} == "-h" ]]; then
  usage
  exit 0
fi

if (($# > 2)); then
  usage >&2
  exit 2
fi

if ((EUID != 0)); then
  exec sudo "$0" "$@"
fi

LOCAL_HOSTNAME=${1:-homelab}
LAN_INTERFACE=${2:-}

if [[ ! $LOCAL_HOSTNAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
  printf 'Error: hostname must be a lowercase DNS label.\n' >&2
  exit 1
fi

if [[ -z $LAN_INTERFACE ]]; then
  LAN_INTERFACE=$(
    ip -4 route show default |
      awk 'NR == 1 { for (i = 1; i <= NF; i++) if ($i == "dev") { print $(i + 1); exit } }'
  )
fi

if [[ -z $LAN_INTERFACE ]] || ! ip link show "$LAN_INTERFACE" >/dev/null 2>&1; then
  printf 'Error: could not find network interface "%s".\n' "$LAN_INTERFACE" >&2
  exit 1
fi

AVAHI_CONFIG=/etc/avahi/avahi-daemon.conf
HOSTS_FILE=/etc/hosts

if [[ ! -f $AVAHI_CONFIG ]]; then
  printf 'Error: %s is missing; install avahi-daemon first.\n' "$AVAHI_CONFIG" >&2
  exit 1
fi

tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

awk -v hostname="$LOCAL_HOSTNAME" '
  BEGIN { replaced = 0 }
  $1 == "127.0.1.1" {
    if (!replaced) {
      print "127.0.1.1\t" hostname
      replaced = 1
    }
    next
  }
  { print }
  END {
    if (!replaced) {
      print "127.0.1.1\t" hostname
    }
  }
' "$HOSTS_FILE" >"$tmp_dir/hosts"

awk -v interface="$LAN_INTERFACE" '
  BEGIN { in_server = 0; configured = 0 }
  $0 == "[server]" {
    in_server = 1
    print
    next
  }
  in_server && /^\[/ {
    if (!configured) {
      print "allow-interfaces=" interface
      configured = 1
    }
    in_server = 0
  }
  in_server && /^[#[:space:]]*allow-interfaces=/ {
    if (!configured) {
      print "allow-interfaces=" interface
      configured = 1
    }
    next
  }
  { print }
  END {
    if (in_server && !configured) {
      print "allow-interfaces=" interface
    }
  }
' "$AVAHI_CONFIG" >"$tmp_dir/avahi-daemon.conf"

cp --no-clobber --preserve=all "$HOSTS_FILE" "${HOSTS_FILE}.before-homelab"
cp --no-clobber --preserve=all "$AVAHI_CONFIG" "${AVAHI_CONFIG}.before-homelab"
cp "$tmp_dir/hosts" "$HOSTS_FILE"
cp "$tmp_dir/avahi-daemon.conf" "$AVAHI_CONFIG"

hostnamectl set-hostname "$LOCAL_HOSTNAME"
systemctl restart avahi-daemon

printf 'Configured http://%s.local on interface %s.\n' \
  "$LOCAL_HOSTNAME" "$LAN_INTERFACE"
