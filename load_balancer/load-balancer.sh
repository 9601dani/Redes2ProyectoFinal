#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

RUN_DIR="/run/lb"
LOCK_FILE="/run/lb/failover.lock"
LOG_TAG="load-balancer"

# ── no dobles instancias
exec 9>"$LOCK_FILE"
flock -n 9 || { echo "Ya existe una instancia del failover"; exit 0; }

# ── parámetros de monitoreo
CHECK_INTERVAL=1
FAIL_THRESH=2
RECOVER_THRESH=2
TEST_IPS=("8.8.8.8" "1.1.1.1" "9.9.9.9")

log() { logger -t "$LOG_TAG" -- "$*"; }

# ── pesos desde bandwidth.conf
get_weights() {
  local bw1 bw2 total
  bw1=$(grep -E '^ISP1' "$CFG_DIR/bandwidth.conf" | awk -F',' '{gsub(/ /,"");print $2}')
  bw2=$(grep -E '^ISP2' "$CFG_DIR/bandwidth.conf" | awk -F',' '{gsub(/ /,"");print $2}')
  total=$((bw1 + bw2))
  W1=$(( (bw1 * 100) / total )); [[ $W1 -lt 1 ]] && W1=1
  W2=$(( (bw2 * 100) / total )); [[ $W2 -lt 1 ]] && W2=1
}

link_up() { [[ "$(cat /sys/class/net/$1/operstate 2>/dev/null)" == "up" ]]; }
ping_gw() { ping -I "$2" -c1 -W1 "$1" >/dev/null 2>&1; }
ping_inet() { local d; for d in "${TEST_IPS[@]}"; do ping -I "$1" -c1 -W1 "$d" >/dev/null 2>&1 && return 0; done; return 1; }
flush_neigh() { ip neigh flush dev "$1" >/dev/null 2>&1 || true; }

apply_multipath() {
  ip route replace default \
    nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2"
}

force_default() { ip route replace default via "$1" dev "$2"; }

# ── reconstruir ip rule según modo
# MODO: BOTH | ONLY_ISP1 | ONLY_ISP2
rebuild_ip_rules() {
  local MODE="$1" m
  # limpia nuestro rango de prioridades (marcas 50..300 + 220/221)
  for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done

  if [[ "$MODE" == "BOTH" ]]; then
    # marks originales a sus tablas
    while read -r m; do [[ -n "$m" ]] && ip rule add fwmark "$m" table 1 priority "$m"; done < "$RUN_DIR/marks_isp1"
    while read -r m; do [[ -n "$m" ]] && ip rule add fwmark "$m" table 2 priority "$m"; done < "$RUN_DIR/marks_isp2"

  elif [[ "$MODE" == "ONLY_ISP1" ]]; then
    # TODO ISP1
    while read -r m; do [[ -n "$m" ]] && ip rule add fwmark "$m" table 1 priority "$m"; done < "$RUN_DIR/marks_isp1"
    while read -r m; do [[ -n "$m" ]] && ip rule add fwmark "$m" table 1 priority "$m"; done < "$RUN_DIR/marks_isp2"

  else # ONLY_ISP2
    while read -r m; do [[ -n "$m" ]] && ip rule add fwmark "$m" table 2 priority "$m"; done < "$RUN_DIR/marks_isp1"
    while read -r m; do [[ -n "$m" ]] && ip rule add fwmark "$m" table 2 priority "$m"; done < "$RUN_DIR/marks_isp2"
  fi
}

probe_path() {  # dev gw  -> echo UP/DOWN
  local dev="$1" gw="$2"
  link_up "$dev" && ping_gw "$gw" "$dev" && ping_inet "$dev" && { echo UP; return; }
  echo DOWN
}

FIRST_FAILS=0; SECOND_FAILS=0
FIRST_OKS=0;   SECOND_OKS=0
STATE1=INIT;   STATE2=INIT

log "Failover daemon iniciado (checks: link+gw+internet)."

while true; do
  S1=$(probe_path "$FIRST_DEV" "$FIRST_GATEWAY")
  S2=$(probe_path "$SECOND_DEV" "$SECOND_GATEWAY")

  # Histéresis ISP1
  if [[ "$S1" == "UP" ]]; then
    FIRST_OKS=$((FIRST_OKS+1)); FIRST_FAILS=0
    if [[ "$STATE1" != "UP" && $FIRST_OKS -ge $RECOVER_THRESH ]]; then
      STATE1=UP; log "ISP1 ($FIRST_DEV) RECOVER."
    fi
  else
    FIRST_FAILS=$((FIRST_FAILS+1)); FIRST_OKS=0
    if [[ "$STATE1" != "DOWN" && $FIRST_FAILS -ge $FAIL_THRESH ]]; then
      STATE1=DOWN; log "ISP1 ($FIRST_DEV) DOWN."
    fi
  fi

  # Histéresis ISP2
  if [[ "$S2" == "UP" ]]; then
    SECOND_OKS=$((SECOND_OKS+1)); SECOND_FAILS=0
    if [[ "$STATE2" != "UP" && $SECOND_OKS -ge $RECOVER_THRESH ]]; then
      STATE2=UP; log "ISP2 ($SECOND_DEV) RECOVER."
    fi
  else
    SECOND_FAILS=$((SECOND_FAILS+1)); SECOND_OKS=0
    if [[ "$STATE2" != "DOWN" && $SECOND_FAILS -ge $FAIL_THRESH ]]; then
      STATE2=DOWN; log "ISP2 ($SECOND_DEV) DOWN."
    fi
  fi

  # Decisión
  get_weights
  if [[ "$STATE1" == "UP" && "$STATE2" == "UP" ]]; then
    rebuild_ip_rules BOTH
    apply_multipath
  elif [[ "$STATE1" == "UP" && "$STATE2" == "DOWN" ]]; then
    rebuild_ip_rules ONLY_ISP1
    force_default "$FIRST_GATEWAY" "$FIRST_DEV"
    flush_neigh "$SECOND_DEV"
  elif [[ "$STATE1" == "DOWN" && "$STATE2" == "UP" ]]; then
    rebuild_ip_rules ONLY_ISP2
    force_default "$SECOND_GATEWAY" "$SECOND_DEV"
    flush_neigh "$FIRST_DEV"
  else
    # ambos caídos
    rebuild_ip_rules BOTH  # mantener layout, no hay salida
  fi

  sleep "$CHECK_INTERVAL"
done