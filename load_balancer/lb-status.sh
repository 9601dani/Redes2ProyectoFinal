━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
- VERIFICADOR DE ESTADO DEL BALANCEADOR
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
- Archivo LB_rules.conf fue leído y aplicado:
LB rule: 10.1.1.10 ports[443,80] proto[tcp] -> ISP1 (mark=60)
LB rule: 10.1.1.20 ports[22] proto[tcp] -> ISP2 (mark=61)

- Reglas de marcado (fwmark) activas:
1  100  MARK  tcp  --  enx00e04c680175  *  10.1.1.10  0.0.0.0/0  multiport dports 443,80 MARK set 0x3c
2   50  MARK  tcp  --  enx00e04c680175  *  10.1.1.20  0.0.0.0/0  multiport dports 22 MARK set 0x3d

- Reglas de enrutamiento (ip rule):
60: from all fwmark 0x3c lookup ISP1
61: from all fwmark 0x3d lookup ISP2

- Rutas en tabla ISP1:
default via 10.1.4.2 dev enx00e04c360c65

- Rutas en tabla ISP2:
default via 10.1.3.2 dev eno2

- NAT activo (POSTROUTING):
1  MASQUERADE  all  --  10.1.0.0/16  0.0.0.0/0

- Estado de interfaces:
   - enx00e04c360c65 → up
   - eno2 → up

- RESUMEN FINAL
LB_rules.conf aplicado: OK
Reglas ISP1 activas:   OK
Reglas ISP2 activas:   OK
NAT operativo:         OK
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
- Verificación completada CON EXXITO.
