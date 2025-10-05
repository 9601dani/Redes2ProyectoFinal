#!/bin/bash
# Load Balancer + Failover simple (sin conntrack, sin /run/lb obligatorio)
# Luis – versión robusta con validaciones y logs claros

set -Ee -o pipefail

# ─────────────────────────────────────────
#  PATH + manejo de errores
# ─────────────────────────────────────────
export PATH="/usr/sbin:/sbin:/usr/bin:/bin"

on_error () {
  echo "[ERROR] Línea $1 (cmd: '$2') salió con código $3"
  exit $3
}
trap 'on_error ${LINENO} "$BASH_COMMAND" "$?"' ERR

# ─────────────────────────────────────────
#  Requiere root
# ─────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
  echo "[ERROR] Ejecútame con sudo/root."
  exit 1
fi

# ─────────────────────────────────────────
#  LOG
# ─────────────────────────────────────────
SCRIPTDIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
LOG_FILE="$SCRIPTDIR/load-balancer.log"
: > "$LOG_FILE"
# salida en tiempo real al log y a consola
exec > >(stdbuf -oL -eL tee -a "$LOG_FILE") 2>&1
echo "[INFO] Iniciando $(date '+%F %T') en $SCRIPTDIR"

# ─────────────────────────────────────────
#  Config
# ─────────────────────────────────────────
CFG_DIR="$SCRIPTDIR/config"
REQ_FILES=( "vars.conf" )
for f in "${REQ_FILES[@]}"; do
  [[ -f "$CFG_DIR/$f" ]] || { echo "[ERROR] Falta $CFG_DIR/$f"; exit 1; }
done

# carga variables de interfaz/rutas
#  - Deben estar definidas en config/vars.conf:
#    FIRST_DEV FIRST_IP FIRST_GATEWAY
#    SECOND_DEV SECOND_IP SECOND_GATEWAY
#    LAN_DEV LAN_IP SUBRED_I
source "$CFG_DIR/vars.conf"

# valida variables críticas
for var in FIRST_DEV FIRST_GATEWAY SECOND_DEV SECOND_GATEWAY; do
  if [[ -z "${!var:-}" ]]; then
    echo "[ERROR] Variable '$var' vacía/no definida en vars.conf"
    exit 1
  fi
done

# ─────────────────────────────────────────
#  Parámetros
# ─────────────────────────────────────────
CHECK_INTERVAL=2
FAIL_THRESH=2
RECOVER_THRESH=2
TEST_IPS=("8.8.8.8" "1.1.1.1")
LOG_TAG="load-balancer"
log(){ echo "$(date '+%F %T') $*"; logger -t "$LOG_TAG" "$*"; }

# ─────────────────────────────────────────
#  Helpers
# ─────────────────────────────────────────
require_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "[ERROR] Falta comando: $1"; exit 1; }; }
for c in ip ping awk logger; do require_cmd "$c"; done

get_weights() {
  local bw1 bw2 total
  # valores por defecto si no hay bandwidth.conf
  bw1=1; bw2=1
  if [[ -f "$CFG_DIR/bandwidth.conf" ]]; then
    bw1=$(awk -F',' '/^ISP1/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf"); [[ -z "$bw1" ]] && bw1=1
    bw2=$(awk -F',' '/^ISP2/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf"); [[ -z "$bw2" ]] && bw2=1
  fi
  total=$((bw1 + bw2))
  W1=$(( (bw1 * 100) / total )); [[ $W1 -lt 1 ]] && W1=1
  W2=$(( (bw2 * 100) / total )); [[ $W2 -lt 1 ]] && W2=1
}

flush_cache() { ip -4 route flush cache >/dev/null 2>&1 || true; }
link_up()   { [[ "$(cat "/sys/class/net/$1/operstate" 2>/dev/null)" == "up" ]]; }

ping_test() {
  local dev="$1"
  for ipt in "${TEST_IPS[@]}"; do
    ping -I "$dev" -c1 -W1 "$ipt" >/dev/null 2>&1 && return 0
  done
  return 1
}

apply_multipath() {
  ip -4 route replace default \
    nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2"
  flush_cache
  log "✅ Ruta multipath aplicada: $FIRST_DEV/$SECOND_DEV pesos $W1/$W2"
}

force_default() {
  local gw="$1" dev="$2"
  ip -4 route replace default via "$gw" dev "$dev"
  flush_cache
  log "⚙️ Failover → ruta forzada a $dev (gw $gw)"
}

# ─────────────────────────────────────────
#  Estado inicial
# ─────────────────────────────────────────
get_weights
ISP1_STATE=INIT
ISP2_STATE=INIT
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0;   ISP2_OKS=0

log "🚀 Balanceador iniciado. Monitoreo:"
log "   🟦 ISP1 → $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2 → $SECOND_DEV ($SECOND_GATEWAY)"
log "   ⚖️ Pesos: $W1/$W2"

# ─────────────────────────────────────────
#  Loop principal — Failover rápido
# ─────────────────────────────────────────
while true; do
  if link_up "$FIRST_DEV" && ping_test "$FIRST_DEV"; then
    ((ISP1_OKS++)); ISP1_FAILS=0
    if [[ "$ISP1_STATE" != "UP" && $ISP1_OKS -ge $RECOVER_THRESH ]]; then ISP1_STATE=UP; log "🔁 ISP1 RECUPERADO"; fi
  else
    ((ISP1_FAILS++)); ISP1_OKS=0
    if [[ "$ISP1_STATE" != "DOWN" && $ISP1_FAILS -ge $FAIL_THRESH ]]; then ISP1_STATE=DOWN; log "❌ ISP1 CAÍDO"; fi
  fi

  if link_up "$SECOND_DEV" && ping_test "$SECOND_DEV"; then
    ((ISP2_OKS++)); ISP2_FAILS=0
    if [[ "$ISP2_STATE" != "UP" && $ISP2_OKS -ge $RECOVER_THRESH ]]; then ISP2_STATE=UP; log "🔁 ISP2 RECUPERADO"; fi
  else
    ((ISP2_FAILS++)); ISP2_OKS=0
    if [[ "$ISP2_STATE" != "DOWN" && $ISP2_FAILS -ge $FAIL_THRESH ]]; then ISP2_STATE=DOWN; log "❌ ISP2 CAÍDO"; fi
  fi

  case "$ISP1_STATE-$ISP2_STATE" in
    UP-UP)     apply_multipath ;;
    UP-DOWN)   force_default "$FIRST_GATEWAY" "$FIRST_DEV" ;;
    DOWN-UP)   force_default "$SECOND_GATEWAY" "$SECOND_DEV" ;;
    DOWN-DOWN) ip -4 route del default 2>/dev/null || true; log "⚠️ Sin rutas disponibles." ;;
  esac

  sleep "$CHECK_INTERVAL"
done