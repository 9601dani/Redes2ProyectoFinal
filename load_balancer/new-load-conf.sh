#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

[[ $EUID -ne 0 ]] && { echo "No se ha ejecutado como root"; exit 1; }

RUN_DIR="/run/lb"
mkdir -p "$RUN_DIR"
: > "$RUN_DIR/marks_isp1"
: > "$RUN_DIR/marks_isp2"
: > "$SCRIPTDIR/load-balancer.log"

# =============================
# CONFIGURACIÓN DE INTERFACES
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
# TABLAS DE RUTEO
# =============================
FIRST_TABLE=1; SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true
ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# =============================
# DEFAULT MULTIPATH INICIAL
# =============================
ip route replace default scope global \
  nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight 5 \
  nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 5

# =============================
# NAT Y MARCAS
# =============================
iptables -t nat -C POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE
iptables -t nat -C POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE

iptables -t mangle -F PREROUTING || true
for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done

# =============================
# PARSER DE LB_rules.conf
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
# FUNCIÓN DE ANCHO DE BANDA AVANZADA
# =============================
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  [[ ! -x "$TC_BIN" ]] && { echo "[TC] tc no encontrado"; return; }

  echo "[TC] Reaplicando límites de ancho de banda avanzados..."

  # Limpieza previa
  for dev in "$FIRST_DEV" "$SECOND_DEV" "$LAN_DEV"; do
    "$TC_BIN" qdisc del dev "$dev" root 2>/dev/null || true
  done

  # Crear colas HTB raíz
  "$TC_BIN" qdisc add dev "$FIRST_DEV"  root handle 1: htb default 10 r2q 100
  "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 1: htb default 10 r2q 100
  "$TC_BIN" qdisc add dev "$LAN_DEV"    root handle 1: htb default 10 r2q 100

  # Leer ancho de banda desde bandwidth.conf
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

  echo "[TC] ISP1($FIRST_DEV): UP=${UP1}Kbit DW=${DW1}Kbit | ISP2($SECOND_DEV): UP=${UP2}Kbit DW=${DW2}Kbit"

  # ===============================
  # CONTROL DE SUBIDA (UPLOAD)
  # ===============================
  "$TC_BIN" class add dev "$FIRST_DEV"  parent 1: classid 1:11 htb rate "${UP1}Kbit" ceil "$((UP1 + UP1/10))Kbit"
  "$TC_BIN" class add dev "$SECOND_DEV" parent 1: classid 1:21 htb rate "${UP2}Kbit" ceil "$((UP2 + UP2/10))Kbit"
  "$TC_BIN" qdisc add dev "$FIRST_DEV"  parent 1:11 handle 111: fq_codel
  "$TC_BIN" qdisc add dev "$SECOND_DEV" parent 1:21 handle 121: fq_codel

  # Filtros para subida (paquetes saliendo hacia Internet)
  "$TC_BIN" filter add dev "$FIRST_DEV"  parent 1: protocol ip prio 1 u32 match ip src 10.1.0.0/16 flowid 1:11
  "$TC_BIN" filter add dev "$SECOND_DEV" parent 1: protocol ip prio 1 u32 match ip src 10.1.0.0/16 flowid 1:21

  # ===============================
  # CONTROL DE DESCARGA (DOWNLOAD)
  # ===============================
  "$TC_BIN" class add dev "$LAN_DEV" parent 1: classid 1:101 htb rate "${DW1}Kbit" ceil "$((DW1 + DW1/10))Kbit"
  "$TC_BIN" class add dev "$LAN_DEV" parent 1: classid 1:102 htb rate "${DW2}Kbit" ceil "$((DW2 + DW2/10))Kbit"
  "$TC_BIN" qdisc add dev "$LAN_DEV" parent 1:101 handle 1011: fq_codel
  "$TC_BIN" qdisc add dev "$LAN_DEV" parent 1:102 handle 1021: fq_codel

  # Asociar tráfico de cada ISP a su clase respectiva
  while read -r m; do
    "$TC_BIN" filter add dev "$LAN_DEV" parent 1: protocol ip prio 1 handle "$m" fw flowid 1:101
  done < "$RUN_DIR/marks_isp1" 2>/dev/null || true

  while read -r m; do
    "$TC_BIN" filter add dev "$LAN_DEV" parent 1: protocol ip prio 1 handle "$m" fw flowid 1:102
  done < "$RUN_DIR/marks_isp2" 2>/dev/null || true

  # Filtro general por destino LAN (descargas sin marca → ISP1 por defecto)
  "$TC_BIN" filter add dev "$LAN_DEV" parent 1: protocol ip prio 10 u32 match ip dst 10.1.0.0/16 flowid 1:101

  echo "[TC] Límites aplicados correctamente (upload y download por ISP controlados)"
}

# =============================
# EJECUCIÓN INICIAL Y MONITOREO
# =============================
apply_bandwidth_limits

echo "[WATCH] Monitoreando cambios en bandwidth.conf..."
LAST_HASH=""

while true; do
  CURRENT_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" 2>/dev/null | awk '{print $1}')
  if [[ "$CURRENT_HASH" != "$LAST_HASH" && -n "$CURRENT_HASH" ]]; then
    echo "[WATCH] Cambio detectado en bandwidth.conf, aplicando nuevos límites..."
    apply_bandwidth_limits
    LAST_HASH="$CURRENT_HASH"
  fi
  sleep 5
done