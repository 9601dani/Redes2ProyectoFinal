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
  ip neigh flush all >/dev/null 2>&1 || true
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

ping_test() {
  local dev="$1"
  local gw; gw="$(get_gw_for_dev "$dev")"

  ip -4 route replace "$gw" dev "$dev" scope link >/dev/null 2>&1
  ping -I "$dev" -c1 -W1 "$gw" >/dev/null 2>&1 || return 1

  for ipt in "${TEST_IPS[@]}"; do
    ip -4 route replace "$ipt" via "$gw" dev "$dev" >/dev/null 2>&1
    ping -I "$dev" -c1 -W1 "$ipt" >/dev/null 2>&1 && return 0
  done

  return 1
}

# ============================
# ⚖️ Cálculo de pesos dinámicos extendido
# ============================
get_dynamic_weights() {
  local bw_file="$CFG_DIR/bandwidth.conf"
  local up1=512 up2=512

  if [[ -f "$bw_file" ]]; then
    while IFS=',' read -r ISP UP DW; do
      ISP="$(echo "$ISP" | tr -d '[:space:]')"
      UP="$(echo "$UP" | tr -d '[:space:]')"
      [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue
      case "$ISP" in
        ISP1) up1=$UP ;;
        ISP2) up2=$UP ;;
      esac
    done < "$bw_file"
  fi

  # Calcular pesos proporcionales
  local sum=$((up1 + up2))
  [[ $sum -eq 0 ]] && sum=1
  local w1=$(( (up1 * 10) / sum ))
  local w2=$(( (up2 * 10) / sum ))
  [[ $w1 -lt 1 ]] && w1=1
  [[ $w2 -lt 1 ]] && w2=1

  # Log (solo a stderr, no a stdout)
  {
    echo "$(date '+%F %T') 📏 Ancho de banda leído: ISP1=${up1}kbps ISP2=${up2}kbps"
    local bars1=$(printf "%${w1}s" | tr ' ' '█')
    local bars2=$(printf "%${w2}s" | tr ' ' '█')
    echo "$(date '+%F %T') ⚖️ Pesos dinámicos → ISP1=$w1 ${bars1} | ISP2=$w2 ${bars2}"
  } >&2

  # Solo devolver los valores crudos para read
  echo "$w1 $w2"
}

# ============================
# 🚦 Aplicar multipath con validación y log extendido
# ============================
apply_multipath() {
  read W1 W2 <<<"$(get_dynamic_weights)"

  # Evitar pesos nulos o inválidos
  [[ -z "$W1" || -z "$W2" || "$W1" -le 0 || "$W2" -le 0 ]] && {
    log "⚠️ Pesos inválidos detectados (W1=$W1, W2=$W2). Se omite actualización de rutas."
    return
  }

  if ip -4 route replace default \
    nexthop via "$FIRST_GATEWAY" dev "$FIRST_DEV" weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2" 2>/tmp/ip_error.log; then

    nat_both
    flush_cache
    clear_conntrack

    local bw_file="$CFG_DIR/bandwidth.conf"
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

    log "✅ Multipath aplicado correctamente entre $FIRST_DEV y $SECOND_DEV"
    log "📊 Pesos actuales → W1=$W1 W2=$W2"
    log "📈 Ancho de banda leído: ISP1=${up1}kbps↑/${dw1}kbps↓ ISP2=${up2}kbps↑/${dw2}kbps↓"

    # 🖥️ Monitor visual directo en consola
    echo -e "\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo -e "🛰️  ESTADO DE RUTEO Y PESOS DINÁMICOS"
    echo -e "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    printf "🟦 ISP1 %-8s | %5skbps↑ / %5skbps↓ | Peso: %-2s\n" "$FIRST_DEV" "$up1" "$dw1" "$W1"
    printf "🟩 ISP2 %-8s | %5skbps↑ / %5skbps↓ | Peso: %-2s\n" "$SECOND_DEV" "$up2" "$dw2" "$W2"
    echo -e "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n"

  else
    local err
    err=$(cat /tmp/ip_error.log)
    log "⚠️ Error al aplicar multipath → $err"
    log "🛑 No se pudo actualizar la ruta con los pesos (W1=$W1, W2=$W2)"
  fi
}

force_default() {
  local gw="$1" dev="$2"
  ip -4 route replace default via "$gw" dev "$dev"
  nat_only "$dev"
  flush_cache
  clear_conntrack
  log "⚙️ Failover → Ruta forzada a $dev ($gw) y NAT actualizado"
}

# ============================
# 🏁 Estados iniciales
# ============================
ISP1_STATE=INIT
ISP2_STATE=INIT
PREV_STATE="INIT-INIT"
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0; ISP2_OKS=0
LAST_BW_HASH=""

log "🚀 Balanceador iniciado"
log "   🟦 ISP1: $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2: $SECOND_DEV ($SECOND_GATEWAY)"

# ============================
# 🔁 Bucle principal
# ============================
while true; do
  # Monitorear cambios en bandwidth.conf
  if [[ -f "$CFG_DIR/bandwidth.conf" ]]; then
    CURRENT_BW_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" | awk '{print $1}')
    if [[ "$CURRENT_BW_HASH" != "$LAST_BW_HASH" && -n "$CURRENT_BW_HASH" ]]; then
      log "[WATCH] 🔁 Cambio detectado en bandwidth.conf, recalculando pesos..."
      apply_multipath
      LAST_BW_HASH="$CURRENT_BW_HASH"
    fi
  fi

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
    log "📊 Cambio de estado: $PREV_STATE → $CURRENT_STATE"

    case "$CURRENT_STATE" in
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