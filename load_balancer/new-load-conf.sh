#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

# =============================
# REDIRIGIR TODO AL MISMO LOG
# =============================
LOG_FILE="/home/debian/Redes2ProyectoFinal/load_balancer/load-balancer.log"
exec >> "$LOG_FILE" 2>&1

log() {
  echo "$(date '+%F %T') [LB-CONFIG] $*"
  logger -t "lb-config" "$*"
}

[[ $EUID -ne 0 ]] && { log "❌ No se ha ejecutado como root"; exit 1; }

RUN_DIR="/run/lb"
mkdir -p "$RUN_DIR"
: > "$RUN_DIR/marks_isp1"
: > "$RUN_DIR/marks_isp2"

log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "INICIANDO CONFIGURACIÓN DEL BALANCEADOR"
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# =============================
# CONFIGURACIÓN DE INTERFACES
# =============================
log "Configurando interfaces de red..."
ip addr show dev "$FIRST_DEV"  | grep -q "${FIRST_IP}"  || ip addr add "${FIRST_IP}"  dev "$FIRST_DEV"
ip addr show dev "$SECOND_DEV" | grep -q "${SECOND_IP}" || ip addr add "${SECOND_IP}" dev "$SECOND_DEV"
ip addr show dev "$LAN_DEV"    | grep -q "${LAN_IP}"    || ip addr add "${LAN_IP}"    dev "$LAN_DEV"
ip link set "$FIRST_DEV"  up
ip link set "$SECOND_DEV" up
ip link set "$LAN_DEV"    up

sysctl -w net.ipv4.ip_forward=1 >/dev/null
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done

log "Interfaces configuradas correctamente"
log "   - WAN1 ($FIRST_DEV): $FIRST_IP"
log "   - WAN2 ($SECOND_DEV): $SECOND_IP"
log "   - LAN ($LAN_DEV): $LAN_IP"

# =============================
# TABLAS DE RUTEO
# =============================
FIRST_TABLE=1; SECOND_TABLE=2
log "Configurando tablas de ruteo..."

grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true
ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

log "Tablas de ruteo configuradas (ISP1=tabla $FIRST_TABLE, ISP2=tabla $SECOND_TABLE)"

# =============================
# ELIMINAR RUTA DEFAULT (sin multipath)
# =============================
log "Eliminando ruta default multipath..."
ip route del default 2>/dev/null || true
log "Ruta default eliminada - Solo ruteo basado en puertos"

# =============================
# LIMPIAR IPTABLES
# =============================
log "Limpiando reglas iptables anteriores..."
iptables -t nat -F POSTROUTING || true
iptables -t mangle -F PREROUTING || true
iptables -t filter -F FORWARD || true
for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done

log "iptables limpiadas"

# =============================
# NAT BÁSICO
# =============================
log "Configurando NAT..."
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE
log "NAT configurado para ambos ISPs"

# =============================
# POLÍTICA DE BLOQUEO POR DEFECTO
# =============================
log "Configurando política de seguridad (bloqueo por defecto)..."

# Permitir tráfico establecido/relacionado
iptables -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# Permitir tráfico desde LAN que tenga marca (reglas válidas)
iptables -t filter -A FORWARD -i "$LAN_DEV" -m mark ! --mark 0 -j ACCEPT

# BLOQUEAR todo lo demás desde LAN y LOGUEAR
iptables -t filter -A FORWARD -i "$LAN_DEV" -j LOG --log-prefix "[LB-BLOCKED] " --log-level 4
iptables -t filter -A FORWARD -i "$LAN_DEV" -j DROP

log "Política de bloqueo configurada"
log " Solo se permite tráfico con puertos definidos en LB_rules.conf"
log "El tráfico bloqueado se registrará con prefijo [LB-BLOCKED]"

# =============================
# PARSER DE LB_rules.conf
# =============================
RULES_FILE="$CFG_DIR/LB_rules.conf"
MARK=60
RULE_COUNT=0

log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "PROCESANDO REGLAS DE RUTEO"
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

