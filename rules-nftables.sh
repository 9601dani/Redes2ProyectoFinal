#!/bin/bash

ACCESS_IP=/etc/router-config/access.ip
ACCESS_MAC=/etc/router-config/access.mac

echo "Aplicar reglas de Nftables"

nft flush ruleset
conntrack -F 2>/dev/null

nft add table inet filter
nft add chain inet filter input { type filter hook input priority 0\; policy accept \; }
nft add chain inet filter forward { type filter hook forward priority 0\; policy drop \; }
nft add chain inet filter output { type filter hook output priority 0\; policy accept \; }

nft add rule inet filter input iif lo accept
nft add rule inet filter input ct state established,related accept
nft add rule inet filter input ip protocol icmp accept
nft add rule inet filter input ip6 nexthdr icmpv6 accept
nft add rule inet filter input ip saddr 192.168.10.2 tcp dport 22 accept

nft add rule inet filter forward ct state related,established accept

nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan10" ip daddr 192.168.10.2 accept comment \"Return to Admin\"
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan20" ip daddr 192.168.20.0/24 accept comment \"Return to Clients\"

# ===== BLOQUEOS ABSOLUTOS - MÁXIMA PRIORIDAD =====
echo "=== APLICANDO BLOQUEOS CRÍTICOS ==="
nft add rule inet filter forward iifname "vlan20" oifname "vlan30" counter drop comment \"BLOCK vlan20 to vlan30\"
nft add rule inet filter forward iifname "vlan20" ip daddr 192.168.30.0/30 counter drop comment \"BLOCK vlan20 to Zabbix\"
nft add rule inet filter forward iifname "vlan20" oifname "vlan40" tcp dport 22 drop comment \"Block SSH to WordPress\"

# Admin
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "vlan30" tcp dport { 22, 80, 443, 10050, 10051 } accept comment \"Admin to Zabbix\"
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "vlan40" tcp dport { 80, 443 } accept comment \"Admin to WordPress\"
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "enx00e04c36037b" accept comment \"Admin Internet\"

# Clientes
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "vlan40" ip daddr 192.168.40.2 tcp dport { 80, 443 } accept comment \"Clients to WordPress\"
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "enx00e04c36037b" accept comment \"Clients Internet\"

# Zabbix a WordPress
nft add rule inet filter forward iifname "vlan30" oifname "vlan40" ip saddr 192.168.30.2 ip daddr 192.168.40.2 accept comment \"Zabbix to WordPress\"

# Proxy a WordPress
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan40" ip saddr 10.1.1.2 ip daddr 192.168.40.2 accept comment \"Proxy to WordPress\"
nft add rule inet filter forward iifname "vlan40" oifname "enx00e04c36037b" ip saddr 192.168.40.2 ip daddr 10.1.1.2 accept comment \"WordPress to Proxy\"

# Proxy a Zabbix
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan30" ip saddr 10.1.1.2 ip daddr 192.168.30.2 accept comment \"Proxy to Zabbix\"
nft add rule inet filter forward iifname "vlan30" oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.1.2 accept comment \"Zabbix to Proxy\"

# ===== IPs PERMITIDAS (con excepciones) =====
echo "Cargando IPs permitidas (con excepciones para bloqueos)"
counter=1
while IFS= read -r ip || [ -n "$ip" ]; do
	[[ -z $ip || $ip =~ ^[[:space:]]*# ]] && continue
	
	# NO permitir si viene de vlan20 hacia vlan30
	nft add rule inet filter forward ip saddr $ip iifname "vlan20" oifname "vlan30" drop comment \"Exception: IP $counter blocked to Zabbix\"
	nft add rule inet filter forward ip saddr $ip iifname "vlan20" ip daddr 192.168.30.0/30 drop comment \"Exception: IP $counter blocked to Zabbix subnet\"
	
	# Permitir el resto
	nft add rule inet filter forward ip saddr $ip accept comment \"Allow ip $counter\"
	echo "  + IP: $ip (con excepción a Zabbix)"
	counter=$((counter + 1))
done < $ACCESS_IP

# ===== MACs PERMITIDAS (con excepciones) =====
echo "Cargando MACs permitidas (con excepciones para bloqueos)"
counter=1
while IFS= read -r mac || [ -n "$mac" ]; do
	[[ -z $mac || $mac =~ ^[[:space:]]*# ]] && continue
	
	# NO permitir si viene de vlan20 hacia vlan30
	nft add rule inet filter forward ether saddr $mac iifname "vlan20" oifname "vlan30" drop comment \"Exception: MAC $counter blocked to Zabbix\"
	nft add rule inet filter forward ether saddr $mac iifname "vlan20" ip daddr 192.168.30.0/30 drop comment \"Exception: MAC $counter blocked to Zabbix subnet\"
	
	# Permitir el resto
	nft add rule inet filter forward ether saddr $mac accept comment \"Allow mac $counter\"
	echo "  + MAC: $mac (con excepción a Zabbix)"
	counter=$((counter + 1))
done < $ACCESS_MAC

nft add rule inet filter forward log prefix \"NFT-DROP: \" counter drop

echo "Configurando tabla NAT"
nft add table ip nat
nft add chain ip nat prerouting { type nat hook prerouting priority -100 \;} 
nft add chain ip nat postrouting { type nat hook postrouting priority 100\; policy accept\; }

nft add rule ip nat prerouting iifname "vlan10" ip saddr 192.168.10.2 udp dport 53 dnat to 8.8.8.8
nft add rule ip nat prerouting iifname "vlan10" ip saddr 192.168.10.2 tcp dport 53 dnat to 8.8.8.8
nft add rule ip nat prerouting iifname "vlan20" ip saddr 192.168.20.0/24 udp dport 53 dnat to 8.8.8.8
nft add rule ip nat prerouting iifname "vlan20" ip saddr 192.168.20.0/24 tcp dport 53 dnat to 8.8.8.8

nft add rule ip nat prerouting iifname "vlan20" ip daddr 192.168.30.2 drop
nft add rule ip nat postrouting oifname "vlan30" ip saddr 192.168.20.0/24 drop

nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.1.2 drop
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.1.2 drop

nft add rule ip nat prerouting iifname "vlan20" ip daddr 10.1.2.2 drop
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.20.0/24 ip daddr 10.1.2.2 drop
nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.2.2 drop
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.2.2 drop

nft add rule ip nat prerouting iifname "vlan20" ip daddr 10.1.3.2 drop
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.20.0/24 ip daddr 10.1.3.2 drop
nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.3.2 drop
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.3.2 drop
nft add rule ip nat prerouting iifname "vlan20" ip daddr 10.1.4.2 drop
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.20.0/24 ip daddr 10.1.4.2 drop
nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.4.2 drop
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.4.2 drop

nft add rule ip nat postrouting oifname "enx00e04c36037b" masquerade

echo ""
echo "=========================================="
echo "Configuración completada"
echo "=========================================="