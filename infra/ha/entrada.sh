#!/bin/sh
# Prepara datos y certificados y arranca Patroni como usuario postgres (Patroni no corre como root).
set -eu
DATOS="/var/lib/postgresql/data"
mkdir -p "$DATOS"
chown -R postgres:postgres "$DATOS"
chmod 700 "$DATOS"
# PostgreSQL rechaza una clave privada legible por otros, y un archivo montado desde Windows lo es:
# se copia dentro del contenedor con dueño y permisos correctos.
TLS="/etc/patroni/tls"
install -d -o postgres -g postgres -m 700 "$TLS"
for f in ca.crt node.crt node.key; do
    [ -f "/tls-origen/$f" ] || { echo "Falta /tls-origen/$f: ejecutar generar-certificados.sh" >&2; exit 1; }
    install -o postgres -g postgres -m 600 "/tls-origen/$f" "$TLS/$f"
done
exec gosu postgres /opt/patroni/bin/patroni "$@"
