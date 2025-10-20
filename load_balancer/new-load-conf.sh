#!/bin/bash
set -euo pipefail

SOC="load-balancer"
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

[[ $EUID -ne 0 ]] && { echo "No se ha ejecutado como root"; exit 1; }

RUN_DIR="/run/lb"
mkdir -p "$RUN_DIR"
: > "$RUN_DIR/marks_isp1"
: > "$RUN_DIR/marks_isp2"
: > "$RUN_DIR/controlled_ips"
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
# LIMPIEZA INICIAL DE IPTABLES
# =============================
echo "[LB] Limpiando reglas anteriores..."
iptables -t nat -F POSTROUTING || true
iptables -t mangle -F PREROUTING || true
iptables -t mangle -F FORWARD || true
iptables -F FORWARD || true
for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done

# =============================
# NAT POR SUBRED (evita fugas)
# =============================
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s 192.168.10.0/24 -j MASQUERADE
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s 192.168.20.0/24 -j MASQUERADE

# =============================
# FIREWALL SELECTIVO
# =============================
echo "[LB] Configurando modo SELECTIVO (solo IPs definidas son controladas)..."

iptables -P FORWARD ACCEPT
iptables -F FORWARD
iptables -t mangle -F PREROUTING
iptables -t mangle -F FORWARD

iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -i "$LAN_DEV" -p icmp -j ACCEPT

# =============================
# FUNCIÓN: Limpiar conntrack
# =============================
flush_conntrack() {
  if command -v conntrack >/dev/null 2>&1; then
    echo "[LB] Limpiando tabla conntrack..."
    conntrack -F >/dev/null 2>&1 || true
  fi
}

# =============================
# FUNCIÓN: Parsear LB_rules.conf
# =============================
RULES_FILE="$CFG_DIR/LB_rules.conf"

parse_lb_rules() {
  echo "[LB] ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "[LB] Parseando LB_rules.conf..."
  echo "[LB] ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

  flush_conntrack
  for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done
  : > "$RUN_DIR/controlled_ips"

  local MARK_LOCAL=60
  local RULE_COUNT=0
  declare -A IP_SEEN

  while IFS= read -r raw; do
    line="${raw%%#*}"
    line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" ]] && continue

    if [[ "$line" =~ ^([^,[:space:]]+)[[:space:]]*,[[:space:]]*\[([0-9,[:space:]]+)\][[:space:]]*,[[:space:]]*([A-Za-z]+)[[:space:]]*,[[:space:]]*(ISP[12]|LOCAL|NONE)[[:space:]]*$ ]]; then
      SRC="${BASH_REMATCH[1]}"
      PORTS_RAW="${BASH_REMATCH[2]}"
      PROTO="$(echo "${BASH_REMATCH[3]}" | tr '[:upper:]' '[:lower:]')"
      ISP="$(echo "${BASH_REMATCH[4]}" | tr '[:upper:]' '[:lower:]')"
    else
      echo "[LB] Línea inválida: $line"
      continue
    fi

    PORTS="$(echo "$PORTS_RAW" | tr -d '[:space:]')"

    case "$ISP" in
      isp1) TABLE=$FIRST_TABLE; DEV=$FIRST_DEV ;;
      isp2) TABLE=$SECOND_TABLE; DEV=$SECOND_DEV ;;
      local|none)
        echo "[LB] 🚫 $SRC bloqueado completamente (LOCAL)"
        iptables -A FORWARD -s "$SRC" -j DROP
        continue
        ;;
    esac

    if [[ -z "${IP_SEEN[$SRC]:-}" ]]; then
      echo "$SRC" >> "$RUN_DIR/controlled_ips"
      IP_SEEN[$SRC]=1
    fi

    if [[ "$PROTO" == "all" ]]; then
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j MARK --set-mark "$MARK_LOCAL"
      ip rule add fwmark "$MARK_LOCAL" table "$TABLE" priority "$MARK_LOCAL"
      echo "[LB] ✓ $SRC → [ALL] → $ISP ($DEV)"
    else
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK_LOCAL"
      ip rule add fwmark "$MARK_LOCAL" table "$TABLE" priority "$MARK_LOCAL"
      echo "[LB] ✓ $SRC → [$PORTS] $PROTO → $ISP ($DEV)"
    fi

    MARK_LOCAL=$((MARK_LOCAL+1))
    RULE_COUNT=$((RULE_COUNT+1))
  done < "$RULES_FILE"

  echo "[LB] ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "[LB] Total de reglas aplicadas: $RULE_COUNT"
  echo "[LB] IPs controladas: $(sort -u "$RUN_DIR/controlled_ips" | wc -l)"
  echo "[LB] Resto de IPs: Acceso libre (multipath)"
  echo "[LB] ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

