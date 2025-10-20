#!/bin/bash
set -euo pipefail

# ======================================================
# new-load-conf.sh  (selectivo + ifb + routing estricto)
# ======================================================

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

[[ $EUID -ne 0 ]] && { echo "Ejecuta como root"; exit 1; }

RUN_DIR="/run/lb"
mkdir -p "$RUN_DIR"
: > "$RUN_DIR/controlled_ips"
: > "$SCRIPTDIR/load-balancer.log"

# -----------------------------
# 1) Interfaces y sysctl
# -----------------------------
ip addr show dev "$FIRST_DEV"  | grep -q "$FIRST_IP"  || ip addr add "$FIRST_IP"  dev "$FIRST_DEV"
ip addr show dev "$SECOND_DEV" | grep -q "$SECOND_IP" || ip addr add "$SECOND_IP" dev "$SECOND_DEV"
ip addr show dev "$LAN_DEV"    | grep -q "$LAN_IP"    || ip addr add "$LAN_IP"    dev "$LAN_DEV"
ip link set "$FIRST_DEV" up
ip link set "$SECOND_DEV" up
ip link set "$LAN_DEV" up

sysctl -w net.ipv4.ip_forward=1 >/dev/null
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done

# -----------------------------
# 2) Tablas de ruteo dedicadas
# -----------------------------
FIRST_TABLE=1 ; SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true
ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# Evita que el kernel prefiera la tabla principal antes de las marcadas
ip rule del lookup main 2>/dev/null || true
ip rule add from all lookup main suppress_prefixlength 0 priority 32765

# -----------------------------
# 3) NAT por subred
# -----------------------------
iptables -t nat -F POSTROUTING || true
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s 192.168.10.0/24 -j MASQUERADE
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s 192.168.20.0/24 -j MASQUERADE

# -----------------------------
# 4) Política de firewall (selectivo)
# -----------------------------
iptables -P FORWARD ACCEPT
iptables -F FORWARD
iptables -t mangle -F PREROUTING
iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -i "$LAN_DEV" -p icmp -j ACCEPT

# -----------------------------
# 5) Cargar reglas de LB_rules.conf
# -----------------------------
RULES_FILE="$CFG_DIR/LB_rules.conf"

parse_lb_rules() {
  echo "[LB] Cargando LB_rules.conf..."
  iptables -t mangle -F PREROUTING
  : > "$RUN_DIR/controlled_ips"

  # Limpia reglas anteriores
  for p in {60..300}; do ip rule del priority "$p" 2>/dev/null || true; done

  local MARK=60
  local COUNT=0

  while IFS= read -r raw; do
    line="${raw%%#*}"
    line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" ]] && continue

    if [[ "$line" =~ ^([^,[:space:]]+),[[:space:]]*\[([0-9,[:space:]]+)\],[[:space:]]*([A-Za-z]+),[[:space:]]*(ISP[12]|LOCAL|NONE)$ ]]; then
      SRC="${BASH_REMATCH[1]}"
      PORTS="$(echo "${BASH_REMATCH[2]}" | tr -d '[:space:]')"
      PROTO="$(echo "${BASH_REMATCH[3]}" | tr '[:upper:]' '[:lower:]')"
      ISP="$(echo "${BASH_REMATCH[4]}" | tr '[:upper:]' '[:lower:]')"
    else
      echo "[LB] Línea inválida: $line"
      continue
    fi

    case "$ISP" in
      isp1) TABLE=$FIRST_TABLE ;;
      isp2) TABLE=$SECOND_TABLE ;;
      local|none)
        iptables -A FORWARD -s "$SRC" -j DROP
        continue
        ;;
    esac

    echo "$SRC" >> "$RUN_DIR/controlled_ips"

    # Marca el tráfico
    if [[ "$PORTS" == "0" || "$PROTO" == "all" ]]; then
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j MARK --set-mark "$MARK"
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j CONNMARK --save-mark
    else
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" \
        -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" \
        -m multiport --dports "$PORTS" -j CONNMARK --save-mark
    fi

    # Enlace de marca con tabla
    ip rule del fwmark "$MARK" table "$TABLE" 2>/dev/null || true
    ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"

    echo "[LB] $SRC → [$PORTS/$PROTO] → $ISP (mark=$MARK)"
    MARK=$((MARK+1))
    COUNT=$((COUNT+1))
  done < "$RULES_FILE"

  echo "[LB] Total de reglas aplicadas: $COUNT"
  echo "[LB] Tráfico no listado → multipath global (failover)."
}

