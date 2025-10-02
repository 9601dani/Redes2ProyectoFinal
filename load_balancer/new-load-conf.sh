#!/bin/bash
set -euo pipefail
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTDIR/config/vars.conf"

# Root
[[ $EUID -ne 0 ]] && { echo "Ejecutar como root"; exit 1; }

# ── Autodetectar nombres de interfaz si están vacíos
autodev() { ip -o addr show | awk -v P="$1" '$0~P{print $2; exit}'; }
[[ -z "${FIRST_DEV}"  ]] && FIRST_DEV="$(autodev "$FIRST_IP")"
[[ -z "${SECOND_DEV}" ]] && SECOND_DEV="$(autodev "$SECOND_IP")"
[[ -z "${LAN_DEV}"    ]] && LAN_DEV="$(autodev "$LAN_IP")"

# ── Configurar IPs (temporal, persiste en /etc/network/interfaces)
ip addr show dev "$FIRST_DEV"  | grep -q "${FIRST_IP}"  || ip addr add "${FIRST_IP}"  dev "$FIRST_DEV"
ip addr show dev "$SECOND_DEV" | grep -q "${SECOND_IP}" || ip addr add "${SECOND_IP}" dev "$SECOND_DEV"
ip addr show dev "$LAN_DEV"    | grep -q "${LAN_IP}"    || ip addr add "${LAN_IP}"    dev "$LAN_DEV"
ip link set "$FIRST_DEV"  up
ip link set "$SECOND_DEV" up
ip link set "$LAN_DEV"    up

# ── Forwarding y RPF
sysctl -w net.ipv4.ip_forward=1
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done
sysctl -w net.ipv4.conf.all.rp_filter=0
sysctl -w net.ipv4.conf.default.rp_filter=0

# ── Tablas de ruteo
FIRST_TABLE=1
SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true

ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# ── Default ECMP
ip route replace default scope global \
  nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight 5 \
  nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 5

# ── NAT
for OUT in "$FIRST_DEV" "$SECOND_DEV"; do
  iptables -t nat -C POSTROUTING -o "$OUT" -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -o "$OUT" -s "$SUBRED_I" -j MASQUERADE
done

# ── Marcado (mangle)
iptables -t mangle -F PREROUTING
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -j CONNMARK --restore-mark
for p in {50..250}; do ip rule del priority "$p" 2>/dev/null || true; done

RULES_FILE="$SCRIPTDIR/config/LB_rules.conf"
MARK=60

while IFS= read -r raw; do
  line="${raw%%#*}"; line="$(echo -n "$line" | xargs)"
  [[ -z "$line" ]] && continue

  # ── Parseo robusto que acepta corchetes y espacios
  if [[ "$line" =~ ^([^,]+),[[:space:]]*\[?([0-9,[:space:]]+)\]?[[:space:]]*,[[:space:]]*([^,]+)[[:space:]]*,[[:space:]]*([^,]+)[[:space:]]*$ ]]; then
    SRC="$(echo "${BASH_REMATCH[1]}" | xargs)"
    PORTS="$(echo "${BASH_REMATCH[2]}" | tr -d '[:space:]')"   # limpia espacios → "443,80" o "22"
    PROTO="$(echo "${BASH_REMATCH[3]}" | xargs | tr '[:upper:]' '[:lower:]')"
    ISP="$(echo "${BASH_REMATCH[4]}" | xargs)"
  else
    echo "Formato inválido en LB_rules.conf: $line"; exit 1
  fi

  case "$ISP" in
    ISP1) TABLE=$FIRST_TABLE ;;
    ISP2) TABLE=$SECOND_TABLE ;;
    *) echo "ISP inválido en LB_rules.conf: $ISP"; exit 1 ;;
  esac

  # ── Aplicar iptables según puertos
  if [[ -z "$PORTS" ]]; then
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -j MARK --set-mark "$MARK"
  elif [[ "$PORTS" == *,* ]]; then
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
  else
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" --dport "$PORTS" -j MARK --set-mark "$MARK"
  fi

  iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -m mark --mark "$MARK" -j CONNMARK --save-mark
  ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"

  echo "LB rule: $SRC ports[$PORTS] proto[$PROTO] -> $ISP (fwmark $MARK -> table $TABLE)"
  MARK=$((MARK + 1))
done < "$RULES_FILE"

# ── Reglas por defecto (fallback)
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -p tcp -m multiport --dports 80,443 -j MARK --set-mark 220
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -m mark --mark 220 -j CONNMARK --save-mark
ip rule add fwmark 220 table $FIRST_TABLE priority 220

iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -j MARK --set-mark 221
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -m mark --mark 221 -j CONNMARK --save-mark
ip rule add fwmark 221 table $SECOND_TABLE priority 221

echo "new-load-conf: OK (LAN=$LAN_DEV, ISP1=$FIRST_DEV, ISP2=$SECOND_DEV)"