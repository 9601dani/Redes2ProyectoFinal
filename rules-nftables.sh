#!/bin/bash

ACCESS_IP=/etc/router-config/access.ip
ACCESS_MAC=/etc/router-config/access.mac

echo "Aplicar reglas de Nftables"

nft flush ruleset

nft add table inet filter
nft add chain inet filter input { type filter hook input priority 0\; policy accept \; }
nft add chain inet filter forward { type filter hook forward priority 0\; policy accept \; }
nft add chain inet filter output { type filter hook output priority 0\; policy accept \; }

nft add rule inet filter input iif lo accept
nft add rule inet filter input ct state established,related accept
nft add rule inet filter input ip protocol icmp accept
nft add rule inet filter input ip6 nexthdr icmpv6 accept
nft add rule inet filter input ip saddr 192.168.10.2 tcp dport 22 accept

nft add rule inet filter forward ct state established,related accept

echo "Cargar IPs permitidas"
counter=1
while IFS= read -r ip; do
	[[ -z $ip || $ip =~ ^[[:space:]]*# ]] && continue
	nft add rule inet filter forward ip saddr $ip accept comment \"Allow ip $counter\"
	echo "  + IP: $ip"
	counter=$((counter + 1))
done < $ACCESS_IP

echo "Cargando MACs permitidas"
counter=1
while IFS= read -r mac; do
	[[ -z $mac || $mac =~ ^[[:space:]]*# ]] && continue
	nft add rule inet filter forward ether saddr $mac accept comment \"Allow mac $counter\"
	echo "  + MAC: $mac"
	counter=$((counter + 1))
done < $ACCESS_MAC

echo "Aplicando reglas de acceso"

# Reglas específicas primero
nft add rule inet filter forward ip saddr 192.168.10.2 ip daddr 192.168.30.2 tcp dport { 80, 443, 10050, 10051 } accept comment \"Connect admin to zabbix\"
nft add rule inet filter forward ip saddr 192.168.10.2 ip daddr 192.168.40.2 tcp dport { 80, 443 } accept comment \"Connect admin to wordpress\"

# Acceso HTTP/HTTPS hacia Internet para admin
nft add rule inet filter forward ip saddr 192.168.10.2 tcp dport { 80, 443 } accept comment \"Admin HTTP/HTTPS access\"
nft add rule inet filter forward ip saddr 192.168.10.2 udp dport 53 accept comment \"Admin DNS access\"
nft add rule inet filter forward ip saddr 192.168.10.2 tcp dport 53 accept comment \"Admin DNS TCP access\"

#nft add rule inet filter forward ip daddr 192.168.30.2 tcp dport { 80, 443, 10050, 10051} drop comment \"Block others to zabbix\"



#nft add rule inet filter forward ip saddr 192.168.20.0/24 ip daddr 192.168.40.2 tcp dport 80 accept comment \"Clientes to wordpress http\"
#nft add rule inet filter forward ip saddr 192.168.20.0/24 ip daddr 192.168.40.2 tcp dport 443 accept comment \"Clientes to wordpress https\"

#nft add rule inet filter forward ip saddr 192.168.30.2 ip daddr 192.168.40.2 accept comment \"Connect zabbix to wordpress\"

#nft add rule inet filter forward log prefix \"NFT-REJECT: \" drop

nft add table ip nat
nft add chain ip nat prerouting { type nat hook prerouting priority 0 \;} 
nft add chain ip nat postrouting { type nat hook postrouting priority 100\; policy accept\; }
nft add rule ip nat postrouting oif "enx00e04c36037b" masquerade

echo "Configuración completada"
