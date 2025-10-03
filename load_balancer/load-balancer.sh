#!/bin/bash
set -euo pipefail
SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPTDIR/config/vars.conf"

# ──────────────────────────────────────────────────────────────
# Parámetros ajustables
# ──────────────────────────────────────────────────────────────
CHECK_INTERVAL=1             # seg entre chequeos
FAIL_THRESH=2                # fallos consecutivos para marcar DOWN
RECOVER_THRESH=2             # aciertos consecutivos para marcar UP
TEST_IPS=("8.8.8.8" "1.1.1.1" "9.9.9.9")   # destinos para prueba de Internet

LOG_TAG="load-balancer"

# ──────────────────────────────────────────────────────────────
# Leer pesos desde bandwidth.conf
# ──────────────────────────────────────────────────────────────
get_weights() {
  local bw1 bw2 total
  bw1=$(grep -E '^ISP1' "$SCRIPTDIR/config/bandwidth.conf" | awk -F',' '{gsub(/ /,"");print $2}')
  bw2=$(grep -E '^ISP2' "$SCRIPTDIR/config/bandwidth.conf" | awk -F',' '{gsub(/ /,"");print $2}')
  [[ -z "${bw1:-}" || -z "${bw2:-}" ]] && { echo "bandwidth.conf inválido" >&2; exit 1; }
  total=$((bw1 + bw2))
  W1=$(( (bw1 * 100) / total )); [[ $W1 -lt 1 ]] && W1=1
  W2=$(( (bw2 * 100) / total )); [[ $W2 -lt 1 ]] && W2=1
}

# ──────────────────────────────────────────────────────────────
# Helpers
# ──────────────────────────────────────────────────────────────
log() { logger -t "$LOG_TAG" -- "$*"; }

link_is_up() {  # 0=up, 1=down
  local dev="$1"
  [[ "$(cat "/sys/class/net/$dev/operstate" 2>/dev/null)" == "up" ]]
}

ping_gw() {     # 0=ok, 1=fail
  local gw="$1" dev="$2"
  ping -I "$dev" -c1 -W1 "$gw" >/dev/null 2>&1
}

ping_inet() {   # 0=ok si alguna IP responde
  local dev="$1" ip
  for ip in "${TEST_IPS[@]}"; do
    if ping -I "$dev" -c1 -W1 "$ip" >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

flush_neigh() { ip neigh flush dev "$1" >/dev/null 2>&1 || true; }

update_table_default() {  # table, gw, dev
  ip route replace default via "$2" dev "$3" table "$1"
}

apply_multipath() {
  ip route replace default \
    nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight "$W1" \
    nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight "$W2"
}

force_default() { # gw, dev
  ip route replace default via "$1" dev "$2"
}

# ──────────────────────────────────────────────────────────────
# Estado con histéresis
# ──────────────────────────────────────────────────────────────
declare -A FAILS OKS STATE
# STATE[x]=UP|DOWN  (x in {1,2})
STATE[1]="INIT"; STATE[2]="INIT"
FAILS[1]=0; FAILS[2]=0
OKS[1]=0;   OKS[2]=0

probe_path() {  # idx dev gw -> sets STATE temp result in RET (UP/DOWN)
  local idx="$1" dev="$2" gw="$3"

  # 1) Enlace
  if ! link_is_up "$dev"; then
    RET="DOWN"; return
  fi
  # 2) Gateway
  if ! ping_gw "$gw" "$dev"; then
    RET="DOWN"; return
  fi
  # 3) Internet
  if ! ping_inet "$dev"; then
    RET="DOWN"; return
  fi

  RET="UP"
}

apply_decision() {
  get_weights

  local up1=0 up2=0
  [[ "${STATE[1]}" == "UP" ]] && up1=1
  [[ "${STATE[2]}" == "UP" ]] && up2=1

  if [[ $up1 -eq 1 && $up2 -eq 1 ]]; then
    # Ambos OK → tablas apuntan a su ISP y default multipath con pesos
    update_table_default 1 "$FIRST_GATEWAY"  "$FIRST_DEV"
    update_table_default 2 "$SECOND_GATEWAY" "$SECOND_DEV"
    apply_multipath
    log "ISPs OK. Multipath: $FIRST_DEV($W1) / $SECOND_DEV($W2)"

  elif [[ $up1 -eq 1 && $up2 -eq 0 ]]; then
    # Solo ISP1
    update_table_default 1 "$FIRST_GATEWAY" "$FIRST_DEV"
    update_table_default 2 "$FIRST_GATEWAY" "$FIRST_DEV"   # reglas que apunten a ISP2 también salen por ISP1
    force_default "$FIRST_GATEWAY" "$FIRST_DEV"
    flush_neigh "$SECOND_DEV"
    log "Failover -> ISP1 ($FIRST_DEV). ISP2 DOWN."

  elif [[ $up1 -eq 0 && $up2 -eq 1 ]]; then
    # Solo ISP2
    update_table_default 1 "$SECOND_GATEWAY" "$SECOND_DEV"
    update_table_default 2 "$SECOND_GATEWAY" "$SECOND_DEV"
    force_default "$SECOND_GATEWAY" "$SECOND_DEV"
    flush_neigh "$FIRST_DEV"
    log "Failover -> ISP2 ($SECOND_DEV). ISP1 DOWN."

  else
    # Ninguno disponible
    log "ALERTA: Ningún ISP disponible (link/gateway/internet)."
    # (opcional) eliminar default para que falle rápido:
    # ip route del default 2>/dev/null || true
  fi
}

# ──────────────────────────────────────────────────────────────
# Bucle principal
# ──────────────────────────────────────────────────────────────
log "Monitor de failover iniciado. Probes: link + gw + internet (${TEST_IPS[*]})."

while true; do
  # ISP1
  probe_path 1 "$FIRST_DEV" "$FIRST_GATEWAY"
  if [[ "$RET" == "UP" ]]; then
    OKS[1]=$((OKS[1]+1)); FAILS[1]=0
    if [[ "${STATE[1]}" != "UP" && ${OKS[1]} -ge ${RECOVER_THRESH} ]]; then
      STATE[1]="UP"; log "ISP1 ($FIRST_DEV) RECOVER."
      apply_decision
    fi
  else
    FAILS[1]=$((FAILS[1]+1)); OKS[1]=0
    if [[ "${STATE[1]}" != "DOWN" && ${FAILS[1]} -ge ${FAIL_THRESH} ]]; then
      STATE[1]="DOWN"; log "ISP1 ($FIRST_DEV) DOWN."
      apply_decision
    fi
  fi

  # ISP2
  probe_path 2 "$SECOND_DEV" "$SECOND_GATEWAY"
  if [[ "$RET" == "UP" ]]; then
    OKS[2]=$((OKS[2]+1)); FAILS[2]=0
    if [[ "${STATE[2]}" != "UP" && ${OKS[2]} -ge ${RECOVER_THRESH} ]]; then
      STATE[2]="UP"; log "ISP2 ($SECOND_DEV) RECOVER."
      apply_decision
    fi
  else
    FAILS[2]=$((FAILS[2]+1)); OKS[2]=0
    if [[ "${STATE[2]}" != "DOWN" && ${FAILS[2]} -ge ${FAIL_THRESH} ]]; then
      STATE[2]="DOWN"; log "ISP2 ($SECOND_DEV) DOWN."
      apply_decision
    fi
  fi

  sleep "$CHECK_INTERVAL"
done