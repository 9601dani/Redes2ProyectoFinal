#!/bin/bash
set -euo pipefail
# ======================================================
# new-load-conf.sh  (selectivo + NAT persistente + IFB + tráfico libre)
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
for IFACE in "$FIRST_DEV" "$SECOND_DEV" "$LAN_DEV"; do
  ip link set "$IFACE" up 2>/dev/null || true
done

ip addr show dev "$FIRST_DEV"  | grep -q "$FIRST_IP"  || ip addr add "$FIRST_IP"  dev "$FIRST_DEV"
ip addr show dev "$SECOND_DEV" | grep -q "$SECOND_IP" || ip addr add "$SECOND_IP" dev "$SECOND_DEV"
ip addr show dev "$LAN_DEV"    | grep -q "$LAN_IP"    || ip addr add "$LAN_IP"    dev "$LAN_DEV"

sysctl -w net.ipv4.ip_forward=1 >/dev/null
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done

# -----------------------------
# 2) Tablas de ruteo
# -----------------------------
FIRST_TABLE=1 ; SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true
ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# -----------------------------
# 3) NAT persistente por subred
# -----------------------------
iptables -t nat -D POSTROUTING -o "$FIRST_DEV"  -s 192.168.10.0/24 -j MASQUERADE 2>/dev/null || true
iptables -t nat -D POSTROUTING -o "$SECOND_DEV" -s 192.168.20.0/24 -j MASQUERADE 2>/dev/null || true

iptables -t nat -C POSTROUTING -o "$FIRST_DEV"  -s 192.168.10.0/24 -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s 192.168.10.0/24 -j MASQUERADE

iptables -t nat -C POSTROUTING -o "$SECOND_DEV" -s 192.168.20.0/24 -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s 192.168.20.0/24 -j MASQUERADE

echo "[LB] NAT persistente configurado (subred→ISP)."

# -----------------------------
# 4) Firewall base y conntrack
# -----------------------------
iptables -P FORWARD ACCEPT
iptables -F FORWARD
iptables -t mangle -F PREROUTING
iptables -t mangle -F OUTPUT
iptables -t mangle -F POSTROUTING

# Aceptar tráfico ya establecido
iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -i "$LAN_DEV" -p icmp -j ACCEPT

# -----------------------------
# 5) Cargar reglas LB_rules.conf
# -----------------------------
RULES_FILE="$CFG_DIR/LB_rules.conf"

parse_lb_rules() {
  echo "[LB] Cargando LB_rules.conf (selectivo)"
  iptables -t mangle -F PREROUTING
  iptables -t mangle -F POSTROUTING
  : > "$RUN_DIR/controlled_ips"

  # Restaurar marcas para respuestas de conexiones activas
  iptables -t mangle -A PREROUTING -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark
  iptables -t mangle -A OUTPUT -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark

  # Eliminar solo reglas fwmark personalizadas (mantener default multipath)
  for p in {60..300}; do ip rule del priority "$p" 2>/dev/null || true; done

  local MARK=60
  local COUNT=0

  while IFS= read -r raw; do
    line="${raw%%#*}"
    line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" ]] && continue

    # Formato: IP, [puertos], PROTO, ISPx
    if [[ "$line" =~ ^([^,[:space:]]+)[[:space:]]*,[[:space:]]*\[([0-9,[:space:]]+)\][[:space:]]*,[[:space:]]*([A-Za-z]+)[[:space:]]*,[[:space:]]*(ISP[12])[[:space:]]*$ ]]; then
      SRC="${BASH_REMATCH[1]}"
      PORTS_RAW="${BASH_REMATCH[2]}"
      PROTO="$(echo "${BASH_REMATCH[3]}" | tr '[:upper:]' '[:lower:]')"
      ISP="${BASH_REMATCH[4]}"
    else
      echo "[LB] Línea inválida: $line"
      continue
    fi

    PORTS="$(echo "$PORTS_RAW" | tr -d '[:space:]')"
    [[ "$ISP" == "ISP1" ]] && TABLE=$FIRST_TABLE
    [[ "$ISP" == "ISP2" ]] && TABLE=$SECOND_TABLE

    echo "$SRC" >> "$RUN_DIR/controlled_ips"

    # Marcar paquetes que coincidan con IP y puertos
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"

    # Guardar marca para persistencia en conntrack
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j CONNMARK --save-mark

    # Sincronizar marca en ambos sentidos del flujo
    iptables -t mangle -A POSTROUTING -m mark --mark "$MARK" -j CONNMARK --save-mark

    # Regla de ruteo asociada
    ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"

    echo "[LB] $SRC → [$PORTS/$PROTO] → $ISP (mark=$MARK)"
    MARK=$((MARK+1))
    COUNT=$((COUNT+1))
  done < "$RULES_FILE"

  # Tráfico no listado: libre por multipath/failover
  iptables -t mangle -A PREROUTING -i "$LAN_DEV" -m conntrack --ctstate NEW -j RETURN

  echo "[LB] Total de reglas aplicadas: $COUNT"
  echo "[LB] Tráfico no listado → multipath/failover global."
}

