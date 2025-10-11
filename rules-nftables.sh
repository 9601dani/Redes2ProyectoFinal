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

# IMPORTANTE: established,related DEBE estar PRIMERO
nft add rule inet filter forward ct state established,related accept

# CRÍTICO: Permitir explícitamente tráfico de retorno a Admin
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan10" ip daddr 192.168.10.2 accept comment \"Allow return traffic to Admin\"

# Igual para clientes
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan20" ip daddr 192.168.20.0/24 accept comment \"Allow return traffic to Clients\"

echo "Aplicando reglas de bloqueo prioritarias"
# BLOQUEAR clientes a Zabbix
nft add rule inet filter forward iifname "vlan20" oifname "vlan30" ip daddr 192.168.30.2 drop comment \"Block all clients to zabbix\"

# BLOQUEAR SSH e ICMP desde clientes hacia Internet
nft add rule inet filter forward iifname "vlan20" oifname "enx00e04c36037b" tcp dport 22 drop comment \"Block SSH from clients to Internet\"
nft add rule inet filter forward iifname "vlan20" oifname "enx00e04c36037b" ip protocol icmp drop comment \"Block ICMP from clients to Internet\"

echo "Aplicando reglas de acceso específicas para Admin"
# Admin a servicios internos
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "vlan30" ip daddr 192.168.30.2 tcp dport { 22, 80, 443, 10050, 10051 } accept comment \"Admin to Zabbix\"
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "vlan40" ip daddr 192.168.40.2 tcp dport { 80, 443 } accept comment \"Admin to WordPress\"

# Admin a Internet - REGLA AMPLIA
nft add rule inet filter forward iifname "vlan10" ip saddr 192.168.10.2 oifname "enx00e04c36037b" accept comment \"Admin full Internet access\"

echo "Reglas de Clientes"
# Clientes a WordPress
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "vlan40" ip daddr 192.168.40.2 tcp dport { 80, 443 } accept comment \"Clients to wordpress\"

# Clientes a Internet
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "enx00e04c36037b" tcp dport { 80, 443 } accept comment \"Clients HTTP/HTTPS\"
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "enx00e04c36037b" udp dport { 53, 443 } accept comment \"Clients DNS and QUIC\"
nft add rule inet filter forward iifname "vlan20" ip saddr 192.168.20.0/24 oifname "enx00e04c36037b" tcp dport 53 accept comment \"Clients DNS TCP\"

# Zabbix a WordPress
nft add rule inet filter forward iifname "vlan30" oifname "vlan40" ip saddr 192.168.30.2 ip daddr 192.168.40.2 accept comment \"Zabbix to wordpress monitoring\"

# Proxy to WordPress (ida y vuelta)
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan40" ip saddr 10.1.1.2 ip daddr 192.168.40.2 accept comment \"Proxy to WordPress\"
nft add rule inet filter forward iifname "vlan40" oifname "enx00e04c36037b" ip saddr 192.168.40.2 ip daddr 10.1.1.2 accept comment \"WordPress to Proxy\"

# Proxy to Zabbix (ida y vuelta)
nft add rule inet filter forward iifname "enx00e04c36037b" oifname "vlan30" ip saddr 10.1.1.2 ip daddr 192.168.30.2 accept comment \"Proxy to Zabbix\"
nft add rule inet filter forward iifname "vlan30" oifname "enx00e04c36037b" ip saddr 192.168.30.2 ip daddr 10.1.1.2 accept comment \"Zabbix to Proxy\"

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

nft add rule inet filter forward log prefix \"NFT-REJECT: \" drop


echo "Configurando tabla NAT"
nft add table ip nat
nft add chain ip nat prerouting { type nat hook prerouting priority -100 \;} 
nft add chain ip nat postrouting { type nat hook postrouting priority 100\; policy accept\; }

# NAT para DNS - PRIMERO
nft add rule ip nat prerouting iifname "vlan10" ip saddr 192.168.10.2 udp dport 53 dnat to 8.8.8.8 comment \"Admin DNS UDP\"
nft add rule ip nat prerouting iifname "vlan10" ip saddr 192.168.10.2 tcp dport 53 dnat to 8.8.8.8 comment \"Admin DNS TCP\"
nft add rule ip nat prerouting iifname "vlan20" ip saddr 192.168.20.0/24 udp dport 53 dnat to 8.8.8.8 comment \"Clients DNS UDP\"
nft add rule ip nat prerouting iifname "vlan20" ip saddr 192.168.20.0/24 tcp dport 53 dnat to 8.8.8.8 comment \"Clients DNS TCP\"

echo "Bloqueando NAT de clientes a Zabbix"
nft add rule ip nat prerouting iifname "vlan20" ip daddr 192.168.30.2 drop comment \"Block NAT clients to Zabbix\"
nft add rule ip nat postrouting oifname "vlan30" ip saddr 192.168.20.0/24 drop comment \"Block SNAT clients to Zabbix\"

#Bloquear Clientes y Zabbix hacia proxy
nft add rule ip nat prerouting iifname "vlan20" ip daddr 10.1.1.2 drop comment \"Block NAT clients to Proxy\"
nft add rule ip nat postrouting oifname "enx00e04c36037b" ip saddr 192.168.20.0/24 ip daddr 10.1.1.2 drop comment \"Block SNAT clients to Proxy\"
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