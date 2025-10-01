#!/bin/bash
# Firewall - Computadora Emilio

RULES_FILE="/etc/firewall/ingress.rules"

echo "Iniciando firewall..."

# Limpiar reglas
iptables -F
iptables -X
iptables -t nat -F
iptables -t nat -X

# Política por defecto: DROP (todo cerrado)
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT ACCEPT

# Permitir loopback
iptables -A INPUT -i lo -j ACCEPT

# Permitir conexiones establecidas
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -A FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT

# Permitir SSH desde red interna
iptables -A INPUT -s 10.0.0.0/8 -p tcp --dport 22 -j ACCEPT

# Habilitar forwarding
echo 1 > /proc/sys/net/ipv4/ip_forward

# NAT para salida a Internet
iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
iptables -t nat -A POSTROUTING -o eth1 -j MASQUERADE

# Leer reglas desde ingress.rules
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
        if [ "$origen" = "0.0.0.0" ]; then
            iptables -A FORWARD -d "$destino" -p "$protocolo" --dport "$port" -j ACCEPT
        else
            iptables -A FORWARD -s "$origen" -d "$destino" -p "$protocolo" --dport "$port" -j ACCEPT
        fi
    done
    
done < "$RULES_FILE"

echo "Firewall configurado"