#!/bin/bash
set -uo pipefail
LOG_FILE=”/home/debian/Redes2ProyectoFinal/load_balancer/load-balancer.log”
: > “$LOG_FILE”
exec > >(stdbuf -oL -eL tee -a “$LOG_FILE”) 2>&1

SCRIPTDIR=”$(cd “$(dirname “$0”)” && pwd)”
CFG_DIR=”$SCRIPTDIR/config”
source “$CFG_DIR/vars.conf”

CHECK_INTERVAL=2
FAIL_THRESH=2
RECOVER_THRESH=2
TEST_IPS=(“8.8.8.8” “1.1.1.1”)
LOG_TAG=“load-balancer”

log() { echo “$(date ‘+%F %T’) $*”; logger -t “$LOG_TAG” “$*”; }
flush_cache() { ip route flush cache >/dev/null 2>&1 || true; }
link_up() { [[ “$(cat /sys/class/net/$1/operstate 2>/dev/null)” == “up” ]]; }

ping_test() {
local dev=”$1”
for ip in “${TEST_IPS[@]}”; do
ping -I “$dev” -c1 -W1 “$ip” >/dev/null 2>&1 && return 0
done
return 1
}

apply_multipath() {

# Eliminar ruta default anterior

ip route del default >/dev/null 2>&1 || true

# Aplicar multipath

ip route add default   
nexthop via “$FIRST_GATEWAY” dev “$FIRST_DEV” weight 1   
nexthop via “$SECOND_GATEWAY” dev “$SECOND_DEV” weight 1

flush_cache

# Configurar NAT para ambas interfaces

iptables -t nat -D POSTROUTING -o “$FIRST_DEV” -j MASQUERADE 2>/dev/null || true
iptables -t nat -D POSTROUTING -o “$SECOND_DEV” -j MASQUERADE 2>/dev/null || true
iptables -t nat -A POSTROUTING -o “$FIRST_DEV” -j MASQUERADE
iptables -t nat -A POSTROUTING -o “$SECOND_DEV” -j MASQUERADE

log “✅ Multipath aplicado entre $FIRST_DEV y $SECOND_DEV”
}

force_default() {
local gw=”$1” dev=”$2”

# Eliminar ruta default anterior

ip route del default >/dev/null 2>&1 || true

# Agregar nueva ruta simple

ip route add default via “$gw” dev “$dev”

flush_cache

# Actualizar NAT solo para la interfaz activa

iptables -t nat -D POSTROUTING -o “$FIRST_DEV” -j MASQUERADE 2>/dev/null || true
iptables -t nat -D POSTROUTING -o “$SECOND_DEV” -j MASQUERADE 2>/dev/null || true
iptables -t nat -A POSTROUTING -o “$dev” -j MASQUERADE

log “⚙️ Failover → Ruta forzada a $dev ($gw) y NAT actualizado”
}

cleanup_routes() {

# Eliminar solo la ruta default, mantener las demás

ip route del default >/dev/null 2>&1 || true
flush_cache
log “🧹 Rutas limpiadas”
}

# Estados iniciales

ISP1_STATE=INIT
ISP2_STATE=INIT
PREV_STATE=“INIT-INIT”
ISP1_FAILS=0; ISP2_FAILS=0
ISP1_OKS=0; ISP2_OKS=0

log “🚀 Balanceador iniciado”
log “   🟦 ISP1: $FIRST_DEV ($FIRST_GATEWAY)”
log “   🟩 ISP2: $SECOND_DEV ($SECOND_GATEWAY)”

# Bucle principal

while true; do

# Chequear ISP1

if link_up “$FIRST_DEV” && ping_test “$FIRST_DEV”; then
((ISP1_OKS++)); ISP1_FAILS=0
[[ “$ISP1_STATE” != “UP” && $ISP1_OKS -ge $RECOVER_THRESH ]] && {
ISP1_STATE=UP
log “🔁 ISP1 RECUPERADO ($ISP1_OKS verificaciones OK)”
}
else
((ISP1_FAILS++)); ISP1_OKS=0
[[ “$ISP1_STATE” != “DOWN” && $ISP1_FAILS -ge $FAIL_THRESH ]] && {
ISP1_STATE=DOWN
log “❌ ISP1 CAÍDO ($ISP1_FAILS fallos consecutivos)”
}
fi

# Chequear ISP2

if link_up “$SECOND_DEV” && ping_test “$SECOND_DEV”; then
((ISP2_OKS++)); ISP2_FAILS=0
[[ “$ISP2_STATE” != “UP” && $ISP2_OKS -ge $RECOVER_THRESH ]] && {
ISP2_STATE=UP
log “🔁 ISP2 RECUPERADO ($ISP2_OKS verificaciones OK)”
}
else
((ISP2_FAILS++)); ISP2_OKS=0
[[ “$ISP2_STATE” != “DOWN” && $ISP2_FAILS -ge $FAIL_THRESH ]] && {
ISP2_STATE=DOWN
log “❌ ISP2 CAÍDO ($ISP2_FAILS fallos consecutivos)”
}
fi

# Determinar estado actual

CURRENT_STATE=”$ISP1_STATE-$ISP2_STATE”

# Solo aplicar cambios si el estado cambió

if [[ “$CURRENT_STATE” != “$PREV_STATE” ]]; then
log “📊 Cambio de estado: $PREV_STATE → $CURRENT_STATE”

```
case "$CURRENT_STATE" in
  UP-UP)
    cleanup_routes
    apply_multipath
    ;;
  UP-DOWN)
    cleanup_routes
    force_default "$FIRST_GATEWAY" "$FIRST_DEV"
    ;;
  DOWN-UP)
    cleanup_routes
    force_default "$SECOND_GATEWAY" "$SECOND_DEV"
    ;;
  DOWN-DOWN)
    cleanup_routes
    log "⚠️ Sin rutas disponibles - Ambos ISPs caídos"
    ;;
esac

PREV_STATE="$CURRENT_STATE"
```

fi

sleep “$CHECK_INTERVAL”
done