#!/bin/sh
# Restaura el volcado en el clúster Patroni NUEVO. Se ejecuta EN el nodo que es LÍDER, desde infra/:
#     sh ha/prod/restaurar-lider.sh ~/migracion
# Se niega a restaurar sobre una base que ya tenga tablas. Compara la huella al terminar.
set -eu
AQUI="$(cd "$(dirname "$0")" && pwd)"
ORIGEN="${1:?Falta la carpeta con el volcado}"
DOCKER="${DOCKER:-sudo docker}"
PG="${PG_CONTENEDOR:-clickclak-postgres-1}"
sql() { $DOCKER exec -i "$PG" psql -v ON_ERROR_STOP=1 -qtA -U clickclak "$@"; }

( cd "$ORIGEN" && sha256sum -c SHA256SUMS > /dev/null ) || { echo "El volcado no coincide con su huella SHA-256." >&2; exit 1; }
[ "$(sql -d postgres -c 'SELECT pg_is_in_recovery()')" = f ] || { echo "Este nodo no es el líder." >&2; exit 1; }
$DOCKER inspect -f '{{.Config.Image}}' "$PG" | grep -q patroni || { echo "Este PostgreSQL no es el gestionado por Patroni." >&2; exit 1; }
TABLAS=$(sql -d clickclak -c "SELECT count(*) FROM pg_tables WHERE schemaname = 'public' AND tablename <> 'spatial_ref_sys'")
[ "$TABLAS" = 0 ] || { echo "La base ya tiene $TABLAS tablas: no se sobrescribe." >&2; exit 1; }

# Roles propios: se descartan solo las órdenes que crean o alteran a los roles que gestiona el clúster nuevo
# (los GRANT nombran a `clickclak` en "GRANTED BY": no filtrar por esa palabra).
grep -E '^(CREATE ROLE|ALTER ROLE|GRANT) ' "$ORIGEN/globales.sql" \
    | grep -vE '^(CREATE|ALTER) ROLE (clickclak|postgres|replicador|rebobinador)[ ;]' | sql -d postgres

$DOCKER exec -i "$PG" sh -c 'umask 077; cat > /tmp/base.dump' < "$ORIGEN/base.dump"
trap '$DOCKER exec "$PG" rm -f /tmp/base.dump /tmp/completa /tmp/lista' EXIT
$DOCKER exec "$PG" sh -c 'pg_restore --create -l /tmp/base.dump > /tmp/completa'
# PostGIS 3.7 no trae `postgis_tiger_geocoder`: se omite solo si no tiene datos propios.
if $DOCKER exec "$PG" grep -qE ' TABLE DATA tiger_data ' /tmp/completa; then
    echo "Hay datos en tiger_data: revisar antes de omitir el geocodificador." >&2; exit 1
fi
$DOCKER exec "$PG" sh -c 'grep -vE " (SCHEMA - tiger(_data)?|EXTENSION - postgis_tiger_geocoder|COMMENT - (SCHEMA tiger(_data)?|EXTENSION postgis_tiger_geocoder)|TABLE DATA tiger) " /tmp/completa > /tmp/lista'
$DOCKER exec "$PG" pg_restore -U clickclak --exit-on-error --clean --if-exists --create -L /tmp/lista -d postgres /tmp/base.dump
sql -d clickclak -c ANALYZE

DESPUES=$(mktemp)
sql -d clickclak < "$AQUI/huella.sql" | tr -d '\r' | grep -v '^SET$' > "$DESPUES"
if grep -v '^extension postgis_tiger_geocoder$' "$ORIGEN/antes.txt" | diff - "$DESPUES"; then
    echo "RESTAURACIÓN APROBADA: contenido, índices, restricciones y roles idénticos."; rm -f "$DESPUES"
else
    echo "RESTAURACIÓN CON DIFERENCIAS: no abrir el servicio." >&2; rm -f "$DESPUES"; exit 1
fi
