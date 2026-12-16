#!/bin/bash

echo 'net.core.rmem_max = 16777216' >/etc/sysctl.d/99-sing-box.conf
echo 'net.core.wmem_max = 16777216' >>/etc/sysctl.d/99-sing-box.conf
sysctl -p /etc/sysctl.d/99-sing-box.conf
