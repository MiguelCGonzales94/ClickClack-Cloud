#!/bin/sh
# Volcado final antes de migrar. Se ejecuta EN la primaria ACTUAL (PostgreSQL anterior), desde infra/:
#     sh ha/prod/volcar.sh ~/migracion
# La aplicación debe estar detenida en los dos nodos. Solo lee la base. El resultado contiene datos
# personales y resúmenes de contraseñas: permisos 600 y borrarlo cuando se cierre la migración.
set -eu
AQUI="$(cd "$(dirname "$0")" && pwd)"
DESTINO="${1:?Falta la carpeta de destino}"
DOCKER="${DOCKER:-sudo docker}"
PG="${PG_CONTENEDOR:-clickclak-postgres-1}"
q() { $DOCKER exec "$PG" psql -U clickclak -d clickclak -tAc "$1" | tr -d '\r '; }
[ "$(q 'SELECT pg_is_in_recovery()')" = f ] || { echo "Este nodo NO es la primaria. Abortado." >&2; exit 1; }
ACTIVAS=$(q "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND pid <> pg_backend_pid() AND usename = 'clickclak' AND client_addr IS NOT NULL")
[ "$ACTIVAS" = 0 ] || [ "${PERMITIR_CONEXIONES:-no}" = si ] || { echo "Hay $ACTIVAS conexiones de la aplicación: detener los backends." >&2; exit 1; }
[ ! -e "$DESTINO/base.dump" ] || { echo "Ya existe $DESTINO/base.dump: usar otra carpeta." >&2; exit 1; }
umask 077
mkdir -p "$DESTINO"
$DOCKER exec "$PG" pg_dump -U clickclak -Fc clickclak > "$DESTINO/base.dump"
$DOCKER exec "$PG" pg_dumpall -U clickclak --globals-only > "$DESTINO/globales.sql"
$DOCKER exec -i "$PG" psql -v ON_ERROR_STOP=1 -qtA -U clickclak -d clickclak < "$AQUI/huella.sql" | tr -d '\r' | grep -v '^SET$' > "$DESTINO/antes.txt"
( cd "$DESTINO" && sha256sum base.dump globales.sql antes.txt > SHA256SUMS )
echo "Volcado en $DESTINO: $(wc -c < "$DESTINO/base.dump") bytes, $(grep -c '^tabla ' "$DESTINO/antes.txt") tablas."
