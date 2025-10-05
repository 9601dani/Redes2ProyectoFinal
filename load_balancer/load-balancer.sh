#!/bin/bash
set -uo pipefail

# ───────────────────────────────────────────────
#  CONFIGURACIÓN GENERAL
# ───────────────────────────────────────────────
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

log() { echo "$(date '+%F %T') $*"; logger -t "$LOG_TAG" "$*"; }

# ───────────────────────────────────────────────
#  FUNCIONES AUXILIARES
# ───────────────────────────────────────────────

# Leer pesos desde bandwidth.conf
get_weights() {
  local bw1 bw2 total
  bw1=$(awk -F',' '/^ISP1/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf")
  bw2=$(awk -F',' '/^ISP2/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf")
  : "${bw1:=1}"; : "${bw2:=1}"
  total=$((bw1 + bw2))
  W1=$(( (bw1 * 100) / total ))
  W2=$(( (bw2 * 100) / total ))
  [[ $W1 -lt 1 ]] && W1=1
  [[ $W2 -lt 1 ]] && W2=1
}

flush_cache() {
  ip route flush cache >/dev/null 2>&1 || true
  ip neigh flush all >/dev/null 2>&1 || true
}

link_up() { [[ "$(cat /sys/class/net/$1/operstate 2>/dev/null)" == "up" ]]; }

ping_test() {
  local dev="$1"
  for ip in "${TEST_IPS[@]}"; do
    ping -I "$dev" -c1 -W1 "$ip" >/dev/null 2>&1 && return 0
  done
  return 1
}

clean_conntrack() {
  if command -v conntrack >/dev/null 2>&1; then
    conntrack -F >/dev/null 2>&1
    log "🧹 Conexiones NAT limpiadas (conntrack flush)"
  else
    log "⚠️ conntrack no instalado (sudo apt install conntrack)"
  fi
}

apply_multipath() {
  get_weights
  ip route del default 2>/dev/null || true
  ip route add default \
    nexthop via "$FIRST_GATEWAY" dev "$FIRST_DEV" weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2"
  iptables -t nat -F POSTROUTING
  iptables -t nat -A POSTROUTING -o "$FIRST_DEV" -j MASQUERADE
  iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -j MASQUERADE
  flush_cache
  clean_conntrack
  log "✅ Multipath activo entre $FIRST_DEV y $SECOND_DEV (pesos $W1/$W2)"
}

force_default() {
  local gw="$1" dev="$2"
  ip route del default 2>/dev/null || true
  ip route add default via "$gw" dev "$dev"
  iptables -t nat -F POSTROUTING
  iptables -t nat -A POSTROUTING -o "$dev" -j MASQUERADE
  flush_cache
  clean_conntrack
  log "⚙️ Failover → Ruta forzada a $dev ($gw) con NAT reconfigurado"
}

# ───────────────────────────────────────────────
#  ESTADO INICIAL
# ───────────────────────────────────────────────
ISP1_STATE=INIT
ISP2_STATE=INIT
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0; ISP2_OKS=0

log "🚀 Balanceador iniciado"
log "   🟦 ISP1: $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2: $SECOND_DEV ($SECOND_GATEWAY)"

# ───────────────────────────────────────────────
#  LOOP PRINCIPAL — FAILOVER + RECUPERACIÓN
# ───────────────────────────────────────────────
while true; do
  # Verificar estado de ISP1
  if link_up "$FIRST_DEV" && ping_test "$FIRST_DEV"; then
    ((ISP1_OKS++)); ISP1_FAILS=0
    [[ "$ISP1_STATE" != "UP" && $ISP1_OKS -ge $RECOVER_THRESH ]] && { 
      ISP1_STATE=UP
      log "🔁 ISP1 RECUPERADO"
      [[ "$ISP2_STATE" == "UP" ]] && { apply_multipath; }
    }
  else
    ((ISP1_FAILS++)); ISP1_OKS=0
    [[ "$ISP1_STATE" != "DOWN" && $ISP1_FAILS -ge $FAIL_THRESH ]] && { 
      ISP1_STATE=DOWN
      log "❌ ISP1 CAÍDO"
    }
  fi

  # Verificar estado de ISP2
  if link_up "$SECOND_DEV" && ping_test "$SECOND_DEV"; then
    ((ISP2_OKS++)); ISP2_FAILS=0
    [[ "$ISP2_STATE" != "UP" && $ISP2_OKS -ge $RECOVER_THRESH ]] && { 
      ISP2_STATE=UP
      log "🔁 ISP2 RECUPERADO"
      [[ "$ISP1_STATE" == "UP" ]] && { apply_multipath; }
    }
  else
    ((ISP2_FAILS++)); ISP2_OKS=0
    [[ "$ISP2_STATE" != "DOWN" && $ISP2_FAILS -ge $FAIL_THRESH ]] && { 
      ISP2_STATE=DOWN
      log "❌ ISP2 CAÍDO"
    }
  fi

  # Decisión de failover
  case "$ISP1_STATE-$ISP2_STATE" in
    UP-UP)     apply_multipath ;;
    UP-DOWN)   force_default "$FIRST_GATEWAY" "$FIRST_DEV" ;;
    DOWN-UP)   force_default "$SECOND_GATEWAY" "$SECOND_DEV" ;;
    DOWN-DOWN) ip route del default 2>/dev/null || true; log "⚠️ Sin rutas disponibles." ;;
  esac

  sleep "$CHECK_INTERVAL"
done