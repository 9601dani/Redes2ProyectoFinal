#!/bin/bash
set -euo pipefail

echo "[FIREWALL] 🔓 Habilitando puertos 22 (SSH) y 10050 (Zabbix)..."

# Permitir tráfico ya establecido
iptables -C INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# Asegurar que el tráfico LAN entrante sea permitido
iptables -C INPUT -s 10.1.0.0/16 -i enx00e04c680175 -j ACCEPT 2>/dev/null || \
iptables -A INPUT -s 10.1.0.0/16 -i enx00e04c680175 -j ACCEPT

# SSH (22)
iptables -C INPUT -p tcp -s 10.1.0.0/16 --dport 22 -j ACCEPT 2>/dev/null || \
iptables -A INPUT -p tcp -s 10.1.0.0/16 --dport 22 -j ACCEPT

# Zabbix Agent (10050)
iptables -C INPUT -p tcp -s 10.1.0.0/16 --dport 10050 -j ACCEPT 2>/dev/null || \
iptables -A INPUT -p tcp -s 10.1.0.0/16 --dport 10050 -j ACCEPT

# Permitir salida (OUTPUT)
iptables -C OUTPUT -j ACCEPT 2>/dev/null || iptables -A OUTPUT -j ACCEPT

echo "[FIREWALL] ✅ Puertos abiertos correctamente y LAN autorizada."