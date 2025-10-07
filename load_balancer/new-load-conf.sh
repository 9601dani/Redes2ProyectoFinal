#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

[[ $EUID -ne 0 ]] && { echo "❌ Ejecuta como root"; exit 1; }

RUN_DIR="/run/lb"
mkdir -p "$RUN_DIR"
: > "$RUN_DIR/marks_isp1"
: > "$RUN_DIR/marks_isp2"
: > "$SCRIPTDIR/load-balancer.log"

# =============================
# 🧱 CONFIGURACIÓN DE INTERFACES
# =============================
ip addr show dev "$FIRST_DEV"  | grep -q "${FIRST_IP}"  || ip addr add "${FIRST_IP}"  dev "$FIRST_DEV"
ip addr show dev "$SECOND_DEV" | grep -q "${SECOND_IP}" || ip addr add "${SECOND_IP}" dev "$SECOND_DEV"
ip addr show dev "$LAN_DEV"    | grep -q "${LAN_IP}"    || ip addr add "${LAN_IP}"    dev "$LAN_DEV"
ip link set "$FIRST_DEV"  up
ip link set "$SECOND_DEV" up
ip link set "$LAN_DEV"    up

# Evitar que el kernel "bypassee" las colas de tc
for dev in "$FIRST_DEV" "$SECOND_DEV" "$LAN_DEV"; do
  ethtool -K "$dev" gro off gso off tso off 2>/dev/null || true
done

sysctl -w net.ipv4.ip_forward=1 >/dev/null
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done

# =============================
# 📦 TABLAS DE RUTEO
# =============================
FIRST_TABLE=1; SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true
ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# =============================
# 🌐 DEFAULT MULTIPATH INICIAL
# =============================
ip route replace default scope global \
  nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight 5 \
  nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 5

# =============================
# 🔥 NAT Y MARCAS
# =============================
iptables -t nat -C POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE
iptables -t nat -C POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE

iptables -t mangle -F PREROUTING || true
for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done

# =============================
# ⚙️ PARSER DE LB_rules.conf (genera marks)
# =============================
RULES_FILE="$CFG_DIR/LB_rules.conf"
MARK=60
while IFS= read -r raw; do
  line="${raw%%#*}"; line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -z "$line" ]] && continue
  if [[ "$line" =~ ^([^,[:space:]]+)[[:space:]]*,[[:space:]]*\[([0-9,[:space:]]+)\][[:space:]]*,[[:space:]]*([A-Za-z]+)[[:space:]]*,[[:space:]]*(ISP[12])[[:space:]]*$ ]]; then
    SRC="${BASH_REMATCH[1]}"; PORTS_RAW="${BASH_REMATCH[2]}"; PROTO="$(echo "${BASH_REMATCH[3]}" | tr '[:upper:]' '[:lower:]')"; ISP="${BASH_REMATCH[4]}"
  else
    echo "Línea inválida: $line"; exit 1
  fi
  PORTS="$(echo "$PORTS_RAW" | tr -d '[:space:]')"
  case "$ISP" in
    ISP1) TABLE=$FIRST_TABLE;  echo "$MARK" >> "$RUN_DIR/marks_isp1" ;;
    ISP2) TABLE=$SECOND_TABLE; echo "$MARK" >> "$RUN_DIR/marks_isp2" ;;
  esac

  if [[ "$PROTO" == "all" ]]; then
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j MARK --set-mark "$MARK"
  else
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
  fi

  ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"
  echo "LB rule: $SRC ports[$PORTS] proto[$PROTO] -> $ISP (mark=$MARK)"
  MARK=$((MARK+1))
done < "$RULES_FILE"

