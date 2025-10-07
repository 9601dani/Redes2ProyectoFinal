#!/bin/bash
set -euo pipefail

echo "[FIREWALL] 🔓 Abriendo puertos 22 (SSH) y 10050 (Zabbix)..."

# Permitir tráfico ya establecido
iptables -C INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null || \
iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT

# SSH (22)
iptables -C INPUT -p tcp --dport 22 -j ACCEPT 2>/dev/null || \
iptables -A INPUT -p tcp --dport 22 -j ACCEPT

# Zabbix Agent (10050)
iptables -C INPUT -p tcp --dport 10050 -j ACCEPT 2>/dev/null || \
iptables -A INPUT -p tcp --dport 10050 -j ACCEPT

# Permitir salida
iptables -C OUTPUT -j ACCEPT 2>/dev/null || iptables -A OUTPUT -j ACCEPT

echo "[FIREWALL] ✅ Puertos abiertos correctamente."