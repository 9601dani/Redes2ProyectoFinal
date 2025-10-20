#!/bin/bash
set -uo pipefail

LOG_FILE="/home/debian/Redes2ProyectoFinal/load_balancer/load-balancer.log"
: > "$LOG_FILE"
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

CHECK_INTERVAL=2
FAIL_THRESH=2
RECOVER_THRESH=2
TEST_IPS=("8.8.8.8" "1.1.1.1")
LOG_TAG="load-balancer"

log() { 
  echo "$(date '+%F %T') [LB-MONITOR] $*"
  logger -t "$LOG_TAG" "$*"
}

flush_cache() {
  ip route flush cache >/dev/null 2>&1 || true
  ip neigh flush all >/dev/null 2>&1 || true
}

clear_conntrack() {
  if command -v conntrack >/dev/null 2>&1; then
    conntrack -F >/dev/null 2>&1
    log "Tabla conntrack limpiada"
  fi
}

link_up() { [[ "$(cat /sys/class/net/$1/operstate 2>/dev/null)" == "up" ]]; }

get_gw_for_dev() {
  local dev="$1"
  if [[ "$dev" == "$FIRST_DEV" ]]; then
    echo "$FIRST_GATEWAY"
  else
    echo "$SECOND_GATEWAY"
  fi
}

nat_only() {
  local dev="$1"
  iptables -t nat -F POSTROUTING
  iptables -t nat -C POSTROUTING -o "$dev" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -o "$dev" -j MASQUERADE
}

nat_both() {
  iptables -t nat -F POSTROUTING
  for dev in "$FIRST_DEV" "$SECOND_DEV"; do
    iptables -t nat -C POSTROUTING -o "$dev" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -o "$dev" -j MASQUERADE
  done
}

# ============================================
# PING TEST (sin alterar la tabla principal)
# ============================================
ping_test() {
  local dev="$1"
  local gw; gw="$(get_gw_for_dev "$dev")"
  local PING_TABLE=99

  # Evita tocar la tabla principal
  ip route flush table $PING_TABLE 2>/dev/null || true
  ip route add "$gw" dev "$dev" scope link table $PING_TABLE 2>/dev/null || true

  # Ping al gateway
  if ! ping -I "$dev" -c1 -W1 "$gw" >/dev/null 2>&1; then
    return 1
  fi

  # Ping externo (8.8.8.8, 1.1.1.1)
  for ipt in "${TEST_IPS[@]}"; do
    ip route add "$ipt" via "$gw" dev "$dev" table $PING_TABLE 2>/dev/null || true
    ping -I "$dev" -c1 -W1 "$ipt" >/dev/null 2>&1 && return 0
  done

  return 1
}

# ============================
# Validar formato de bandwidth.conf
# ============================
validate_bandwidth_conf() {
  local bw_file="$1"
  local line_num=0
  local errors=0
  
  while IFS= read -r raw; do
    ((line_num++))
    line="${raw%%#*}"; line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" ]] && continue
    
    if [[ ! "$line" =~ ^(ISP[12])[[:space:]]*,[[:space:]]*([0-9]+)[[:space:]]*,[[:space:]]*([0-9]+)[[:space:]]*$ ]]; then
      log "ERROR en bandwidth.conf línea $line_num: formato inválido"
      log "   → Línea: '$line'"
      log "   → Formato esperado: ISP1, 512, 512"
      ((errors++))
    fi
  done < "$bw_file"
  
  return $errors
}

