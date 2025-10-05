#!/bin/bash
set -euo pipefail

# ==== LOG ====
LOG_FILE="/home/debian/Redes2ProyectoFinal/load_balancer/load-balancer.log"
: > "$LOG_FILE"
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

# ==== PARÁMETROS ====
CHECK_INTERVAL=2
FAIL_THRESH=2
RECOVER_THRESH=2
TEST_IPS=("8.8.8.8" "1.1.1.1")
LOG_TAG="load-balancer"

log() { echo "$(date '+%F %T') $*"; logger -t "$LOG_TAG" "$*"; }
flush_cache() { ip route flush cache >/dev/null 2>&1 || true; }
link_up() { [[ "$(cat /sys/class/net/$1/operstate 2>/dev/null)" =~ ^(up|UP)$ ]]; }

# ---- Probes (evitan falsos OK con ECMP) ----
ping_gw()   { ping -I "$2" -c1 -W1 "$1" >/dev/null 2>&1; }   # prueba L2/L3 a GW en /30
ping_inet() { for d in "${TEST_IPS[@]}"; do ping -I "$1" -c1 -W1 "$d" >/dev/null 2>&1 && return 0; done; return 1; }

probe_ok() {
  # Consideramos OK si el link está up y el GW contesta.
  # (Opcionalmente también probamos internet para mayor certeza.)
  local dev="$1" gw="$2"
  link_up "$dev" && ping_gw "$gw" "$dev"
}

# ==== Pesos dinámicos ====
get_weights() {
  local bw1 bw2 total
  bw1=$(awk -F',' '/^ISP1/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf")
  bw2=$(awk -F',' '/^ISP2/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf")
  : "${bw1:=1}"; : "${bw2:=1}"
  total=$((bw1 + bw2))
  W1=$(( (bw1 * 100) / total )); [[ $W1 -lt 1 ]] && W1=1
  W2=$(( (bw2 * 100) / total )); [[ $W2 -lt 1 ]] && W2=1
}

# ==== NAT ====
apply_nat_both() {
  iptables -t nat -F POSTROUTING
  iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -j MASQUERADE
  iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -j MASQUERADE
  log "🌐 NAT preparado en $FIRST_DEV y $SECOND_DEV"
}
apply_nat_one() {
  local dev="$1"
  iptables -t nat -F POSTROUTING
  iptables -t nat -A POSTROUTING -o "$dev" -j MASQUERADE
  log "🌐 NAT actualizado para $dev"
}

# ==== Rutas ====
apply_multipath() {
  get_weights
  ip route replace default \
    nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2"
  flush_cache
  apply_nat_both
  log "⚖️ Multipath activo ($FIRST_DEV/$SECOND_DEV) pesos $W1/$W2"
}

force_default() {
  local gw="$1" dev="$2"
  ip route replace default via "$gw" dev "$dev"
  flush_cache
  apply_nat_one "$dev"
  log "⚙️ Failover → ruta forzada a $dev ($gw)"
}

# ==== Estado ====
ISP1_STATE=INIT; ISP2_STATE=INIT
ISP1_FAILS=0; ISP1_OKS=0
ISP2_FAILS=0; ISP2_OKS=0

log "🚀 Balanceador iniciado"
log "   🟦 ISP1 → $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2 → $SECOND_DEV ($SECOND_GATEWAY)"

# Arranque: si ambos OK => multipath; si no, fuerza la que esté viva
if   probe_ok "$FIRST_DEV" "$FIRST_GATEWAY" && probe_ok "$SECOND_DEV" "$SECOND_GATEWAY"; then
  ISP1_STATE=UP; ISP2_STATE=UP; apply_multipath
elif probe_ok "$FIRST_DEV" "$FIRST_GATEWAY"; then
  ISP1_STATE=UP; ISP2_STATE=DOWN; force_default "$FIRST_GATEWAY" "$FIRST_DEV"
elif probe_ok "$SECOND_DEV" "$SECOND_GATEWAY"; then
  ISP1_STATE=DOWN; ISP2_STATE=UP; force_default "$SECOND_GATEWAY" "$SECOND_DEV"
else
  ip route del default 2>/dev/null || true
  log "⚠️ Sin rutas disponibles al iniciar."
fi

# ==== Loop principal ====
while true; do
  # ISP1
  if probe_ok "$FIRST_DEV" "$FIRST_GATEWAY"; then
    ((ISP1_OKS++)); ISP1_FAILS=0
    [[ "$ISP1_STATE" != "UP" && $ISP1_OKS -ge $RECOVER_THRESH ]] && { ISP1_STATE=UP; log "🔁 ISP1 RECUPERADO"; }
  else
    ((ISP1_FAILS++)); ISP1_OKS=0
    [[ "$ISP1_STATE" != "DOWN" && $ISP1_FAILS -ge $FAIL_THRESH ]] && { ISP1_STATE=DOWN; log "❌ ISP1 CAÍDO"; }
  fi

  # ISP2
  if probe_ok "$SECOND_DEV" "$SECOND_GATEWAY"; then
    ((ISP2_OKS++)); ISP2_FAILS=0
    [[ "$ISP2_STATE" != "UP" && $ISP2_OKS -ge $RECOVER_THRESH ]] && { ISP2_STATE=UP; log "🔁 ISP2 RECUPERADO"; }
  else
    ((ISP2_FAILS++)); ISP2_OKS=0
    [[ "$ISP2_STATE" != "DOWN" && $ISP2_FAILS -ge $FAIL_THRESH ]] && { ISP2_STATE=DOWN; log "❌ ISP2 CAÍDO"; }
  fi

  # Decisión
  case "$ISP1_STATE-$ISP2_STATE" in
    UP-UP)     apply_multipath ;;
    UP-DOWN)   force_default "$FIRST_GATEWAY"  "$FIRST_DEV"  ;;
    DOWN-UP)   force_default "$SECOND_GATEWAY" "$SECOND_DEV" ;;
    DOWN-DOWN) ip route del default 2>/dev/null || true; log "⚠️ Sin rutas disponibles." ;;
  esac

  sleep "$CHECK_INTERVAL"
done