parse_lb_rules

# -----------------------------
# 6) Límite de ancho de banda (HTB + IFB)
# -----------------------------
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  [[ ! -x "$TC_BIN" ]] && { echo "[TC] tc no encontrado"; return; }

  echo "[TC] Aplicando límites de ancho de banda..."

  "$TC_BIN" qdisc del dev "$FIRST_DEV" root 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$SECOND_DEV" root 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$FIRST_DEV" ingress 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$SECOND_DEV" ingress 2>/dev/null || true

  if ! lsmod | grep -q "^ifb"; then
    modprobe ifb numifbs=2 2>/dev/null || true
    sleep 1
  fi
  for i in 0 1; do
    ip link show ifb$i &>/dev/null || ip link add ifb$i type ifb 2>/dev/null || true
  done

  local USE_IFB=0
  if ip link show ifb0 &>/dev/null && ip link show ifb1 &>/dev/null; then
    USE_IFB=1
    ip link set dev ifb0 down 2>/dev/null || true
    ip link set dev ifb1 down 2>/dev/null || true
    "$TC_BIN" qdisc del dev ifb0 root 2>/dev/null || true
    "$TC_BIN" qdisc del dev ifb1 root 2>/dev/null || true
  fi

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

  # Descarga
  if [[ $USE_IFB -eq 1 ]]; then
    if [[ $DW1 -gt 0 ]]; then
      ip link set dev ifb0 up
      "$TC_BIN" qdisc add dev "$FIRST_DEV" handle ffff: ingress
      "$TC_BIN" filter add dev "$FIRST_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb0
      "$TC_BIN" qdisc add dev ifb0 root handle 1: htb default 10
      "$TC_BIN" class add dev ifb0 parent 1: classid 1:10 htb rate "${DW1}Kbit" ceil "${DW1}Kbit"
    fi
    if [[ $DW2 -gt 0 ]]; then
      ip link set dev ifb1 up
      "$TC_BIN" qdisc add dev "$SECOND_DEV" handle ffff: ingress
      "$TC_BIN" filter add dev "$SECOND_DEV" parent ffff: protocol ip u32 match u32 0 0 action mirred egress redirect dev ifb1
      "$TC_BIN" qdisc add dev ifb1 root handle 1: htb default 10
      "$TC_BIN" class add dev ifb1 parent 1: classid 1:10 htb rate "${DW2}Kbit" ceil "${DW2}Kbit"
    fi
  fi

  echo "[TC] Configuración aplicada correctamente."
}

apply_bandwidth_limits

# -----------------------------
# 7) Watchers dinámicos
# -----------------------------
echo "[WATCH] Observando cambios en bandwidth.conf y LB_rules.conf..."
LAST_BW_HASH=""; LAST_RULES_HASH=""

while true; do
  CUR_BW_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" 2>/dev/null | awk '{print $1}')
  if [[ -n "${CUR_BW_HASH:-}" && "$CUR_BW_HASH" != "$LAST_BW_HASH" ]]; then
    echo "[WATCH] Cambio en bandwidth.conf → re-aplicando tc..."
    apply_bandwidth_limits
    LAST_BW_HASH="$CUR_BW_HASH"
  fi

  CUR_RULES_HASH=$(md5sum "$CFG_DIR/LB_rules.conf" 2>/dev/null | awk '{print $1}')
  if [[ -n "${CUR_RULES_HASH:-}" && "$CUR_RULES_HASH" != "$LAST_RULES_HASH" ]]; then
    echo "[WATCH] Cambio en LB_rules.conf → recargando marcas/rutas..."
    parse_lb_rules
    LAST_RULES_HASH="$CUR_RULES_HASH"
  fi

  sleep 5
done