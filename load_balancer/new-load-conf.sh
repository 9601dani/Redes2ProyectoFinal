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
# CONTROL DE ANCHO DE BANDA
# =============================
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  [[ ! -x "$TC_BIN" ]] && { echo "[TC] tc no encontrado"; return; }

  echo "[TC] Aplicando límites de ancho de banda..."

  # 1️⃣ Limpiar configuraciones anteriores
  "$TC_BIN" qdisc del dev "$FIRST_DEV" root 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$SECOND_DEV" root 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$FIRST_DEV" ingress 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$SECOND_DEV" ingress 2>/dev/null || true

  # 2️⃣ Cargar y crear interfaces IFB
  echo "[TC] Configurando interfaces IFB para control de descarga..."
  
  # Cargar el módulo IFB
  if ! lsmod | grep -q "^ifb"; then
    modprobe ifb numifbs=2 2>/dev/null || true
    sleep 1
  fi
  
  local USE_IFB=0
  
  # Verificar y crear ifb0
  if ! ip link show ifb0 &>/dev/null; then
    echo "[TC] Creando interfaz ifb0..."
    ip link add ifb0 type ifb 2>/dev/null || true
  fi
  
  # Verificar y crear ifb1
  if ! ip link show ifb1 &>/dev/null; then
    echo "[TC] Creando interfaz ifb1..."
    ip link add ifb1 type ifb 2>/dev/null || true
  fi
  
  # Verificar que ambas existen
  if ip link show ifb0 &>/dev/null && ip link show ifb1 &>/dev/null; then
    USE_IFB=1
    echo "[TC] ✓ Interfaces IFB creadas correctamente"
    
    # Limpiar configuraciones anteriores
    ip link set dev ifb0 down 2>/dev/null || true
    ip link set dev ifb1 down 2>/dev/null || true
    "$TC_BIN" qdisc del dev ifb0 root 2>/dev/null || true
    "$TC_BIN" qdisc del dev ifb1 root 2>/dev/null || true
    "$TC_BIN" qdisc del dev ifb0 ingress 2>/dev/null || true
    "$TC_BIN" qdisc del dev ifb1 ingress 2>/dev/null || true
  else
    echo "[TC] ⚠ No se pudieron crear interfaces IFB, usando método alternativo"
    USE_IFB=0
  fi

  # 3️⃣ Leer configuración de bandwidth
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

  echo "[TC] ISP1: UP=${UP1}Kbit DW=${DW1}Kbit | ISP2: UP=${UP2}Kbit DW=${DW2}Kbit"

  # 4️⃣ LÍMITES DE SUBIDA (UPLOAD) - Egress en interfaces WAN
  if [[ $UP1 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$FIRST_DEV" root handle 1: htb default 10
    "$TC_BIN" class add dev "$FIRST_DEV" parent 1: classid 1:10 htb rate "${UP1}Kbit" ceil "${UP1}Kbit"
    "$TC_BIN" qdisc add dev "$FIRST_DEV" parent 1:10 handle 10: sfq perturb 10
    echo "[TC] ✓ Límite de SUBIDA en $FIRST_DEV: ${UP1}Kbit"
  fi

  if [[ $UP2 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 1: htb default 10
    "$TC_BIN" class add dev "$SECOND_DEV" parent 1: classid 1:10 htb rate "${UP2}Kbit" ceil "${UP2}Kbit"
    "$TC_BIN" qdisc add dev "$SECOND_DEV" parent 1:10 handle 10: sfq perturb 10
    echo "[TC] ✓ Límite de SUBIDA en $SECOND_DEV: ${UP2}Kbit"
  fi

  # 5️⃣ LÍMITES DE DESCARGA
  if [[ $USE_IFB -eq 1 ]]; then
    # MÉTODO IFB: Más preciso y recomendado
    if [[ $DW1 -gt 0 ]]; then
      ip link set dev ifb0 up
      "$TC_BIN" qdisc add dev "$FIRST_DEV" handle ffff: ingress
      "$TC_BIN" filter add dev "$FIRST_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb0
      "$TC_BIN" qdisc add dev ifb0 root handle 1: htb default 10
      "$TC_BIN" class add dev ifb0 parent 1: classid 1:10 htb rate "${DW1}Kbit" ceil "${DW1}Kbit"
      "$TC_BIN" qdisc add dev ifb0 parent 1:10 handle 10: sfq perturb 10
      echo "[TC] ✓ Límite de DESCARGA en $FIRST_DEV (via ifb0): ${DW1}Kbit"
    fi

    if [[ $DW2 -gt 0 ]]; then
      ip link set dev ifb1 up
      "$TC_BIN" qdisc add dev "$SECOND_DEV" handle ffff: ingress
      "$TC_BIN" filter add dev "$SECOND_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb1
      "$TC_BIN" qdisc add dev ifb1 root handle 1: htb default 10
      "$TC_BIN" class add dev ifb1 parent 1: classid 1:10 htb rate "${DW2}Kbit" ceil "${DW2}Kbit"
      "$TC_BIN" qdisc add dev ifb1 parent 1:10 handle 10: sfq perturb 10
      echo "[TC] ✓ Límite de DESCARGA en $SECOND_DEV (via ifb1): ${DW2}Kbit"
    fi
  else
    # MÉTODO ALTERNATIVO: Usar police en ingress (menos preciso pero funcional)
    if [[ $DW1 -gt 0 ]]; then
      local RATE1="${DW1}kbit"
      local BURST1=$((DW1 * 10))  # burst = 10x rate
      "$TC_BIN" qdisc add dev "$FIRST_DEV" handle ffff: ingress
      "$TC_BIN" filter add dev "$FIRST_DEV" parent ffff: protocol ip prio 50 u32 match ip src 0.0.0.0/0 police rate "$RATE1" burst "${BURST1}k" drop flowid :1
      echo "[TC] ✓ Límite de DESCARGA en $FIRST_DEV (police): ${DW1}Kbit"
    fi

    if [[ $DW2 -gt 0 ]]; then
      local RATE2="${DW2}kbit"
      local BURST2=$((DW2 * 10))
      "$TC_BIN" qdisc add dev "$SECOND_DEV" handle ffff: ingress
      "$TC_BIN" filter add dev "$SECOND_DEV" parent ffff: protocol ip prio 50 u32 match ip src 0.0.0.0/0 police rate "$RATE2" burst "${BURST2}k" drop flowid :1
      echo "[TC] ✓ Límite de DESCARGA en $SECOND_DEV (police): ${DW2}Kbit"
    fi
  fi

  echo "[TC] Configuración aplicada correctamente."
}

apply_bandwidth_limits

# =============================
# MONITOREO DE CAMBIOS
# =============================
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