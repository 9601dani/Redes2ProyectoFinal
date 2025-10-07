#!/bin/bash
set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
CFG_DIR="$SCRIPTDIR/config"
source "$CFG_DIR/vars.conf"

[[ $EUID -ne 0 ]] && { echo "Ejecuta como root"; exit 1; }

RUN_DIR="/run/lb"
mkdir -p "$RUN_DIR"
: > "$RUN_DIR/marks_isp1"
: > "$RUN_DIR/marks_isp2"
: > "$SCRIPTDIR/load-balancer.log"

# =============================
# 🧱 CONFIGURACIÓN DE INTERFACES
# =============================
ip addr show dev "$FIRST_DEV"  | grep -q "${FIRST_IP}"  || ip addr add "${FIRST_IP}"  dev "$FIRST_DEV"
ip addr show dev "$SECOND_DEV" | grep -q "${SECOND_IP}" || ip addr add "${SECOND_IP}" dev "$SECOND_DEV"
ip addr show dev "$LAN_DEV"    | grep -q "${LAN_IP}"    || ip addr add "${LAN_IP}"    dev "$LAN_DEV"
ip link set "$FIRST_DEV"  up
ip link set "$SECOND_DEV" up
ip link set "$LAN_DEV"    up

sysctl -w net.ipv4.ip_forward=1 >/dev/null
for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done

# =============================
# 📦 TABLAS DE RUTEO
# =============================
FIRST_TABLE=1; SECOND_TABLE=2
grep -q -E "^[[:space:]]*$FIRST_TABLE[[:space:]]+ISP1"  /etc/iproute2/rt_tables || echo "$FIRST_TABLE ISP1"  >> /etc/iproute2/rt_tables
grep -q -E "^[[:space:]]*$SECOND_TABLE[[:space:]]+ISP2" /etc/iproute2/rt_tables || echo "$SECOND_TABLE ISP2" >> /etc/iproute2/rt_tables

ip route flush table $FIRST_TABLE  || true
ip route flush table $SECOND_TABLE || true
ip route replace default via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  table $FIRST_TABLE
ip route replace default via "$SECOND_GATEWAY" dev "$SECOND_DEV" table $SECOND_TABLE

# =============================
# 🌐 DEFAULT MULTIPATH INICIAL
# =============================
ip route replace default scope global \
  nexthop via "$FIRST_GATEWAY"  dev "$FIRST_DEV"  weight 5 \
  nexthop via "$SECOND_GATEWAY" dev "$SECOND_DEV" weight 5

# =============================
# 🔥 NAT Y MARCAS
# =============================
iptables -t nat -C POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$FIRST_DEV"  -s "$SUBRED_I" -j MASQUERADE
iptables -t nat -C POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE 2>/dev/null || \
iptables -t nat -A POSTROUTING -o "$SECOND_DEV" -s "$SUBRED_I" -j MASQUERADE

iptables -t mangle -F PREROUTING || true
for p in {50..300}; do ip rule del priority "$p" 2>/dev/null || true; done

# =============================
# ⚙️ PARSER DE LB_rules.conf
# =============================
RULES_FILE="$CFG_DIR/LB_rules.conf"
MARK=60
while IFS= read -r raw; do
  line="${raw%%#*}"; line="$(echo -n "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
  [[ -z "$line" ]] && continue
  if [[ "$line" =~ ^([^,[:space:]]+)[[:space:]]*,[[:space:]]*\[([0-9,[:space:]]+)\][[:space:]]*,[[:space:]]*([A-Za-z]+)[[:space:]]*,[[:space:]]*(ISP[12])[[:space:]]*$ ]]; then
    SRC="${BASH_REMATCH[1]}"; PORTS_RAW="${BASH_REMATCH[2]}"; PROTO="$(echo "${BASH_REMATCH[3]}" | tr '[:upper:]' '[:lower:]')"; ISP="${BASH_REMATCH[4]}"
  else
    echo "Línea inválida: $line"; exit 1
  fi
  PORTS="$(echo "$PORTS_RAW" | tr -d '[:space:]')"
  case "$ISP" in
    ISP1) TABLE=$FIRST_TABLE;  echo "$MARK" >> "$RUN_DIR/marks_isp1" ;;
    ISP2) TABLE=$SECOND_TABLE; echo "$MARK" >> "$RUN_DIR/marks_isp2" ;;
  esac

  if [[ "$PROTO" == "all" ]]; then
    if [[ -n "$PORTS" ]]; then
      if [[ "$PORTS" == *,* ]]; then
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p tcp -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p udp -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
      else
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p tcp --dport "$PORTS" -j MARK --set-mark "$MARK"
        iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p udp --dport "$PORTS" -j MARK --set-mark "$MARK"
      fi
    else
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -j MARK --set-mark "$MARK"
    fi
  else
    if [[ -z "$PORTS" ]]; then
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -j MARK --set-mark "$MARK"
    elif [[ "$PORTS" == *,* ]]; then
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" -m multiport --dports "$PORTS" -j MARK --set-mark "$MARK"
    else
      iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SRC" -p "$PROTO" --dport "$PORTS" -j MARK --set-mark "$MARK"
    fi
  fi

  ip rule add fwmark "$MARK" table "$TABLE" priority "$MARK"
  echo "LB rule: $SRC ports[$PORTS] proto[$PROTO] -> $ISP (mark=$MARK)"
  MARK=$((MARK+1))
