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

log() { echo "$(date '+%F %T') $*"; logger -t "$LOG_TAG" "$*"; }

flush_cache() {
  ip route flush cache >/dev/null 2>&1 || true
  ip neigh flush all  >/dev/null 2>&1 || true
}

clear_conntrack() {
  if command -v conntrack >/dev/null 2>&1; then
    conntrack -F >/dev/null 2>&1
    log "🧹 Tabla conntrack limpiada"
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

# NAT coherente con SUBRED_I (igual que en new-load-conf)
nat_only() {
  local dev="$1"
  iptables -t nat -F POSTROUTING
  iptables -t nat -C POSTROUTING -o "$dev" -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -o "$dev" -s "$SUBRED_I" -j MASQUERADE
}

nat_both() {
  iptables -t nat -F POSTROUTING
  for dev in "$FIRST_DEV" "$SECOND_DEV"; do
    iptables -t nat -C POSTROUTING -o "$dev" -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
    iptables -t nat -A POSTROUTING -o "$dev" -s "$SUBRED_I" -j MASQUERADE
  done
}

ping_test() {
  local dev="$1"
  local gw; gw="$(get_gw_for_dev "$dev")"

  # Asegura ruta on-link al gateway (no requiere default)
  ip -4 route replace "$gw" dev "$dev" scope link >/dev/null 2>&1

  # Reachability del gateway
  ping -I "$dev" -c1 -W1 "$gw" >/dev/null 2>&1 || return 1

  # Salida a internet usando el gateway
  for ipt in "${TEST_IPS[@]}"; do
    ip -4 route replace "$ipt" via "$gw" dev "$dev" >/dev/null 2>&1
    ping -I "$dev" -c1 -W1 "$ipt" >/dev/null 2>&1 && return 0
  done

  return 1
}

# ---- NUEVO: cálculo de pesos desde bandwidth.conf ----
read_bandwidth_weights() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  W1=1
  W2=1

  # Defaults por si no hay archivo
  local BW1=1000
  local BW2=1000

  if [[ -f "$BW_FILE" ]]; then
    while IFS=',' read -r ISP UP DW; do
      # limpiar espacios
      ISP="$(echo "$ISP" | tr -d '[:space:]')"
      UP="$(echo "$UP" | tr -d '[:space:]')"
      DW="$(echo "$DW" | tr -d '[:space:]')"
      [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue

      local TOTAL=0
      # Maneja posibles vacíos con 0
      [[ -n "$UP" ]] && TOTAL=$((TOTAL + UP))
      [[ -n "$DW" ]] && TOTAL=$((TOTAL + DW))

      case "$ISP" in
        ISP1) BW1=$(( TOTAL > 0 ? TOTAL : 1000 )) ;;
        ISP2) BW2=$(( TOTAL > 0 ? TOTAL : 1000 )) ;;
      esac
    done < "$BW_FILE"
  else
    log "⚠️ No se encontró $BW_FILE, usando pesos 1:1"
  fi

  # Evitar cero y normalizar
  local MIN_BW=$(( BW1 < BW2 ? BW1 : BW2 ))
  [[ $MIN_BW -lt 1 ]] && MIN_BW=1

  W1=$(( BW1 / MIN_BW ))
  W2=$(( BW2 / MIN_BW ))
  [[ $W1 -lt 1 ]] && W1=1
  [[ $W2 -lt 1 ]] && W2=1

  # Cap superior razonable para evitar warnings (kernel permite hasta 256)
  [[ $W1 -gt 256 ]] && W1=256
  [[ $W2 -gt 256 ]] && W2=256

  log "📊 Pesos (según bandwidth.conf: BW1=$BW1 BW2=$BW2) → ISP1=$W1 ISP2=$W2"
}

apply_multipath() {
  # Calcula pesos antes de aplicar multipath
  read_bandwidth_weights

  ip -4 route replace default \
    nexthop via "$FIRST_GATEWAY" dev "$FIRST_DEV" weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2"

  nat_both
  flush_cache
  clear_conntrack
  log "✅ Multipath aplicado entre $FIRST_DEV y $SECOND_DEV (probabilidad proporcional al ancho de banda)"
}

force_default() {
  local gw="$1" dev="$2"
  ip -4 route replace default via "$gw" dev "$dev"
  nat_only "$dev"
  flush_cache
  clear_conntrack
  log "⚙️ Failover → Ruta forzada a $dev ($gw) y NAT actualizado"
}

# Estados iniciales
ISP1_STATE=INIT
ISP2_STATE=INIT
PREV_STATE="INIT-INIT"
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0; ISP2_OKS=0

log "🚀 Balanceador iniciado"
log "   🟦 ISP1: $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2: $SECOND_DEV ($SECOND_GATEWAY)"

while true; do
  # ISP1
  if link_up "$FIRST_DEV" && ping_test "$FIRST_DEV"; then
    ((ISP1_OKS++)); ISP1_FAILS=0
    if [[ "$ISP1_STATE" != "UP" && $ISP1_OKS -ge $RECOVER_THRESH ]]; then
      ISP1_STATE=UP
      log "🔁 ISP1 RECUPERADO ($ISP1_OKS verificaciones OK)"
    fi
  else
    ((ISP1_FAILS++)); ISP1_OKS=0
    if [[ "$ISP1_STATE" != "DOWN" && $ISP1_FAILS -ge $FAIL_THRESH ]]; then
      ISP1_STATE=DOWN
      log "❌ ISP1 CAÍDO ($ISP1_FAILS fallos consecutivos)"
    fi
  fi

  # ISP2
  if link_up "$SECOND_DEV" && ping_test "$SECOND_DEV"; then
    ((ISP2_OKS++)); ISP2_FAILS=0
    if [[ "$ISP2_STATE" != "UP" && $ISP2_OKS -ge $RECOVER_THRESH ]]; then
      ISP2_STATE=UP
      log "🔁 ISP2 RECUPERADO ($ISP2_OKS verificaciones OK)"
    fi
  else
    ((ISP2_FAILS++)); ISP2_OKS=0
    if [[ "$ISP2_STATE" != "DOWN" && $ISP2_FAILS -ge $FAIL_THRESH ]]; then
      ISP2_STATE=DOWN
      log "❌ ISP2 CAÍDO ($ISP2_FAILS fallos consecutivos)"
    fi
  fi

  CURRENT_STATE="$ISP1_STATE-$ISP2_STATE"

  if [[ "$CURRENT_STATE" != "$PREV_STATE" ]]; then
    log "📡 Cambio de estado: $PREV_STATE → $CURRENT_STATE"

    case "$CURRENT_STATE" in
      UP-UP)
        # Ambos arriba → multipath con pesos por bandwidth.conf
        apply_multipath
        ;;
      UP-DOWN)
        # Solo ISP1 → ruta forzada por ISP1
        force_default "$FIRST_GATEWAY" "$FIRST_DEV"
        ;;
      DOWN-UP)
        # Solo ISP2 → ruta forzada por ISP2
        force_default "$SECOND_GATEWAY" "$SECOND_DEV"
        ;;
      DOWN-DOWN)
        # Ninguno disponible
        ip -4 route del default 2>/dev/null || true
        flush_cache
        clear_conntrack
        log "⚠️ Sin rutas disponibles - Ambos ISPs caídos"
        ;;
    esac
    PREV_STATE="$CURRENT_STATE"
  fi

  sleep "$CHECK_INTERVAL"
done