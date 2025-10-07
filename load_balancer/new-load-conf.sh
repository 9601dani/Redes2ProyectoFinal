#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

[[ $EUID -ne 0 ]] && { echo "Ejecuta como root"; exit 1; }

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
# ⚙️ PARSER DE LB_rules.conf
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
    if [[ -n "$PORTS" ]]; then
      if [[ "$PORTS" == *,* ]]; then
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p tcp -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p udp -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
      else
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p tcp --dport "$PORTS" -j MARK --set-mark "$MARK"
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p udp --dport "$PORTS" -j MARK --set-mark "$MARK"
      fi
    else
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j MARK --set-mark "$MARK"
    fi
  else
    if [[ -z "$PORTS" ]]; then
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -j MARK --set-mark "$MARK"
    elif [[ "$PORTS" == *,* ]]; then
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
    else
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" --dport "$PORTS" -j MARK --set-mark "$MARK"
    fi
  fi

  ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"
  echo "LB rule: $SRC ports[$PORTS] proto[$PROTO] -> $ISP (mark=$MARK)"
  MARK=$((MARK+1))
done < "$RULES_FILE"

# =============================
# 🚦 FUNCIÓN DE ANCHO DE BANDA (sin duplicar clases en LAN)
# =============================
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"

  [[ ! -x "$TC_BIN" ]] && { echo "[TC] ❌ tc no encontrado"; return; }

  echo "[TC] Reaplicando límites de ancho de banda..."

  # Limpieza total (qdisc, clases y filtros) para evitar “File exists”
  for dev in "$FIRST_DEV" "$SECOND_DEV" "$LAN_DEV"; do
    "$TC_BIN" qdisc del dev "$dev" root 2>/dev/null || true
    "$TC_BIN" filter del dev "$dev" parent 1: 2>/dev/null || true
  done

  # Volver a crear qdisc base
  "$TC_BIN" qdisc add dev "$FIRST_DEV"  root handle 1: htb default 10
  "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 1: htb default 10
  "$TC_BIN" qdisc add dev "$LAN_DEV"    root handle 1: htb default 10
  sleep 1

  # Leer BW y preparar clases
  local UP1=0 DW1=0 UP2=0 DW2=0
  if [[ -f "$BW_FILE" ]]; then
    while IFS=',' read -r ISP UP DW; do
      ISP="$(echo "$ISP" | tr -d '[:space:]')"
      UP="$(echo "$UP" | tr -d '[:space:]')"
      DW="$(echo "$DW" | tr -d '[:space:]')"
      [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue
      case "$ISP" in
        ISP1) UP1="$UP"; DW1="$DW" ;;
        ISP2) UP2="$UP"; DW2="$DW" ;;
      esac
    done < "$BW_FILE"
  fi

  echo "[TC] ISP1($FIRST_DEV): UP=${UP1}Kbit DW=${DW1}Kbit | ISP2($SECOND_DEV): UP=${UP2}Kbit DW=${DW2}Kbit"

  # ⬆️ Subida por ISP (clases por interfaz WAN)
  "$TC_BIN" class add dev "$FIRST_DEV"  parent 1: classid 1:11 htb rate "${UP1}Kbit" ceil "${UP1}Kbit"
  "$TC_BIN" class add dev "$SECOND_DEV" parent 1: classid 1:21 htb rate "${UP2}Kbit" ceil "${UP2}Kbit"

  # Filtros de subida: tráfico que SALE a Internet (src = SUBRED_I)
  "$TC_BIN" filter add dev "$FIRST_DEV"  protocol ip parent 1: prio 1 u32 match ip src "$SUBRED_I" flowid 1:11
  "$TC_BIN" filter add dev "$SECOND_DEV" protocol ip parent 1: prio 1 u32 match ip src "$SUBRED_I" flowid 1:21

  # ⬇️ Descarga total sobre LAN (UNA sola clase con DW total para no duplicar)
  local DW_TOTAL=$(( DW1 + DW2 ))
  [[ $DW_TOTAL -lt 1 ]] && DW_TOTAL=1
  "$TC_BIN" class add dev "$LAN_DEV" parent 1: classid 1:101 htb rate "${DW_TOTAL}Kbit" ceil "${DW_TOTAL}Kbit"
  "$TC_BIN" filter add dev "$LAN_DEV" protocol ip parent 1: prio 1 u32 match ip dst "$SUBRED_I" flowid 1:101

  echo "[TC] ✅ Límites aplicados: UP1=${UP1}Kbit, UP2=${UP2}Kbit, DW_total=${DW_TOTAL}Kbit"
}

apply_bandwidth_limits

# =============================
# ⏱️ MONITOREO DE CAMBIOS DE ARCHIVO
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