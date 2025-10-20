#!/bin/bash
set -uo pipefail

# ======================================================
# load-balancer.sh — Monitoreo + Failover + Multipath
# ======================================================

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

# ======================================================
# NAT controlado por estado
# ======================================================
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

# ======================================================
# Ping test sin alterar tabla principal
# ======================================================
ping_test() {
  local dev="$1"
  local gw; gw="$(get_gw_for_dev "$dev")"
  local PING_TABLE=99

  ip route flush table $PING_TABLE 2>/dev/null || true
  ip route add "$gw" dev "$dev" scope link table $PING_TABLE 2>/dev/null || true

  # Prueba de conexión al gateway
  if ! ping -I "$dev" -c1 -W1 "$gw" >/dev/null 2>&1; then
    return 1
  fi

  # Prueba externa
  for ipt in "${TEST_IPS[@]}"; do
    ip route add "$ipt" via "$gw" dev "$dev" table $PING_TABLE 2>/dev/null || true
    ping -I "$dev" -c1 -W1 "$ipt" >/dev/null 2>&1 && return 0
  done
  return 1
}

# ======================================================
# Estado inicial
# ======================================================
ISP1_STATE=INIT
ISP2_STATE=INIT
PREV_STATE="INIT-INIT"
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0; ISP2_OKS=0

log "Balanceador iniciado (modo PORT-BASED ROUTING activo)"
log "ISP1: $FIRST_DEV ($FIRST_GATEWAY)"
log "ISP2: $SECOND_DEV ($SECOND_GATEWAY)"
log "Tráfico definido en LB_rules.conf usa tablas dedicadas."
log "Tráfico no listado: multipath/failover automático."

# ======================================================
# Acciones de estado
# ======================================================
apply_both_up() {
  nat_both
  flush_cache
  clear_conntrack
  log "Ambos ISPs activos - Reglas selectivas operando."

  if ! ip route show | grep -q '^default'; then
    ip route replace default scope global \
      nexthop via "$FIRST_GATEWAY" dev "$FIRST_DEV" weight 5 \
      nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 5
    log "Ruta multipath global reinstalada."
  else
    log "Ruta multipath existente - sin cambios."
  fi
}

force_default() {
  local gw="$1" dev="$2"
  ip -4 route replace default via "$gw" dev "$dev"
  nat_only "$dev"
  flush_cache
  clear_conntrack
  log "Failover → Ruta forzada a $dev ($gw)"
}

# ======================================================
# Bucle principal
# ======================================================
while true; do
  # ISP1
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

  # ISP2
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

  # Evaluar cambios de estado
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
        log "Sin rutas disponibles - ambos ISPs caídos." ;;
    esac
    PREV_STATE="$CURRENT_STATE"
  fi

  sleep "$CHECK_INTERVAL"
done