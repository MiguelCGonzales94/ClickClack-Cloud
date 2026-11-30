#!/bin/sh
# Activa el watchdog por software en un nodo (primero en la réplica). Se ejecuta EN la VM, desde infra/:
#     sh ha/prod/watchdog.sh activar      y después: sh scripts/desplegar-ha.sh base
#     sh ha/prod/watchdog.sh desactivar   y después: sh scripts/desplegar-ha.sh base
# Si Patroni deja de dar señales siendo líder, el núcleo REINICIA la máquina.
#
# Ubuntu BLOQUEA la carga automática de softdog (blacklist del núcleo), así que /etc/modules-load.d no
# sirve: tras reiniciar no existiría /dev/watchdog y el contenedor de PostgreSQL no arrancaría. Lo carga
# por su nombre un servicio propio, antes de Docker.
set -eu
UNIDAD=/etc/systemd/system/clickclak-watchdog.service
case "${1:-}" in
    activar)
        sudo tee "$UNIDAD" > /dev/null <<'EOF'
[Unit]
Description=ClickClak: watchdog por software para Patroni
Before=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/sbin/modprobe softdog
ExecStart=/usr/bin/udevadm settle
# El usuario postgres del contenedor es el 999.
ExecStart=/bin/chown 999:999 /dev/watchdog
ExecStart=/bin/chmod 600 /dev/watchdog

[Install]
WantedBy=multi-user.target
EOF
        echo 'KERNEL=="watchdog", OWNER="999", GROUP="999", MODE="0600"' | sudo tee /etc/udev/rules.d/61-clickclak-watchdog.rules > /dev/null
        sudo rm -f /etc/modules-load.d/clickclak-watchdog.conf
        sudo udevadm control --reload-rules
        sudo systemctl daemon-reload
        sudo systemctl enable clickclak-watchdog.service 2> /dev/null
        sudo systemctl restart clickclak-watchdog.service
        ls -ln /dev/watchdog
        sudo mkdir -p /etc/clickclak && sudo touch /etc/clickclak/watchdog-activo ;;
    desactivar)
        sudo systemctl disable clickclak-watchdog.service 2> /dev/null || true
        sudo rm -f /etc/clickclak/watchdog-activo /etc/modules-load.d/clickclak-watchdog.conf /etc/udev/rules.d/61-clickclak-watchdog.rules "$UNIDAD"
        sudo systemctl daemon-reload
        echo "Desactivado para el próximo despliegue de la base." ;;
    *) echo "Uso: sh $0 {activar|desactivar}" >&2; exit 2 ;;
esac