# ============================
# Mostrar información de ancho de banda
# ============================
show_bandwidth_info() {
  local bw_file="$CFG_DIR/bandwidth.conf"
  
  if ! validate_bandwidth_conf "$bw_file"; then
    log "bandwidth.conf contiene errores de formato"
    return 1
  fi
  
  local up1=0 up2=0 dw1=0 dw2=0
  if [[ -f "$bw_file" ]]; then
    while IFS=',' read -r ISP UP DW; do
      ISP="$(echo "$ISP" | tr -d '[:space:]')"
      UP="$(echo "$UP" | tr -d '[:space:]')"
      DW="$(echo "$DW" | tr -d '[:space:]')"
      [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue
      [[ "$ISP" == "ISP1" ]] && { up1=$UP; dw1=$DW; }
      [[ "$ISP" == "ISP2" ]] && { up2=$UP; dw2=$DW; }
    done < "$bw_file"
  fi

  log "Ancho de banda: ISP1=${up1}kbps↑/${dw1}kbps↓ | ISP2=${up2}kbps↑/${dw2}kbps↓"
}

# ======================================
# APLICAR CONFIGURACIÓN SEGÚN ESTADO
# ======================================
apply_both_up() {
  nat_both
  flush_cache
  clear_conntrack
  log "Ambos ISPs activos - Reglas LB en operación"
  show_bandwidth_info

  # Verificamos reglas fwmark
  if ip rule show | grep -q 'fwmark'; then
    log "Reglas fwmark activas (ruteo selectivo funcionando)"
  else
    log "No hay reglas fwmark, ejecuta ./new-load-conf.sh"
  fi

  # Restaurar multipath solo si no existe
  if ! ip route show | grep -q '^default'; then
    ip route replace default scope global \
      nexthop via "$FIRST_GATEWAY" dev "$FIRST_DEV" weight 5 \
      nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 5
    log "Ruta default multipath restaurada (para tráfico no listado)"
  else
    log "Ruta multipath existente, sin cambios"
  fi
}

# ============================
# Failover a un solo ISP
# ============================
force_default() {
  local gw="$1" dev="$2"
  ip -4 route replace default via "$gw" dev "$dev"
  nat_only "$dev"
  flush_cache
  clear_conntrack
  log "Failover → Ruta forzada a $dev ($gw) y NAT actualizado"
}

# ============================
# Estados iniciales
# ============================
ISP1_STATE=INIT
ISP2_STATE=INIT
PREV_STATE="INIT-INIT"
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0; ISP2_OKS=0
LAST_BW_HASH=""
BW_ERROR_COUNT=0

log "Balanceador iniciado en modo PORT-BASED ROUTING"
log "ISP1: $FIRST_DEV ($FIRST_GATEWAY)"
log "ISP2: $SECOND_DEV ($SECOND_GATEWAY)"
log "Solo tráfico definido en LB_rules.conf usa ruteo forzado"
log "Tráfico no listado → multipath/failover automático"

# ============================
# Bucle principal de monitoreo
# ============================
while true; do
  # Monitoreo de cambios de bandwidth.conf
  if [[ -f "$CFG_DIR/bandwidth.conf" ]]; then
    CURRENT_BW_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" | awk '{print $1}')
    if [[ "$CURRENT_BW_HASH" != "$LAST_BW_HASH" && -n "$CURRENT_BW_HASH" ]]; then
      log "[WATCH] Cambio detectado en bandwidth.conf"
      show_bandwidth_info
      LAST_BW_HASH="$CURRENT_BW_HASH"
    fi
  fi

  # Monitoreo ISP1
  if link_up "$FIRST_DEV" && ping_test "$FIRST_DEV"; then
    ((ISP1_OKS++)); ISP1_FAILS=0
    if [[ "$ISP1_STATE" != "UP" && $ISP1_OKS -ge $RECOVER_THRESH ]]; then
      ISP1_STATE=UP
      log "ISP1 RECUPERADO"
    fi
  else
    ((ISP1_FAILS++)); ISP1_OKS=0
    if [[ "$ISP1_STATE" != "DOWN" && $ISP1_FAILS -ge $FAIL_THRESH ]]; then
      ISP1_STATE=DOWN
      log "ISP1 CAÍDO"
    fi
  fi

  # Monitoreo ISP2
  if link_up "$SECOND_DEV" && ping_test "$SECOND_DEV"; then
    ((ISP2_OKS++)); ISP2_FAILS=0
    if [[ "$ISP2_STATE" != "UP" && $ISP2_OKS -ge $RECOVER_THRESH ]]; then
      ISP2_STATE=UP
      log "ISP2 RECUPERADO"
    fi
  else
    ((ISP2_FAILS++)); ISP2_OKS=0
    if [[ "$ISP2_STATE" != "DOWN" && $ISP2_FAILS -ge $FAIL_THRESH ]]; then
      ISP2_STATE=DOWN
      log "ISP2 CAÍDO"
    fi
  fi

  # Evaluar estado global
  CURRENT_STATE="$ISP1_STATE-$ISP2_STATE"
  if [[ "$CURRENT_STATE" != "$PREV_STATE" ]]; then
    log "Cambio de estado: $PREV_STATE → $CURRENT_STATE"

    case "$CURRENT_STATE" in
      UP-UP)
        apply_both_up ;;
      UP-DOWN)
        force_default "$FIRST_GATEWAY" "$FIRST_DEV" ;;
      DOWN-UP)
        force_default "$SECOND_GATEWAY" "$SECOND_DEV" ;;
      DOWN-DOWN)
        ip -4 route del default 2>/dev/null || true
        flush_cache
        clear_conntrack
        log "Sin rutas disponibles - Ambos ISPs caídos" ;;
    esac

    PREV_STATE="$CURRENT_STATE"
  fi

  sleep "$CHECK_INTERVAL"
done