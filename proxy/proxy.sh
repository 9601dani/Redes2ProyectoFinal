#!/bin/bash

ip route del default
ip route add default via 10.1.2.2

sysctl -w net.ipv4.ip_forward=1
