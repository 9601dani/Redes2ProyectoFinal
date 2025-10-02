#!/bin/bash
# Firewall con nftables - Computadora Emilio

RULES_FILE="/etc/firewall/ingress.rules"

echo "=========================================="
echo "  Firewall nftables - Emilio"
echo "=========================================="

# Limpiar todas las reglas
nft flush ruleset

# Crear tabla inet para IPv4
nft add table inet filter

# Crear cadenas con políticas por defecto DROP
nft add chain inet filter input { type filter hook input priority 0 \; policy drop \; }
nft add chain inet filter forward { type filter hook forward priority 0 \; policy drop \; }
nft add chain inet filter output { type filter hook output priority 0 \; policy accept \; }

echo "[OK] Tabla y cadenas creadas"

# Permitir loopback
nft add rule inet filter input iif lo accept

# Permitir conexiones establecidas y relacionadas
nft add rule inet filter input ct state established,related accept
nft add rule inet filter forward ct state established,related accept

# Permitir SSH desde red interna
nft add rule inet filter input ip saddr 10.0.0.0/8 tcp dport 22 accept

# Permitir ICMP desde red interna
nft add rule inet filter input ip saddr 10.0.0.0/8 icmp type echo-request accept

echo "[OK] Reglas básicas aplicadas"

# Habilitar IP forwarding
echo 1 > /proc/sys/net/ipv4/ip_forward
sysctl -w net.ipv4.ip_forward=1 > /dev/null 2>&1

echo "[OK] IP forwarding habilitado"

# Crear tabla nat para NAT
nft add table inet nat
nft add chain inet nat postrouting { type nat hook postrouting priority 100 \; }

# NAT/Masquerading para salida por WiFi
nft add rule inet nat postrouting oif wlp1s0 masquerade
nft add rule inet nat postrouting oif wlxdc6279d10eb2 masquerade

echo "[OK] NAT configurado para interfaces WiFi"

# Permitir forward desde interfaces cableadas hacia WiFi
nft add rule inet filter forward iif enp2s0 oif wlp1s0 accept
nft add rule inet filter forward iif enp2s0 oif wlxdc6279d10eb2 accept
nft add rule inet filter forward iif enx00e04c360188 oif wlp1s0 accept
nft add rule inet filter forward iif enx00e04c360188 oif wlxdc6279d10eb2 accept

# Permitir forward entre interfaces cableadas
nft add rule inet filter forward iif enp2s0 oif enx00e04c360188 accept
nft add rule inet filter forward iif enx00e04c360188 oif enp2s0 accept

echo "[OK] Forwarding configurado"

# Cargar reglas personalizadas desde ingress.rules
if [ -f "$RULES_FILE" ]; then
    echo "Cargando reglas desde $RULES_FILE..."
    
    while IFS= read -r line; do
        [[ "$line" =~ ^#.*$ ]] && continue
        [[ -z "$line" ]] && continue
        
        IFS=',' read -r origen destino puertos protocolo <<< "$line"
        
        origen=$(echo "$origen" | xargs)
        destino=$(echo "$destino" | xargs)
        puertos=$(echo "$puertos" | tr -d '[]' | tr -d ' ')
        protocolo=$(echo "$protocolo" | xargs | tr '[:upper:]' '[:lower:]')
        
        IFS=',' read -ra PORT_ARRAY <<< "$puertos"
        for port in "${PORT_ARRAY[@]}"; do
            port=$(echo "$port" | xargs)
            
            if [ "$origen" = "0.0.0.0" ]; then
                nft add rule inet filter forward ip daddr "$destino" "$protocolo" dport "$port" accept
                echo "  [+] ANY -> $destino:$port/$protocolo"
            else
                nft add rule inet filter forward ip saddr "$origen" ip daddr "$destino" "$protocolo" dport "$port" accept
                echo "  [+] $origen -> $destino:$port/$protocolo"
            fi
        done
    done < "$RULES_FILE"
fi

echo "=========================================="
echo "  Firewall configurado exitosamente"
echo "=========================================="
echo ""
echo "Reglas activas:"
nft list ruleset | head -30