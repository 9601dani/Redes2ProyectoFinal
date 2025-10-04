#!/bin/bash
set -euo pipefail

# === CONFIGURACIÓN DE LOG ===
LOG_FILE="/home/debian/Redes2ProyectoFinal/load_balancer/load-balancer.log"
: > "$LOG_FILE"   # limpia el log cada vez que inicia
exec > >(tee -a "$LOG_FILE") 2>&1

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

# === DIRECTORIOS Y BLOQUEO ===
RUN_DIR="/run/lb"
LOCK_FILE="$RUN_DIR/failover.lock"

# Crear carpeta de ejecución si no existe
if [[ ! -d "$RUN_DIR" ]]; then
  sudo mkdir -p "$RUN_DIR"
fi
sudo chown root:root "$RUN_DIR"
sudo chmod 777 "$RUN_DIR"

# Prevenir instancias duplicadas
exec 9>"$LOCK_FILE"
flock -n 9 || { echo "[LB] Ya existe una instancia del balanceador en ejecución."; exit 0; }

# Limpiar marcas previas
: > "$RUN_DIR/marks_isp1"
: > "$RUN_DIR/marks_isp2"

# === PARÁMETROS PRINCIPALES ===
LOG_TAG="load-balancer"
CHECK_INTERVAL=3
FAIL_THRESH=3
RECOVER_THRESH=2
TEST_IPS=("8.8.8.8" "1.1.1.1" "9.9.9.9")

log() { 
  echo "$(date '+%F %T') $*" | tee -a "$LOG_FILE"
  logger -t "$LOG_TAG" "$*"
}

# === FUNCIONES DE ESTADO ===
get_weights() {
  local bw1 bw2 total
  bw1=$(awk -F',' '/^ISP1/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf")
  bw2=$(awk -F',' '/^ISP2/ {gsub(/ /,""); print $2}' "$CFG_DIR/bandwidth.conf")
  total=$((bw1 + bw2))
  W1=$(( (bw1 * 100) / total )); [[ $W1 -lt 1 ]] && W1=1
  W2=$(( (bw2 * 100) / total )); [[ $W2 -lt 1 ]] && W2=1
}

link_up() { [[ "$(cat /sys/class/net/$1/operstate 2>/dev/null)" == "up" ]]; }
ping_gw() { ping -I "$2" -c1 -W1 "$1" >/dev/null 2>&1; }
ping_inet() { for d in "${TEST_IPS[@]}"; do ping -I "$1" -c1 -W1 "$d" >/dev/null 2>&1 && return 0; done; return 1; }
flush_neigh() { ip neigh flush dev "$1" >/dev/null 2>&1 || true; }

apply_multipath() {
  ip route replace default \
    nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2"
  log "✅ Ruta multipath aplicada: $FIRST_DEV/$SECOND_DEV pesos $W1/$W2"
}

force_default() {
  ip route replace default via "$1" dev "$2"
  log "⚙️ Ruta forzada a $2 ($1)"
}

probe_path() {
  local dev="$1" gw="$2"
  link_up "$dev" && ping_gw "$gw" "$dev" && ping_inet "$dev" && echo UP || echo DOWN
}

# === ESTADO INICIAL ===
FIRST_STATE=INIT
SECOND_STATE=INIT
FIRST_FAILS=0; SECOND_FAILS=0
FIRST_OKS=0; SECOND_OKS=0

get_weights

log "🚀 Balanceador iniciado. Monitoreando:"
log "   🟦 ISP1 → $FIRST_DEV ($FIRST_GATEWAY)"
log "   🟩 ISP2 → $SECOND_DEV ($SECOND_GATEWAY)"

# === LOOP PRINCIPAL ===
while true; do
  S1=$(probe_path "$FIRST_DEV" "$FIRST_GATEWAY")
  S2=$(probe_path "$SECOND_DEV" "$SECOND_GATEWAY")

  # === HISTÉRESIS ISP1 ===
  if [[ "$S1" == "UP" ]]; then
    ((FIRST_OKS++)); FIRST_FAILS=0
    if [[ "$FIRST_STATE" != "UP" && $FIRST_OKS -ge $RECOVER_THRESH ]]; then
      FIRST_STATE="UP"
      log "🔁 ISP1 ($FIRST_DEV) RECUPERADO"
    fi
  else
    ((FIRST_FAILS++)); FIRST_OKS=0
    if [[ "$FIRST_STATE" != "DOWN" && $FIRST_FAILS -ge $FAIL_THRESH ]]; then
      FIRST_STATE="DOWN"
      log "❌ ISP1 ($FIRST_DEV) CAÍDO"
    fi
  fi

  # === HISTÉRESIS ISP2 ===
  if [[ "$S2" == "UP" ]]; then
    ((SECOND_OKS++)); SECOND_FAILS=0
    if [[ "$SECOND_STATE" != "UP" && $SECOND_OKS -ge $RECOVER_THRESH ]]; then
      SECOND_STATE="UP"
      log "🔁 ISP2 ($SECOND_DEV) RECUPERADO"
    fi
  else
    ((SECOND_FAILS++)); SECOND_OKS=0
    if [[ "$SECOND_STATE" != "DOWN" && $SECOND_FAILS -ge $FAIL_THRESH ]]; then
      SECOND_STATE="DOWN"
      log "❌ ISP2 ($SECOND_DEV) CAÍDO"
    fi
  fi

  # === DECISIÓN DE RUTA ===
  case "$FIRST_STATE-$SECOND_STATE" in
    UP-UP)
      apply_multipath
      ;;
    UP-DOWN)
      force_default "$FIRST_GATEWAY" "$FIRST_DEV"
      flush_neigh "$SECOND_DEV"
      ;;
    DOWN-UP)
      force_default "$SECOND_GATEWAY" "$SECOND_DEV"
      flush_neigh "$FIRST_DEV"
      ;;
    DOWN-DOWN)
      ip route del default 2>/dev/null || true
      log "⚠️ Ambos ISPs caídos — sin ruta default."
      ;;
  esac

  sleep "$CHECK_INTERVAL"
done