parse_lb_rules

# =============================
# CONTROL DE ANCHO DE BANDA (HTB + IFB CON LIMPIEZA)
# =============================
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  [[ ! -x "$TC_BIN" ]] && { echo "[TC] tc no encontrado"; return; }

  echo "[TC] ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
  echo "[TC] Aplicando límites de ancho de banda..."

  # Limpieza total previa (previene 'Exclusivity flag on')
  for dev in "$FIRST_DEV" "$SECOND_DEV" ifb0 ifb1; do
    "$TC_BIN" qdisc del dev "$dev" root 2>/dev/null || true
    "$TC_BIN" qdisc del dev "$dev" ingress 2>/dev/null || true
  done
  for dev in ifb0 ifb1; do
    ip link set "$dev" down 2>/dev/null || true
    ip link delete "$dev" type ifb 2>/dev/null || true
  done
  modprobe -r ifb 2>/dev/null || true
  modprobe ifb numifbs=2 2>/dev/null || true
  sleep 1

  # Crear IFB nuevas
  for i in 0 1; do
    ip link show ifb$i &>/dev/null || ip link add ifb$i type ifb
    ip link set dev ifb$i up
  done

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

  # Subida
  if [[ $UP1 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$FIRST_DEV" root handle 1: htb default 10
    "$TC_BIN" class add dev "$FIRST_DEV" parent 1: classid 1:10 htb rate "${UP1}Kbit" ceil "${UP1}Kbit"
  fi
  if [[ $UP2 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 1: htb default 10
    "$TC_BIN" class add dev "$SECOND_DEV" parent 1: classid 1:10 htb rate "${UP2}Kbit" ceil "${UP2}Kbit"
  fi

  # Descarga con IFB
  if [[ $DW1 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$FIRST_DEV" handle ffff: ingress
    "$TC_BIN" filter add dev "$FIRST_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb0
    "$TC_BIN" qdisc add dev ifb0 root handle 1: htb default 10
    "$TC_BIN" class add dev ifb0 parent 1: classid 1:10 htb rate "${DW1}Kbit" ceil "${DW1}Kbit"
  fi
  if [[ $DW2 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$SECOND_DEV" handle ffff: ingress
    "$TC_BIN" filter add dev "$SECOND_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb1
    "$TC_BIN" qdisc add dev ifb1 root handle 1: htb default 10
    "$TC_BIN" class add dev ifb1 parent 1: classid 1:10 htb rate "${DW2}Kbit" ceil "${DW2}Kbit"
  fi

  echo "[TC] Configuración de IFB aplicada correctamente."
  echo "[TC] ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
}

apply_bandwidth_limits

# =============================
# WATCHERS
# =============================
echo "[WATCH] Monitoreando cambios en archivos de configuración..."
LAST_BW_HASH=""; LAST_RULES_HASH=""

while true; do
  CUR_BW_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" 2>/dev/null | awk '{print $1}')
  if [[ "$CUR_BW_HASH" != "$LAST_BW_HASH" && -n "$CUR_BW_HASH" ]]; then
    echo "[WATCH] Cambio detectado en bandwidth.conf - Reaplicando límites..."
    apply_bandwidth_limits
    LAST_BW_HASH="$CUR_BW_HASH"
  fi

  CUR_RULES_HASH=$(md5sum "$CFG_DIR/LB_rules.conf" 2>/dev/null | awk '{print $1}')
  if [[ "$CUR_RULES_HASH" != "$LAST_RULES_HASH" && -n "$CUR_RULES_HASH" ]]; then
    echo "[WATCH] Cambio detectado en LB_rules.conf - Recargando reglas..."
    parse_lb_rules
    LAST_RULES_HASH="$CUR_RULES_HASH"
  fi

  sleep 5
done