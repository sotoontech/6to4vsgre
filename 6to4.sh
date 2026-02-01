#!/usr/bin/env bash
set -euo pipefail

# ------------------------------
# Helpers
# ------------------------------
die() { echo "ERROR: $*" >&2; exit 1; }

need_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    die "Run as root: sudo bash $0"
  fi
}

ask() {
  local prompt="$1"
  local default="${2:-}"
  local var
  if [[ -n "$default" ]]; then
    read -r -p "$prompt [$default]: " var
    echo "${var:-$default}"
  else
    read -r -p "$prompt: " var
    echo "$var"
  fi
}

ask_choice() {
  local prompt="$1"
  shift
  local choices=("$@")
  local c
  while true; do
    echo "$prompt"
    for i in "${!choices[@]}"; do
      echo "  $((i+1))) ${choices[$i]}"
    done
    read -r -p "Select [1-${#choices[@]}]: " c
    if [[ "$c" =~ ^[0-9]+$ ]] && (( c>=1 && c<=${#choices[@]} )); then
      echo "${choices[$((c-1))]}"
      return
    fi
    echo "Invalid choice, try again."
  done
}

cidr_ip_only() {
  # returns IP part of CIDR (e.g. 192.168.13.1/30 -> 192.168.13.1)
  local cidr="$1"
  echo "${cidr%%/*}"
}

iface_exists() {
  ip link show "$1" >/dev/null 2>&1
}

safe_del_link() {
  local name="$1"
  if iface_exists "$name"; then
    ip link set "$name" down || true
    ip tunnel del "$name" 2>/dev/null || ip -6 tunnel del "$name" 2>/dev/null || true
  fi
}

# ------------------------------
# Main
# ------------------------------
need_root

ROLE="$(ask_choice 'Which server do you want to configure?' 'iran' 'kharej')"

PUB_IRAN="$(ask "Public IPv4 of IRAN server (ip-Iran)")"
PUB_KHAREJ="$(ask "Public IPv4 of KHAREJ server (ip-Kharej)")"

V6_PREFIX="$(ask "IPv6 prefix for SIT tunnel" "fc00::/64")"
# We'll ask local/remote v6 explicitly
V6_IRAN="$(ask "Tunnel IPv6 for IRAN side (e.g. fc00::1)")"
V6_KHAREJ="$(ask "Tunnel IPv6 for KHAREJ side (e.g. fc00::2)")"
V6_CIDR="$(ask "IPv6 CIDR length" "64")"

TUN_TYPE="$(ask_choice 'Choose L3 tunnel over IPv6' 'ipip6' 'gre6')"

PRIV4_IRAN_CIDR="$(ask "Private IPv4/CIDR for IRAN side (e.g. 192.168.13.1/30)")"
PRIV4_KHAREJ_CIDR="$(ask "Private IPv4/CIDR for KHAREJ side (e.g. 192.168.13.2/30)")"

MTU_SIT="$(ask "MTU for SIT (6to4) interface" "1480")"
if [[ "$TUN_TYPE" == "ipip6" ]]; then
  MTU_L3="$(ask "MTU for IPIP6 interface" "1440")"
  L3_NAME_IRAN="ipip6Tun_To_KH"
  L3_NAME_KHAREJ="ipip6Tun_To_IR"
else
  MTU_L3="$(ask "MTU for GRE6 interface" "1436")"
  L3_NAME_IRAN="GRE6Tun_To_KH"
  L3_NAME_KHAREJ="GRE6Tun_To_IR"
fi

SIT_NAME_IRAN="6to4_To_KH"
SIT_NAME_KHAREJ="6to4_To_IR"

# NAT rules only on Iran
FWD_PORT=""
FWD_PORT_DEST=""
FWD_DEFAULT_DEST=""
if [[ "$ROLE" == "iran" ]]; then
  FWD_PORT="$(ask "TCP port to forward to KHAREJ private IPv4 (e.g. 47442)")"
  echo "Where should port $FWD_PORT be forwarded?"
  FWD_PORT_DEST="$(ask_choice "Select destination" \
    "$(cidr_ip_only "$PRIV4_KHAREJ_CIDR") (KHAREJ)" \
    "$(cidr_ip_only "$PRIV4_IRAN_CIDR") (IRAN)")"
  echo "Where should ALL other traffic be forwarded?"
  FWD_DEFAULT_DEST="$(ask_choice "Select destination" \
    "$(cidr_ip_only "$PRIV4_IRAN_CIDR") (IRAN)" \
    "$(cidr_ip_only "$PRIV4_KHAREJ_CIDR") (KHAREJ)")"
fi

PERSIST="$(ask_choice "Persist config after reboot?" "no" "yes (systemd + iptables-persistent)")"

# ------------------------------
# Apply configuration
# ------------------------------
echo "==> Applying configuration..."

if [[ "$ROLE" == "iran" ]]; then
  # Clean existing if present
  safe_del_link "$SIT_NAME_IRAN"
  safe_del_link "$L3_NAME_IRAN"

  # Step 1: SIT
  ip tunnel add "$SIT_NAME_IRAN" mode sit remote "$PUB_KHAREJ" local "$PUB_IRAN"
  ip -6 addr add "${V6_IRAN}/${V6_CIDR}" dev "$SIT_NAME_IRAN"
  ip link set "$SIT_NAME_IRAN" mtu "$MTU_SIT"
  ip link set "$SIT_NAME_IRAN" up

  # Step 3: L3 over IPv6
  if [[ "$TUN_TYPE" == "ipip6" ]]; then
    ip -6 tunnel add "$L3_NAME_IRAN" mode ipip6 remote "$V6_KHAREJ" local "$V6_IRAN"
  else
    ip -6 tunnel add "$L3_NAME_IRAN" mode ip6gre remote "$V6_KHAREJ" local "$V6_IRAN"
  fi
  ip addr add "$PRIV4_IRAN_CIDR" dev "$L3_NAME_IRAN"
  ip link set "$L3_NAME_IRAN" mtu "$MTU_L3"
  ip link set "$L3_NAME_IRAN" up

  # NAT/FWD rules (replace old rules safely by inserting at top)
  sysctl -w net.ipv4.ip_forward=1 >/dev/null

  # Flush only our specific rules? We'll add a dedicated chain for safety.
  if ! iptables -t nat -L TUN_FWD >/dev/null 2>&1; then
    iptables -t nat -N TUN_FWD
  else
    iptables -t nat -F TUN_FWD
  fi

  # 1) Port-specific DNAT
  iptables -t nat -A TUN_FWD -p tcp --dport "$FWD_PORT" -j DNAT --to-destination "${FWD_PORT_DEST%% *}"

  # 2) All other traffic
  iptables -t nat -A TUN_FWD -j DNAT --to-destination "${FWD_DEFAULT_DEST%% *}"

  # Ensure PREROUTING jumps to our chain (avoid duplicates)
  if ! iptables -t nat -C PREROUTING -j TUN_FWD >/dev/null 2>&1; then
    iptables -t nat -A PREROUTING -j TUN_FWD
  fi

  # Masquerade
  if ! iptables -t nat -C POSTROUTING -j MASQUERADE >/dev/null 2>&1; then
    iptables -t nat -A POSTROUTING -j MASQUERADE
  fi

else
  # KHAREJ
  safe_del_link "$SIT_NAME_KHAREJ"
  safe_del_link "$L3_NAME_KHAREJ"

  # Step 2: SIT
  ip tunnel add "$SIT_NAME_KHAREJ" mode sit remote "$PUB_IRAN" local "$PUB_KHAREJ"
  ip -6 addr add "${V6_KHAREJ}/${V6_CIDR}" dev "$SIT_NAME_KHAREJ"
  ip link set "$SIT_NAME_KHAREJ" mtu "$MTU_SIT"
  ip link set "$SIT_NAME_KHAREJ" up

  # Step 4: L3 over IPv6
  if [[ "$TUN_TYPE" == "ipip6" ]]; then
    ip -6 tunnel add "$L3_NAME_KHAREJ" mode ipip6 remote "$V6_IRAN" local "$V6_KHAREJ"
  else
    ip -6 tunnel add "$L3_NAME_KHAREJ" mode ip6gre remote "$V6_IRAN" local "$V6_KHAREJ"
  fi
  ip addr add "$PRIV4_KHAREJ_CIDR" dev "$L3_NAME_KHAREJ"
  ip link set "$L3_NAME_KHAREJ" mtu "$MTU_L3"
  ip link set "$L3_NAME_KHAREJ" up
fi

echo "==> Done. Quick checks:"
echo "  - Interfaces:"
ip -br link | grep -E "6to4_To_|ipip6Tun_|GRE6Tun_" || true
echo "  - Addresses:"
ip -br addr show | grep -E "6to4_To_|ipip6Tun_|GRE6Tun_" || true

if [[ "$ROLE" == "iran" ]]; then
  echo "  - Try: ping6 $V6_KHAREJ"
  echo "  - Try: ping $(cidr_ip_only "$PRIV4_KHAREJ_CIDR")"
else
  echo "  - Try: ping6 $V6_IRAN"
  echo "  - Try: ping $(cidr_ip_only "$PRIV4_IRAN_CIDR")"
fi

# ------------------------------
# Persistence
# ------------------------------
if [[ "$PERSIST" == "yes (systemd + iptables-persistent)" ]]; then
  echo "==> Setting up persistence..."

  # Save iptables rules (only meaningful on Iran; but harmless on kharej too)
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y >/dev/null 2>&1 || true
    apt-get install -y iptables-persistent >/dev/null 2>&1 || true
  fi

  mkdir -p /usr/local/sbin
  SELF_SCRIPT="/usr/local/sbin/tunnel6to4_apply.sh"

  # Create an apply script with the collected variables baked in
  cat > "$SELF_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail

ROLE="$ROLE"
PUB_IRAN="$PUB_IRAN"
PUB_KHAREJ="$PUB_KHAREJ"
V6_IRAN="$V6_IRAN"
V6_KHAREJ="$V6_KHAREJ"
V6_CIDR="$V6_CIDR"
TUN_TYPE="$TUN_TYPE"
PRIV4_IRAN_CIDR="$PRIV4_IRAN_CIDR"
PRIV4_KHAREJ_CIDR="$PRIV4_KHAREJ_CIDR"
MTU_SIT="$MTU_SIT"
MTU_L3="$MTU_L3"

SIT_NAME_IRAN="6to4_To_KH"
SIT_NAME_KHAREJ="6to4_To_IR"

if [[ "\$TUN_TYPE" == "ipip6" ]]; then
  L3_NAME_IRAN="ipip6Tun_To_KH"
  L3_NAME_KHAREJ="ipip6Tun_To_IR"
else
  L3_NAME_IRAN="GRE6Tun_To_KH"
  L3_NAME_KHAREJ="GRE6Tun_To_IR"
fi

iface_exists(){ ip link show "\$1" >/dev/null 2>&1; }
safe_del_link(){
  local name="\$1"
  if iface_exists "\$name"; then
    ip link set "\$name" down || true
    ip tunnel del "\$name" 2>/dev/null || ip -6 tunnel del "\$name" 2>/dev/null || true
  fi
}

if [[ "\$ROLE" == "iran" ]]; then
  safe_del_link "\$SIT_NAME_IRAN"
  safe_del_link "\$L3_NAME_IRAN"

  ip tunnel add "\$SIT_NAME_IRAN" mode sit remote "\$PUB_KHAREJ" local "\$PUB_IRAN"
  ip -6 addr add "\${V6_IRAN}/\${V6_CIDR}" dev "\$SIT_NAME_IRAN"
  ip link set "\$SIT_NAME_IRAN" mtu "\$MTU_SIT"
  ip link set "\$SIT_NAME_IRAN" up

  if [[ "\$TUN_TYPE" == "ipip6" ]]; then
    ip -6 tunnel add "\$L3_NAME_IRAN" mode ipip6 remote "\$V6_KHAREJ" local "\$V6_IRAN"
  else
    ip -6 tunnel add "\$L3_NAME_IRAN" mode ip6gre remote "\$V6_KHAREJ" local "\$V6_IRAN"
  fi
  ip addr add "\$PRIV4_IRAN_CIDR" dev "\$L3_NAME_IRAN"
  ip link set "\$L3_NAME_IRAN" mtu "\$MTU_L3"
  ip link set "\$L3_NAME_IRAN" up

  sysctl -w net.ipv4.ip_forward=1 >/dev/null

  # Dedicated NAT chain
  if ! iptables -t nat -L TUN_FWD >/dev/null 2>&1; then
    iptables -t nat -N TUN_FWD
  else
    iptables -t nat -F TUN_FWD
  fi

  FWD_PORT="$FWD_PORT"
  FWD_PORT_DEST="${FWD_PORT_DEST%% *}"
  FWD_DEFAULT_DEST="${FWD_DEFAULT_DEST%% *}"

  iptables -t nat -A TUN_FWD -p tcp --dport "\$FWD_PORT" -j DNAT --to-destination "\$FWD_PORT_DEST"
  iptables -t nat -A TUN_FWD -j DNAT --to-destination "\$FWD_DEFAULT_DEST"

  if ! iptables -t nat -C PREROUTING -j TUN_FWD >/dev/null 2>&1; then
    iptables -t nat -A PREROUTING -j TUN_FWD
  fi

  if ! iptables -t nat -C POSTROUTING -j MASQUERADE >/dev/null 2>&1; then
    iptables -t nat -A POSTROUTING -j MASQUERADE
  fi

  if command -v netfilter-persistent >/dev/null 2>&1; then
    netfilter-persistent save || true
  fi
else
  safe_del_link "\$SIT_NAME_KHAREJ"
  safe_del_link "\$L3_NAME_KHAREJ"

  ip tunnel add "\$SIT_NAME_KHAREJ" mode sit remote "\$PUB_IRAN" local "\$PUB_KHAREJ"
  ip -6 addr add "\${V6_KHAREJ}/\${V6_CIDR}" dev "\$SIT_NAME_KHAREJ"
  ip link set "\$SIT_NAME_KHAREJ" mtu "\$MTU_SIT"
  ip link set "\$SIT_NAME_KHAREJ" up

  if [[ "\$TUN_TYPE" == "ipip6" ]]; then
    ip -6 tunnel add "\$L3_NAME_KHAREJ" mode ipip6 remote "\$V6_IRAN" local "\$V6_KHAREJ"
  else
    ip -6 tunnel add "\$L3_NAME_KHAREJ" mode ip6gre remote "\$V6_IRAN" local "\$V6_KHAREJ"
  fi
  ip addr add "\$PRIV4_KHAREJ_CIDR" dev "\$L3_NAME_KHAREJ"
  ip link set "\$L3_NAME_KHAREJ" mtu "\$MTU_L3"
  ip link set "\$L3_NAME_KHAREJ" up
fi
EOF

  chmod +x "$SELF_SCRIPT"

  # systemd unit
  cat > /etc/systemd/system/tunnel6to4.service <<EOF
[Unit]
Description=6to4 + ${TUN_TYPE} tunnel setup
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SELF_SCRIPT
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable tunnel6to4.service
  systemctl restart tunnel6to4.service

  echo "==> Persist enabled via systemd: tunnel6to4.service"
fi

echo "All done."