# =============================
# 🚦 FUNCIÓN DE ANCHO DE BANDA (UP/DW con IFB y fwmarks)
# =============================
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  [[ ! -x "$TC_BIN" ]] && { echo "[TC] ❌ tc no encontrado"; return; }

  echo "[TC] 🔁 Aplicando límites de ancho de banda…"

  # 1) Limpieza previa total
  for dev in "$FIRST_DEV" "$SECOND_DEV" "$LAN_DEV"; do
    "$TC_BIN" qdisc del dev "$dev" root 2>/dev/null || true
    "$TC_BIN" qdisc del dev "$dev" ingress 2>/dev/null || true
  done
  modprobe ifb numifbs=2 2>/dev/null || true
  ip link set ifb0 down 2>/dev/null || true
  ip link set ifb1 down 2>/dev/null || true
  ip link set ifb0 up   2>/dev/null || true
  ip link set ifb1 up   2>/dev/null || true
  "$TC_BIN" qdisc del dev ifb0 root 2>/dev/null || true
  "$TC_BIN" qdisc del dev ifb1 root 2>/dev/null || true

  # 2) Leer BW (kbit)
  local UP1=0 DW1=0 UP2=0 DW2=0
  while IFS=',' read -r ISP UP DW; do
    ISP="$(echo "$ISP" | tr -d '[:space:]')"
    UP="$(echo "$UP" | tr -d '[:space:]')"
    DW="$(echo "$DW" | tr -d '[:space:]')"
    [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue
    case "$ISP" in
      ISP1) UP1=$UP; DW1=$DW ;;
      ISP2) UP2=$UP; DW2=$DW ;;
    esac
  done < "$BW_FILE"
  echo "[TC] ISP1($FIRST_DEV): UP=${UP1}kbit  DW=${DW1}kbit | ISP2($SECOND_DEV): UP=${UP2}kbit  DW=${DW2}kbit"

  # Parámetros HTB saludables
  local CEIL1_UP=$(( UP1 + UP1/10 ))
  local CEIL2_UP=$(( UP2 + UP2/10 ))
  local CEIL1_DW=$(( DW1 + DW1/10 ))
  local CEIL2_DW=$(( DW2 + DW2/10 ))
  local BURST="32k"           # Puedes subir a 64k si tu CPU lo permite
  local QUANTUM="1514"        # ~MTU para enlaces Ethernet comunes

  # 3) UPLOAD (egress) en cada WAN — HTB + fq_codel
  "$TC_BIN" qdisc add dev "$FIRST_DEV"  root handle 1: htb default 10
  "$TC_BIN" class add dev "$FIRST_DEV"  parent 1: classid 1:10 htb rate "${UP1}kbit" ceil "${CEIL1_UP}kbit" burst $BURST quantum $QUANTUM
  "$TC_BIN" qdisc add dev "$FIRST_DEV"  parent 1:10 handle 110: fq_codel

  "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 2: htb default 20
  "$TC_BIN" class add dev "$SECOND_DEV" parent 2: classid 2:20 htb rate "${UP2}kbit" ceil "${CEIL2_UP}kbit" burst $BURST quantum $QUANTUM
  "$TC_BIN" qdisc add dev "$SECOND_DEV" parent 2:20 handle 220: fq_codel

  # 3.1) Enlazar fwmarks -> clases (integración real con tus marcas)
  if [[ -s "$RUN_DIR/marks_isp1" ]]; then
    while read -r mark; do
      [[ -n "$mark" ]] && "$TC_BIN" filter add dev "$FIRST_DEV"  parent 1: protocol ip prio 10 handle "$mark" fw flowid 1:10
    done < "$RUN_DIR/marks_isp1"
  fi
  if [[ -s "$RUN_DIR/marks_isp2" ]]; then
    while read -r mark; do
      [[ -n "$mark" ]] && "$TC_BIN" filter add dev "$SECOND_DEV" parent 2: protocol ip prio 10 handle "$mark" fw flowid 2:20
    done < "$RUN_DIR/marks_isp2"
  fi

  # 4) DOWNLOAD (ingress) — redirigir a IFB y moldear ahí por ISP
  "$TC_BIN" qdisc add dev "$FIRST_DEV"  handle ffff: ingress
  "$TC_BIN" filter add dev "$FIRST_DEV"  parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev ifb0

  "$TC_BIN" qdisc add dev "$SECOND_DEV" handle ffff: ingress
  "$TC_BIN" filter add dev "$SECOND_DEV" parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev ifb1

  "$TC_BIN" qdisc add dev ifb0 root handle 1: htb default 10
  "$TC_BIN" class add dev ifb0 parent 1: classid 1:10 htb rate "${DW1}kbit" ceil "${CEIL1_DW}kbit" burst $BURST quantum $QUANTUM
  "$TC_BIN" qdisc add dev ifb0 parent 1:10 handle 310: fq_codel

  "$TC_BIN" qdisc add dev ifb1 root handle 2: htb default 20
  "$TC_BIN" class add dev ifb1 parent 2: classid 2:20 htb rate "${DW2}kbit" ceil "${CEIL2_DW}kbit" burst $BURST quantum $QUANTUM
  "$TC_BIN" qdisc add dev ifb1 parent 2:20 handle 320: fq_codel

  echo "[TC] ✅ UP/DW aplicados: HTB+fq_codel (fwmarks en upload; IFB en download por ISP)"
}

apply_bandwidth_limits

# =============================
# ⏱️ MONITOREO
# =============================
echo "[WATCH] Monitoreando cambios en bandwidth.conf..."
LAST_HASH=""
while true; do
  CURRENT_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" 2>/dev/null | awk '{print $1}')
  if [[ "$CURRENT_HASH" != "$LAST_HASH" && -n "$CURRENT_HASH" ]]; then
    echo "[WATCH] 🔁 Cambio detectado en bandwidth.conf, aplicando nuevos límites..."
    apply_bandwidth_limits
    LAST_HASH="$CURRENT_HASH"
  fi
  sleep 5
done