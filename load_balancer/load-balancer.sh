#!/bin/bash
# Failover + Failback con multipath y NAT limpio
# No requiere sudo dentro; ejecútalo desde run-lb.sh con sudo.

set -uo pipefail

# ─────────────────────────────────────────
# LOG
# ─────────────────────────────────────────
LOG_FILE="/home/debian/Redes2ProyectoFinal/load_balancer/load-balancer.log"
: > "$LOG_FILE"
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

# ─────────────────────────────────────────
# Parámetros
# ─────────────────────────────────────────
CHECK_INTERVAL=2
FAIL_THRESH=2
RECOVER_THRESH=2
TEST_IPS=("8.8.8.8" "1.1.1.1")
LOG_TAG="load-balancer"

log() { echo "$(date '+%F %T') $*"; logger -t "$LOG_TAG" "$*"; }

flush_cache() { ip route flush cache >/dev/null 2>&1 || true; }
link_up()     { [[ "$(cat /sys/class/net/$1/operstate 2>/dev/null)" == "up" ]]; }

ping_test() {
  local dev="$1"
  for ip in "${TEST_IPS[@]}"; do
    ping -I "$dev" -c1 -W1 "$ip" >/dev/null 2>&1 && return 0
  done
  return 1
}

ensure_nat_for_dev() {
  local dev="$1"
  # Evitar duplicados
  iptables -t nat -C POSTROUTING -o "$dev" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -o "$dev" -j MASQUERADE
}

nat_only_for_dev() {
  local dev="$1"
  iptables -t nat -F POSTROUTING
  iptables -t nat -A POSTROUTING -o "$dev" -j MASQUERADE
}

apply_multipath() {
  # Asegura tabla limpia y multipath activo
  ip route del default 2>/dev/null || true
  ip route replace default \
    nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight 1 \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 1
  # NAT en ambas salidas
  iptables -t nat -F POSTROUTING
  ensure_nat_for_dev "$FIRST_DEV"
  ensure_nat_for_dev "$SECOND_DEV"
  flush_cache
  log "✅ Multipath aplicado entre $FIRST_DEV y $SECOND_DEV"
}

force_default() {
  local gw="$1" dev="$2"
  # Ruta única por el ISP disponible
  ip route replace default via "$gw" dev "$dev"
  # NAT solo por esa interfaz
  nat_only_for_dev "$dev"
  flush_cache
  log "⚙️ Failover → Ruta forzada a $dev ($gw) y NAT actualizado"
}

# ─────────────────────────────────────────
# Estados
# ─────────────────────────────────────────
ISP1_STATE=INIT
ISP2_STATE=INIT
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0;  ISP2_OKS=0

log "🚀 Balanceador iniciado"
log "   🟦 ISP1: $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2: $SECOND_DEV ($SECOND_GATEWAY)"

# ─────────────────────────────────────────
# Bucle principal
# ─────────────────────────────────────────
while true; do
  # ISP1
  if link_up "$FIRST_DEV" && ping_test "$FIRST_DEV"; then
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

  # ISP2
  if link_up "$SECOND_DEV" && ping_test "$SECOND_DEV"; then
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

  # Decisión de rutas
  case "$ISP1_STATE-$ISP2_STATE" in
    UP-UP)
      # Ambos arriba → volver a multipath (failback estable)
      apply_multipath
      ;;
    UP-DOWN)
      # Solo ISP1
      force_default "$FIRST_GATEWAY" "$FIRST_DEV"
      ;;
    DOWN-UP)
      # Solo ISP2
      force_default "$SECOND_GATEWAY" "$SECOND_DEV"
      ;;
    DOWN-DOWN)
      # Ninguno disponible
      ip route del default 2>/dev/null || true
      flush_cache
      log "⚠️ Sin rutas disponibles."
      ;;
  esac

  sleep "$CHECK_INTERVAL"
done