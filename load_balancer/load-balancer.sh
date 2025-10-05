#!/bin/bash
# Load Balancer con Failover + Failback + limpieza de conexiones NAT
# Autor: Luis Sánchez & ChatGPT (versión estable final)
# Última revisión: 05/10/2025

set -uo pipefail

LOG_FILE="/home/debian/Redes2ProyectoFinal/load_balancer/load-balancer.log"
: > "$LOG_FILE"
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

# ─────────────────────────────
# Parámetros del sistema
# ─────────────────────────────
CHECK_INTERVAL=2
FAIL_THRESH=2
RECOVER_THRESH=2
TEST_IPS=("8.8.8.8" "1.1.1.1")
LOG_TAG="load-balancer"

log() { echo "$(date '+%F %T') $*"; logger -t "$LOG_TAG" "$*"; }
flush_cache() { ip route flush cache >/dev/null 2>&1 || true; }
link_up() { [[ "$(cat /sys/class/net/$1/operstate 2>/dev/null)" == "up" ]]; }

# ─────────────────────────────
# Verificación de conectividad
# ─────────────────────────────
check_connectivity() {
  local gw="$1" dev="$2"
  # Primero al gateway
  if ping -I "$dev" -c1 -W1 "$gw" >/dev/null 2>&1; then
    return 0
  fi
  # Luego a IPs públicas
  for ip in "${TEST_IPS[@]}"; do
    if ping -I "$dev" -c1 -W1 "$ip" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

# ─────────────────────────────
# NAT y limpieza de conexiones
# ─────────────────────────────
set_nat() {
  local dev="$1"
  iptables -t nat -F POSTROUTING
  iptables -t nat -A POSTROUTING -o "$dev" -j MASQUERADE
  log "🔄 NAT aplicado para $dev"
}

clear_conntrack() {
  if command -v conntrack >/dev/null 2>&1; then
    conntrack -F >/dev/null 2>&1
    log "🧹 Conexiones NAT limpiadas (conntrack flush)"
  else
    log "⚠️ conntrack no instalado, no se pudo limpiar conexiones"
  fi
}

# ─────────────────────────────
# Aplicar rutas
# ─────────────────────────────
apply_multipath() {
  ip route replace default \
    nexthop via "$FIRST_GATEWAY" dev "$FIRST_DEV" weight 1 \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 1
  flush_cache
  iptables -t nat -F POSTROUTING
  iptables -t nat -A POSTROUTING -o "$FIRST_DEV" -j MASQUERADE
  iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -j MASQUERADE
  log "✅ Multipath activo entre $FIRST_DEV y $SECOND_DEV"
}

force_default() {
  local gw="$1" dev="$2"
  ip route replace default via "$gw" dev "$dev"
  flush_cache
  clear_conntrack
  set_nat "$dev"
  log "⚙️ Failover → Ruta forzada a $dev ($gw)"
}

# ─────────────────────────────
# Estado inicial
# ─────────────────────────────
ISP1_STATE=INIT
ISP2_STATE=INIT
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0; ISP2_OKS=0

log "🚀 Balanceador iniciado"
log "   🟦 ISP1: $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2: $SECOND_DEV ($SECOND_GATEWAY)"

# ─────────────────────────────
# Bucle principal
# ─────────────────────────────
while true; do
  # Monitorear ISP1
  if link_up "$FIRST_DEV" && check_connectivity "$FIRST_GATEWAY" "$FIRST_DEV"; then
    ((ISP1_OKS++)); ISP1_FAILS=0
    if [[ "$ISP1_STATE" != "UP" && $ISP1_OKS -ge $RECOVER_THRESH ]]; then
      ISP1_STATE=UP; log "🔁 ISP1 RECUPERADO"
    fi
  else
    ((ISP1_FAILS++)); ISP1_OKS=0
    if [[ "$ISP1_STATE" != "DOWN" && $ISP1_FAILS -ge $FAIL_THRESH ]]; then
      ISP1_STATE=DOWN; log "❌ ISP1 CAÍDO"
    fi
  fi

  # Monitorear ISP2
  if link_up "$SECOND_DEV" && check_connectivity "$SECOND_GATEWAY" "$SECOND_DEV"; then
    ((ISP2_OKS++)); ISP2_FAILS=0
    if [[ "$ISP2_STATE" != "UP" && $ISP2_OKS -ge $RECOVER_THRESH ]]; then
      ISP2_STATE=UP; log "🔁 ISP2 RECUPERADO"
    fi
  else
    ((ISP2_FAILS++)); ISP2_OKS=0
    if [[ "$ISP2_STATE" != "DOWN" && $ISP2_FAILS -ge $FAIL_THRESH ]]; then
      ISP2_STATE=DOWN; log "❌ ISP2 CAÍDO"
    fi
  fi

  # Lógica de failover
  case "$ISP1_STATE-$ISP2_STATE" in
    UP-UP)
      apply_multipath
      ;;
    UP-DOWN)
      force_default "$FIRST_GATEWAY" "$FIRST_DEV"
      ;;
    DOWN-UP)
      force_default "$SECOND_GATEWAY" "$SECOND_DEV"
      ;;
    DOWN-DOWN)
      ip route del default 2>/dev/null || true
      log "⚠️ Sin rutas disponibles"
      ;;
  esac

  sleep "$CHECK_INTERVAL"
done