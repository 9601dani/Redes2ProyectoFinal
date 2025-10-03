#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

# ── root
[[ $EUID -ne 0 ]] && { echo "Ejecutar como root"; exit 1; }

# ── estado/archivos de runtime
RUN_DIR="/run/lb"
mkdir -p "$RUN_DIR"
: > "$RUN_DIR/marks_isp1"
: > "$RUN_DIR/marks_isp2"

# ── IPs (no persistente; lo persistente es /etc/network/interfaces)
ip addr show dev "$FIRST_DEV"  | grep -q "${FIRST_IP}"  || ip addr add "${FIRST_IP}"  dev "$FIRST_DEV"
ip addr show dev "$SECOND_DEV" | grep -q "${SECOND_IP}" || ip addr add "${SECOND_IP}" dev "$SECOND_DEV"
ip addr show dev "$LAN_DEV"    | grep -q "${LAN_IP}"    || ip addr add "${LAN_IP}"    dev "$LAN_DEV"
ip link set "$FIRST_DEV"  up
ip link set "$SECOND_DEV" up
ip link set "$LAN_DEV"    up

# ── Forwarding y rp_filter
sysctl -w net.ipv4.ip_forward=1 >/dev/null
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done

# ── Tablas de ruteo
FIRST_TABLE=1
SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true

ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# ── Default multipath (pesos temporales; el daemon los ajusta)
ip route replace default scope global \
  nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight 5 \
  nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 5

# ── NAT (enmascarar subred interna por ambas salidas)
iptables -t nat -C POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE
iptables -t nat -C POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE

# ── Limpieza mangle y reglas previas
iptables -t mangle -F PREROUTING || true
for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done

# ── Restaurar marcas de conexiones (persistencia)
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -j CONNMARK --restore-mark

# ── Parseo de LB_rules.conf (formato con corchetes)
RULES_FILE="$CFG_DIR/LB_rules.conf"
MARK=60

while IFS= read -r raw; do
  line="${raw%%#*}"; line="$(echo -n "$line" | xargs)"; [[ -z "$line" ]] && continue

  # Campos separados por comas, pero el puerto puede venir como [80,443] o [22]
  SRC="$(echo "$line"   | awk -F',' '{print $1}' | xargs)"
  PORTS="$(echo "$line" | awk -F',' '{print $2}' | tr -d '[] ' | xargs)"
  PROTO="$(echo "$line" | awk -F',' '{print $3}' | xargs | tr '[:upper:]' '[:lower:]')"
  ISP="$(echo "$line"   | awk -F',' '{print $4}' | xargs)"

  case "$ISP" in
    ISP1) TABLE=$FIRST_TABLE;  echo "$MARK" >> "$RUN_DIR/marks_isp1" ;;
    ISP2) TABLE=$SECOND_TABLE; echo "$MARK" >> "$RUN_DIR/marks_isp2" ;;
    *) echo "ISP inválido en LB_rules.conf: $ISP"; exit 1 ;;
  esac

  # Regla de marcado
  if [[ -z "$PORTS" ]]; then
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -j MARK --set-mark "$MARK"
  elif [[ "$PORTS" == *,* ]]; then
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
  else
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" --dport "$PORTS" -j MARK --set-mark "$MARK"
  fi

  # Guardar mark en la conexión y su ip rule (por defecto hacia su tabla)
  iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -m mark --mark "$MARK" -j CONNMARK --save-mark
  ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"

  echo "LB rule: $SRC ports[$PORTS] proto[$PROTO] -> $ISP (mark=$MARK)"
  MARK=$((MARK+1))
done < "$RULES_FILE"

# ── Reglas por defecto (HTTP/HTTPS a ISP1; resto ISP2)
# HTTP/HTTPS
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -p tcp -m multiport --dports 80,443 -j MARK --set-mark 220
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -m mark --mark 220 -j CONNMARK --save-mark
ip rule add fwmark 220 table $FIRST_TABLE priority 220
echo 220 >> "$RUN_DIR/marks_isp1"

# Resto
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -j MARK --set-mark 221
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -m mark --mark 221 -j CONNMARK --save-mark
ip rule add fwmark 221 table $SECOND_TABLE priority 221
echo 221 >> "$RUN_DIR/marks_isp2"

echo "new-load-conf: OK (LAN=$LAN_DEV, ISP1=$FIRST_DEV, ISP2=$SECOND_DEV)"