while IFS= read -r raw; do
  line="${raw%%#*}"; line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -z "$line" ]] && continue
  
  if [[ "$line" =~ ^([^,[:space:]]+)[[:space:]]*,[[:space:]]*\[([0-9,[:space:]]+)\][[:space:]]*,[[:space:]]*([A-Za-z]+)[[:space:]]*,[[:space:]]*(ISP[12])[[:space:]]*$ ]]; then
    SRC="${BASH_REMATCH[1]}"
    PORTS_RAW="${BASH_REMATCH[2]}"
    PROTO="$(echo "${BASH_REMATCH[3]}" | tr '[:upper:]' '[:lower:]')"
    ISP="${BASH_REMATCH[4]}"
  else
    log "Línea inválida en LB_rules.conf: $line"
    exit 1
  fi
  
  PORTS="$(echo "$PORTS_RAW" | tr -d '[:space:]')"
  
  case "$ISP" in
    ISP1) TABLE=$FIRST_TABLE; ISP_DEV="$FIRST_DEV"; echo "$MARK" >> "$RUN_DIR/marks_isp1" ;;
    ISP2) TABLE=$SECOND_TABLE; ISP_DEV="$SECOND_DEV"; echo "$MARK" >> "$RUN_DIR/marks_isp2" ;;
  esac

  # CRÍTICO: Solo marcar si hay puertos específicos
  if [[ "$PROTO" == "all" ]]; then
    log "ADVERTENCIA: Protocolo 'all' detectado para $SRC"
    log "Esto permitirá TODO el tráfico desde esta IP"
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j MARK --set-mark "$MARK"
  else
    # Marcar solo paquetes con puertos específicos
    iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
  fi

  # Aplicar regla de ruteo
  ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"
  
  RULE_COUNT=$((RULE_COUNT+1))
  log "Regla #$RULE_COUNT: $SRC → puertos[$PORTS] proto[$PROTO] → $ISP ($ISP_DEV) [mark=$MARK]"
  
  MARK=$((MARK+1))
done < "$RULES_FILE"

log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "RESUMEN DE CONFIGURACIÓN"
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "Total de reglas aplicadas: $RULE_COUNT"
log "Modo de operación: PORT-BASED ROUTING"
log "Política por defecto: DENY (bloqueo + log)"
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

# =============================
# VALIDACIÓN DE FORMATO
# =============================
validate_bandwidth_conf() {
  local BW_FILE="$1"
  local line_num=0
  local errors=0
  
  while IFS= read -r raw; do
    ((line_num++))
    line="${raw%%#*}"; line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -z "$line" ]] && continue
    
    # Validar formato: ISP, UP, DW
    if [[ ! "$line" =~ ^(ISP[12])[[:space:]]*,[[:space:]]*([0-9]+)[[:space:]]*,[[:space:]]*([0-9]+)[[:space:]]*$ ]]; then
      log "ERROR en bandwidth.conf línea $line_num: formato inválido"
      log "   → Línea: '$line'"
      log "   → Formato esperado: ISP1, 512, 512"
      ((errors++))
    fi
  done < "$BW_FILE"
  
  return $errors
}

