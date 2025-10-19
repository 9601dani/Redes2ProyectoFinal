#!/bin/bash
# Firewall nftables - Emilio

RULES_FILE="/etc/firewall/ingress.rules"

echo "Iniciando Firewall..."

# Limpiar reglas
nft flush ruleset

# Crear tabla y cadenas
nft add table inet filter
nft add chain inet filter input { type filter hook input priority 0 \; policy drop \; }
nft add chain inet filter forward { type filter hook forward priority 0 \; policy drop \; }
nft add chain inet filter output { type filter hook output priority 0 \; policy accept \; }

# Reglas INPUT
nft add rule inet filter input iif lo accept
nft add rule inet filter input ct state established,related accept
nft add rule inet filter input ip saddr 10.0.0.0/8 tcp dport 22 accept
nft add rule inet filter input ip saddr 10.0.0.0/8 icmp type echo-request accept
echo "[OK] Reglas INPUT configuradas"

# Habilitar forwarding
echo 1 > /proc/sys/net/ipv4/ip_forward
sysctl -w net.ipv4.ip_forward=1 > /dev/null 2>&1
echo "[OK] IP forwarding habilitado"

# Policy-Based Routing
/usr/local/bin/setup-routing.sh

# Crear tabla NAT
nft add table inet nat
nft add chain inet nat postrouting { type nat hook postrouting priority 100 \; }
nft add rule inet nat postrouting oif wlp1s0 masquerade
nft add rule inet nat postrouting oif wlxdc6279d10eb2 masquerade
echo "[OK] NAT configurado"

# Reglas FORWARD
nft add rule inet filter forward ct state established,related accept
nft add rule inet filter forward iif enp2s0 oif wlp1s0 accept
nft add rule inet filter forward iif enp2s0 oif wlxdc6279d10eb2 accept
nft add rule inet filter forward iif enx00e04c360188 oif wlp1s0 accept
nft add rule inet filter forward iif enx00e04c360188 oif wlxdc6279d10eb2 accept
nft add rule inet filter forward iif wlp1s0 oif enp2s0 accept
nft add rule inet filter forward iif wlp1s0 oif enx00e04c360188 accept
nft add rule inet filter forward iif wlxdc6279d10eb2 oif enp2s0 accept
nft add rule inet filter forward iif wlxdc6279d10eb2 oif enx00e04c360188 accept
nft add rule inet filter forward iif enp2s0 oif enx00e04c360188 accept
nft add rule inet filter forward iif enx00e04c360188 oif enp2s0 accept
echo "[OK] Reglas FORWARD configuradas"

# Cargar ingress.rules
if [ -f "$RULES_FILE" ]; then
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*# ]] && continue
        [[ -z "$(echo "$line" | tr -d '[:space:]')" ]] && continue
        
        IFS=',' read -r origen destino puertos protocolo <<< "$line"
        origen=$(echo "$origen" | xargs)
        destino=$(echo "$destino" | xargs)
        puertos=$(echo "$puertos" | tr -d '[]' | tr -d ' ')
        protocolo=$(echo "$protocolo" | xargs | tr '[:upper:]' '[:lower:]')
        
        [ -z "$origen" ] || [ -z "$destino" ] || [ -z "$puertos" ] || [ -z "$protocolo" ] && continue
        
        IFS=',' read -ra PORT_ARRAY <<< "$puertos"
        for port in "${PORT_ARRAY[@]}"; do
            port=$(echo "$port" | xargs)
            if [ "$origen" = "0.0.0.0" ]; then
                nft add rule inet filter forward ip daddr "$destino" "$protocolo" dport "$port" accept
            else
                nft add rule inet filter forward ip saddr "$origen" ip daddr "$destino" "$protocolo" dport "$port" accept
            fi
        done
    done < "$RULES_FILE"
    echo "[OK] Reglas personalizadas cargadas"
fi

# Eliminar límites TC
tc qdisc replace dev enp2s0 root pfifo_fast 2>/dev/null
tc qdisc replace dev enx00e04c360188 root pfifo_fast 2>/dev/null
tc qdisc replace dev wlp1s0 root pfifo_fast 2>/dev/null
tc qdisc replace dev wlxdc6279d10eb2 root pfifo_fast 2>/dev/null
echo "[OK] Límites TC eliminados"

echo "Firewall configurado correctamente"