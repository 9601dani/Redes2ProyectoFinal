#!/bin/bash

ACCESS_IP=/etc/router-config/access.ip
ACCESS_MAC=/etc/router-config/access.mac

echo "Aplicar reglas de Nftables"

nft flush ruleset

nft add table inet filter
nft add chain inet filter input { type filter hook input priority 0\; policy accept \; }
nft add chain inet filter forward { type filter hook forward priority 0\; policy drop \; }
nft add chain inet filter output { type filter hook output priority 0\; policy accept \; }

nft add rule inet filter input iif lo accept
nft add rule inet filter input ct state established,related accept
nft add rule inet filter input ip protocol icmp accept
nft add rule inet filter input ip6 nexthdr icmpv6 accept
nft add rule inet filter input ip saddr 192.168.10.2 tcp dport 22 accept

nft add rule inet filter forward ct state established,related accept

# Admin - Acceso completo
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "vlan30" ip daddr 192.168.30.2 tcp dport { 22, 80, 443, 10050, 10051 } accept comment \"Admin to Zabbix\"
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "vlan40" ip daddr 192.168.40.2 tcp dport { 80, 443 } accept comment \"Admin to WordPress\"

# Clientes - Acceso completo igual que Admin
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "vlan30" ip daddr 192.168.30.2 drop comment \"Clients to Zabbix block\"
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "vlan40" ip daddr 192.168.40.2 tcp dport { 22 } drop comment \"Clients to WordPress\"

# Zabbix a WordPress
nft add rule inet filter forward iifname "vlan30" oifname "vlan40" ip saddr 192.168.30.2 ip daddr 192.168.40.2 accept comment \"Zabbix to wordpress monitoring\"

# Proxy a WordPress
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan40" ip saddr 10.1.1.2 ip daddr 192.168.40.2 accept comment \"Proxy to WordPress\"
nft add rule inet filter forward iifname "vlan40" oifname "enx00e04c36037b" ip saddr 192.168.40.2 ip daddr 10.1.1.2 accept comment \"WordPress to Proxy\"

# Proxy a Zabbix
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan30" ip saddr 10.1.1.2 ip daddr 192.168.30.2 accept comment \"Proxy to Zabbix\"
nft add rule inet filter forward iifname "vlan30" oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.1.2 accept comment \"Zabbix to Proxy\"

echo "IPs permitidas (solo Internet)"
counter=1
while IFS= read -r ip || [ -n "$ip" ]; do
	[[ -z $ip || $ip =~ ^[[:space:]]*# ]] && continue

	if [[ $ip =~ ^192\.168\.20\. ]]; then
		# Bloquear hacia Zabbix primero
		nft add rule inet filter forward ip saddr $ip oifname "vlan30" drop comment \"Block IP $counter (vlan20) to Zabbix\"
		nft add rule inet filter forward ip saddr $ip ip daddr 192.168.30.0/30 drop comment \"Block IP $counter (vlan20) to Zabbix subnet\"
		echo "  + IP: $ip (vlan20 - bloqueado a Zabbix, solo Internet)"
	else
		echo "  + IP: $ip (solo Internet)"
	fi

	nft add rule inet filter forward ip saddr $ip oifname "enx00e04c36037b" accept comment \"Allow ip $counter to Internet only\"
	echo "  + IP: $ip (solo Internet)"
	counter=$((counter + 1))
done < $ACCESS_IP

echo "MACs permitidas (solo Internet)"
counter=1
while IFS= read -r mac || [ -n "$mac" ]; do
	[[ -z $mac || $mac =~ ^[[:space:]]*# ]] && continue
	nft add rule inet filter forward ether saddr $mac oifname "enx00e04c36037b" accept comment \"Allow mac $counter to Internet only\"
	echo "  + MAC: $mac (solo Internet)"
	counter=$((counter + 1))
done < $ACCESS_MAC

nft add rule inet filter forward log prefix \"NFT-REJECT: \" drop

echo "Configurando tabla NAT"
nft add table ip nat
nft add chain ip nat prerouting { type nat hook prerouting priority -100 \;} 
nft add chain ip nat postrouting { type nat hook postrouting priority 100\; policy accept\; }

# DNS NAT para Admin y Clientes
nft add rule ip nat prerouting iifname "vlan10" ip saddr 192.168.10.2 udp dport 53 dnat to 8.8.8.8 comment \"Admin DNS UDP\"
nft add rule ip nat prerouting iifname "vlan10" ip saddr 192.168.10.2 tcp dport 53 dnat to 8.8.8.8 comment \"Admin DNS TCP\"
nft add rule ip nat prerouting iifname "vlan20" ip saddr 192.168.20.0/24 udp dport 53 dnat to 8.8.8.8 comment \"Clients DNS UDP\"
nft add rule ip nat prerouting iifname "vlan20" ip saddr 192.168.20.0/24 tcp dport 53 dnat to 8.8.8.8 comment \"Clients DNS TCP\"

# Bloqueos NAT
nft add rule ip nat prerouting iifname "vlan20" ip daddr 192.168.30.2 drop comment \"Block NAT clients to Zabbix\"
nft add rule ip nat postrouting oifname "vlan30" ip saddr 192.168.20.0/24 drop comment \"Block SNAT clients to Zabbix\"

#Bloquear Zabbix hacia proxy
nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.1.2 drop comment \"Block NAT Zabbix to Proxy\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.1.2 drop comment \"Block SNAT Zabbix to Proxy\"

#Bloquear Clientes hacia Sanchez
nft add rule ip nat prerouting iifname "vlan20" ip daddr 10.1.2.2 drop comment \"Block NAT clients to LB\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.20.0/24 ip daddr 10.1.2.2 drop comment \"Block SNAT clients to LB\"
nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.2.2 drop comment \"Block NAT Zabbix to LB\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.2.2 drop comment \"Block SNAT Zabbix to LB\"

#Bloquear Clientes hacia Firewall
nft add rule ip nat prerouting iifname "vlan20" ip daddr 10.1.3.2 drop comment \"Block NAT clients to FW\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.20.0/24 ip daddr 10.1.3.2 drop comment \"Block SNAT clients to FW\"
nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.3.2 drop comment \"Block NAT Zabbix to FW\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.3.2 drop comment \"Block SNAT Zabbix to FW\"
nft add rule ip nat prerouting iifname "vlan20" ip daddr 10.1.4.2 drop comment \"Block NAT clients to FW2\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.20.0/24 ip daddr 10.1.4.2 drop comment \"Block SNAT clients to FW2\"
nft add rule ip nat prerouting iifname "vlan30" ip daddr 10.1.4.2 drop comment \"Block NAT Zabbix to FW2\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.4.2 drop comment \"Block SNAT Zabbix to FW2\"

# Masquerade para tráfico saliente a Internet
nft add rule ip nat postrouting oifname "enx00e04c36037b" masquerade

echo "Configuración completada"