# =============================
# CONTROL DE ANCHO DE BANDA
# =============================
apply_bandwidth_limits() {
  local BW_FILE="$CFG_DIR/bandwidth.conf"
  local TC_BIN="$(command -v tc || echo /usr/sbin/tc)"
  
  if [[ ! -x "$TC_BIN" ]]; then
    log "[TC] Comando tc no encontrado, no se aplicarán límites de ancho de banda"
    return 1
  fi

  # Validar formato antes de aplicar
  if ! validate_bandwidth_conf "$BW_FILE"; then
    log "[TC] bandwidth.conf contiene errores de formato, no se aplicarán cambios"
    return 1
  fi

  log "[TC] Aplicando límites de ancho de banda..."

  # Limpiar configuraciones anteriores
  "$TC_BIN" qdisc del dev "$FIRST_DEV" root 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$SECOND_DEV" root 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$FIRST_DEV" ingress 2>/dev/null || true
  "$TC_BIN" qdisc del dev "$SECOND_DEV" ingress 2>/dev/null || true

  # Leer configuración de bandwidth
  local UP1=0 DW1=0 UP2=0 DW2=0
  local found_isp1=0 found_isp2=0
  
  while IFS=',' read -r ISP UP DW; do
    ISP="$(echo "$ISP" | tr -d '[:space:]')"
    UP="$(echo "$UP" | tr -d '[:space:]')"
    DW="$(echo "$DW" | tr -d '[:space:]')"
    [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue
    case "$ISP" in
      ISP1) UP1=$UP; DW1=$DW; found_isp1=1 ;;
      ISP2) UP2=$UP; DW2=$DW; found_isp2=1 ;;
    esac
  done < "$BW_FILE"

  # Verificar que se encontraron ambos ISPs
  if [[ $found_isp1 -eq 0 ]]; then
    log "[TC] ADVERTENCIA: No se encontró configuración para ISP1"
  fi
  if [[ $found_isp2 -eq 0 ]]; then
    log "[TC] ADVERTENCIA: No se encontró configuración para ISP2"
  fi

  log "[TC] Configuración leída: ISP1=${UP1}Kbit↑/${DW1}Kbit↓ | ISP2=${UP2}Kbit↑/${DW2}Kbit↓"

  # LÍMITES DE SUBIDA (UPLOAD)
  if [[ $UP1 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$FIRST_DEV" root handle 1: htb default 10
    "$TC_BIN" class add dev "$FIRST_DEV" parent 1: classid 1:10 htb rate "${UP1}Kbit" ceil "${UP1}Kbit"
    "$TC_BIN" qdisc add dev "$FIRST_DEV" parent 1:10 handle 10: sfq perturb 10
    log "[TC] Límite de SUBIDA en $FIRST_DEV: ${UP1}Kbit"
  fi

  if [[ $UP2 -gt 0 ]]; then
    "$TC_BIN" qdisc add dev "$SECOND_DEV" root handle 1: htb default 10
    "$TC_BIN" class add dev "$SECOND_DEV" parent 1: classid 1:10 htb rate "${UP2}Kbit" ceil "${UP2}Kbit"
    "$TC_BIN" qdisc add dev "$SECOND_DEV" parent 1:10 handle 10: sfq perturb 10
    log "[TC] Límite de SUBIDA en $SECOND_DEV: ${UP2}Kbit"
  fi

  # LÍMITES DE DESCARGA
  if [[ $DW1 -gt 0 ]]; then
    local RATE1="${DW1}kbit"
    local BURST1=$((DW1 * 10))
    "$TC_BIN" qdisc add dev "$FIRST_DEV" handle ffff: ingress
    "$TC_BIN" filter add dev "$FIRST_DEV" parent ffff: protocol ip prio 50 u32 match ip src 0.0.0.0/0 police rate "$RATE1" burst "${BURST1}k" drop flowid :1
    log "[TC] Límite de DESCARGA en $FIRST_DEV: ${DW1}Kbit"
  fi

  if [[ $DW2 -gt 0 ]]; then
    local RATE2="${DW2}kbit"
    local BURST2=$((DW2 * 10))
    "$TC_BIN" qdisc add dev "$SECOND_DEV" handle ffff: ingress
    "$TC_BIN" filter add dev "$SECOND_DEV" parent ffff: protocol ip prio 50 u32 match ip src 0.0.0.0/0 police rate "$RATE2" burst "${BURST2}k" drop flowid :1
    log "[TC] Límite de DESCARGA en $SECOND_DEV: ${DW2}Kbit"
  fi

  log "[TC] Límites de ancho de banda aplicados correctamente"
  return 0
}

# =============================
# APLICACIÓN INICIAL
# =============================
if ! apply_bandwidth_limits; then
  log "Hubo errores al aplicar la configuración inicial de bandwidth.conf"
  log "Por favor, corrija el formato y el script reintentará automáticamente"
fi

# =============================
# MONITOREO DE CAMBIOS
# =============================
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
log "Iniciando monitoreo de bandwidth.conf..."
log "Validando formato automáticamente en cada cambio"
log "Reconfigurando TC sin necesidad de reiniciar"
log "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

LAST_HASH=""
CONSECUTIVE_ERRORS=0
MAX_ERRORS=3

while true; do
  CURRENT_HASH=$(md5sum "$CFG_DIR/bandwidth.conf" 2>/dev/null | awk '{print $1}')
  if [[ "$CURRENT_HASH" != "$LAST_HASH" && -n "$CURRENT_HASH" ]]; then
    log "[WATCH] Cambio detectado en bandwidth.conf"
    
    if apply_bandwidth_limits; then
      LAST_HASH="$CURRENT_HASH"
      CONSECUTIVE_ERRORS=0
      log "[WATCH] Configuración actualizada exitosamente"
    else
      ((CONSECUTIVE_ERRORS++))
      log "[WATCH] Error al aplicar configuración (intento $CONSECUTIVE_ERRORS/$MAX_ERRORS)"
      
      if [[ $CONSECUTIVE_ERRORS -ge $MAX_ERRORS ]]; then
        log "[WATCH] Se alcanzó el límite de errores consecutivos"
        log "[WATCH] Manteniendo última configuración válida"
        CONSECUTIVE_ERRORS=0
        LAST_HASH="$CURRENT_HASH"  # Evitar reintentos infinitos
      fi
    fi
  fi
  sleep 5
done