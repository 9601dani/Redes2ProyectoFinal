#!/bin/bash
set -euo pipefail

# ======================================================
# new-load-conf.sh  (policy routing selectivo + IFB)
# - SOLO el tráfico listado en LB_rules.conf se fuerza a ISP1/ISP2
# - Todo lo NO listado usa la default/multipath que maneja load-balancer.sh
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
ip link set "$LAN_DEV"   up

sysctl -w net.ipv4.ip_forward=1 >/dev/null
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done

# -----------------------------
# 2) Tablas de ruteo dedicadas (para tráfico MARCADO)
# -----------------------------
FIRST_TABLE=1 ; SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true
ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# IMPORTANTE:
# NO tocar la tabla 'main' ni su orden de búsqueda.
# El load-balancer.sh mantiene la default/multipath para tráfico NO marcado.

# -----------------------------
# 3) NAT por subred (ajusta si tus rangos cambian)
# -----------------------------
iptables -t nat -F POSTROUTING || true
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s 192.168.10.0/24 -j MASQUERADE
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s 192.168.20.0/24 -j MASQUERADE

# -----------------------------
# 4) Política base de firewall
# -----------------------------
iptables -P FORWARD ACCEPT
iptables -F FORWARD
iptables -t mangle -F PREROUTING
iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -i "$LAN_DEV" -p icmp -j ACCEPT

# -----------------------------
# 5) Cargar reglas de LB_rules.conf
#    Formato: IP, [puertos], PROTO, ISP1|ISP2|LOCAL
#    Ej: 192.168.10.2, [80,443], TCP, ISP1
#        192.168.20.2, [53,123], UDP, ISP2
#        192.168.10.3, [0], ALL, LOCAL   (bloqueo total)
#    Nota: [0] se interpreta como "todos los puertos" (comodín)
# -----------------------------
RULES_FILE="$CFG_DIR/LB_rules.conf"

parse_lb_rules() {
  echo "[LB] Cargando LB_rules.conf (selectivo)..."
  iptables -t mangle -F PREROUTING

  # 🆕 Restaurar marcas de conexiones previas antes de aplicar nuevas
  iptables -t mangle -A PREROUTING -m conntrack --ctstate ESTABLISHED,RELATED -j CONNMARK --restore-mark

  : > "$RUN_DIR/controlled_ips"

  # Limpia reglas de policy routing anteriores en rango 60..300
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
        echo "[LB] Bloqueado: $SRC"
        continue
        ;;
    esac

    echo "$SRC" >> "$RUN_DIR/controlled_ips"

    # Marca y persiste la marca en conntrack
    if [[ "$PORTS" == "0" || "$PROTO" == "all" ]]; then
      # Todo el tráfico de esa IP
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j MARK --set-mark "$MARK"
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j CONNMARK --save-mark
    else
      # Solo puertos/protocolo especificados
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" \
        -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" \
        -m multiport --dports "$PORTS" -j CONNMARK --save-mark
    fi

    # 🆕 Limpia duplicados antes de agregar nueva ip rule
    ip rule del fwmark "$MARK" table "$TABLE" 2>/dev/null || true
    ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"

    echo "[LB] Regla: $SRC → [${PORTS}/${PROTO}] → $ISP (mark=$MARK)"
    MARK=$((MARK+1))
    COUNT=$((COUNT+1))
  done < "$RULES_FILE"

  echo "[LB] Total reglas aplicadas: $COUNT"
  echo "[LB] Tráfico NO listado → usará la default/multipath del sistema (tabla main)."
}

parse_lb_rules

# 🆕 Regla base global para tráfico no listado
ip rule del priority 32765 2>/dev/null || true
ip rule add from all fwmark 0 priority 32765 lookup main
echo "[LB] Regla global agregada: tráfico NO listado usa multipath/failover (tabla main)"

# -----------------------------
# 6) Límite de ancho de banda (HTB + IFB por ISP)
# -----------------------------
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  [[ ! -x "$TC_BIN" ]] && { echo "[TC] tc no encontrado"; return; }

  echo "[TC] Aplicando HTB + IFB (por ISP)"

  # Limpieza
  for dev in "$FIRST_DEV" "$SECOND_DEV" ifb0 ifb1; do
    "$TC_BIN" qdisc del dev "$dev" root 2>/dev/null || true
    "$TC_BIN" qdisc del dev "$dev" ingress 2>/dev/null || true
  done
  modprobe -r ifb 2>/dev/null || true
  modprobe ifb numifbs=2 2>/dev/null || true
  ip link set ifb0 up 2>/dev/null || true
  ip link set ifb1 up 2>/dev/null || true

  local UP1=0 DW1=0 UP2=0 DW2=0
  while IFS=',' read -r ISP UP DW; do
    ISP="$(echo "$ISP" | tr -d '[:space:]')"
    UP="$(echo "$UP" | tr -d '[:space:]')"
    DW="$(echo "$DW" | tr -d '[:space:]')"
    [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue
    [[ "$ISP" == "ISP1" ]] && { UP1=$UP; DW1=$DW; }
    [[ "$ISP" == "ISP2" ]] && { UP2=$UP; DW2=$DW; }
  done < "$BW_FILE"

  # Subida por ISP
  if [[ $UP1 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$FIRST_DEV"  root handle 1: htb default 10
    "$TC_BIN" class add dev "$FIRST_DEV"  parent 1: classid 1:10 htb rate "${UP1}Kbit" ceil "${UP1}Kbit"
  fi
  if [[ $UP2 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 1: htb default 10
    "$TC_BIN" class add dev "$SECOND_DEV" parent 1: classid 1:10 htb rate "${UP2}Kbit" ceil "${UP2}Kbit"
  fi

  # Descarga por ISP (ingress → IFB)
  if [[ $DW1 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$FIRST_DEV"  handle ffff: ingress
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

  echo "[TC] BW aplicado: ISP1 ${UP1}/${DW1} Kbit | ISP2 ${UP2}/${DW2} Kbit"
}

apply_bandwidth_limits

# -----------------------------
# 7) Watchers (recarga al vuelo)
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