done < "$RULES_FILE"

# Reglas por defecto
iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -p tcp -m multiport --dports 80,443 -j MARK --set-mark 220
ip rule add fwmark 220 table $FIRST_TABLE priority 220
echo 220 >> "$RUN_DIR/marks_isp1"

iptables -t mangle -A PREROUTING -i "$LAN_DEV" -s "$SUBRED_I" -j MARK --set-mark 221
ip rule add fwmark 221 table $SECOND_TABLE priority 221
echo 221 >> "$RUN_DIR/marks_isp2"

# =============================
# 🚦 APLICAR ANCHO DE BANDA REAL (Traffic Control)
# =============================
BANDWIDTH_FILE="$CFG_DIR/bandwidth.conf"

if [[ -f "$BANDWIDTH_FILE" ]]; then
  echo "[TC] Aplicando límites de ancho de banda según $BANDWIDTH_FILE"

  tc qdisc del dev "$FIRST_DEV" root 2>/dev/null || true
  tc qdisc del dev "$SECOND_DEV" root 2>/dev/null || true
  tc qdisc del dev "$LAN_DEV" root 2>/dev/null || true

  tc qdisc add dev "$FIRST_DEV" root handle 1: htb default 10
  tc qdisc add dev "$SECOND_DEV" root handle 1: htb default 10
  tc qdisc add dev "$LAN_DEV" root handle 1: htb default 10

  # Espera breve para evitar fallos por ejecución simultánea
  sleep 1

  first_class_id=10
  while IFS=',' read -r ISP UP DW; do
    ISP="$(echo "$ISP" | tr -d '[:space:]')"
    UP="$(echo "$UP" | tr -d '[:space:]')"
    DW="$(echo "$DW" | tr -d '[:space:]')"
    [[ -z "$ISP" || "$ISP" =~ ^# ]] && continue

    if [[ "$ISP" == "ISP1" ]]; then
      IFACE="$FIRST_DEV"
    elif [[ "$ISP" == "ISP2" ]]; then
      IFACE="$SECOND_DEV"
    else
      echo "[TC] ISP desconocido: $ISP"
      continue
    fi

    up_id=$((first_class_id + 1))
    down_id=$((first_class_id + 2))

    echo "[TC] ➕ Configurando $ISP ($IFACE) UP=${UP}kbps DW=${DW}kbps"
    tc class add dev "$IFACE" parent 1: classid 1:$up_id htb rate "${UP}kbps" ceil "${UP}kbps"
    tc class add dev "$LAN_DEV" parent 1: classid 1:$down_id htb rate "${DW}kbps" ceil "${DW}kbps"

    tc filter add dev "$IFACE" protocol ip parent 1:0 prio 1 u32 match ip src "$SUBRED_I" flowid 1:$up_id
    tc filter add dev "$LAN_DEV" protocol ip parent 1:0 prio 1 u32 match ip dst "$SUBRED_I" flowid 1:$down_id

    first_class_id=$((first_class_id + 2))
  done < "$BANDWIDTH_FILE"

  echo "[TC] ✅ Límites de ancho de banda aplicados correctamente."
else
  echo "[TC] ⚠️ No se encontró el archivo $BANDWIDTH_FILE, se omite limitación."
fi

echo "new-load-conf: ✅ OK (LAN=$LAN_DEV, ISP1=$FIRST_DEV, ISP2=$SECOND_DEV)"