parse_lb_rules

# -----------------------------
# 6) Límite de ancho de banda (HTB + IFB)
# -----------------------------
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  [[ ! -x "$TC_BIN" ]] && { echo "[TC] tc no encontrado"; return; }

  echo "[TC] Aplicando límites HTB + IFB"

  for dev in "$FIRST_DEV" "$SECOND_DEV" ifb0 ifb1; do
    "$TC_BIN" qdisc del dev "$dev" root 2>/dev/null || true
    "$TC_BIN" qdisc del dev "$dev" ingress 2>/dev/null || true
  done
  modprobe -r ifb 2>/dev/null || true
  modprobe ifb numifbs=2 2>/dev/null || true
  ip link set ifb0 up; ip link set ifb1 up

  local UP1=0 DW1=0 UP2=0 DW2=0
  while IFS=',' read -r ISP UP DW; do
    ISP="$(echo "$ISP" | tr -d '[:space:]')"
    UP="$(echo "$UP" | tr -d '[:space:]')"
    DW="$(echo "$DW" | tr -d '[:space:]')"
    [[ "$ISP" == "ISP1" ]] && { UP1=$UP; DW1=$DW; }
    [[ "$ISP" == "ISP2" ]] && { UP2=$UP; DW2=$DW; }
  done < "$BW_FILE"

  "$TC_BIN" qdisc add dev "$FIRST_DEV" root handle 1: htb default 10
  "$TC_BIN" class add dev "$FIRST_DEV" parent 1: classid 1:10 htb rate "${UP1}Kbit"
  "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 1: htb default 10
  "$TC_BIN" class add dev "$SECOND_DEV" parent 1: classid 1:10 htb rate "${UP2}Kbit"

  "$TC_BIN" qdisc add dev "$FIRST_DEV" handle ffff: ingress
  "$TC_BIN" filter add dev "$FIRST_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb0
  "$TC_BIN" qdisc add dev ifb0 root handle 1: htb default 10
  "$TC_BIN" class add dev ifb0 parent 1: classid 1:10 htb rate "${DW1}Kbit"

  "$TC_BIN" qdisc add dev "$SECOND_DEV" handle ffff: ingress
  "$TC_BIN" filter add dev "$SECOND_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb1
  "$TC_BIN" qdisc add dev ifb1 root handle 1: htb default 10
  "$TC_BIN" class add dev ifb1 parent 1: classid 1:10 htb rate "${DW2}Kbit"

  echo "[TC] ISP1=${UP1}/${DW1} | ISP2=${UP2}/${DW2}"
}

apply_bandwidth_limits

# -----------------------------
# 7) Watchers
# -----------------------------
echo "[WATCH] Monitoreando bandwidth.conf y LB_rules.conf..."
LAST_BW_HASH=""; LAST_RULES_HASH=""

while true; do
  CUR_BW_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" 2>/dev/null | awk '{print $1}')
  if [[ "$CUR_BW_HASH" != "$LAST_BW_HASH" && -n "$CUR_BW_HASH" ]]; then
    echo "[WATCH] Cambio detectado en bandwidth.conf → aplicando tc..."
    apply_bandwidth_limits
    LAST_BW_HASH="$CUR_BW_HASH"
  fi

  CUR_RULES_HASH=$(md5sum "$CFG_DIR/LB_rules.conf" 2>/dev/null | awk '{print $1}')
  if [[ "$CUR_RULES_HASH" != "$LAST_RULES_HASH" && -n "$CUR_RULES_HASH" ]]; then
    echo "[WATCH] Cambio detectado en LB_rules.conf → recargando reglas..."
    parse_lb_rules
    LAST_RULES_HASH="$CUR_RULES_HASH"
  fi

  sleep 5
done