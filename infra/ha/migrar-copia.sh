#!/bin/bash
# Ensayo de la MIGRACIÓN a la imagen nueva, por VOLCADO Y RESTAURACIÓN.
#     bash infra/ha/migrar-copia.sh [volumen_origen]        (por defecto infra_postgres_data)
#     DESDE_VOLCADO=<carpeta> bash infra/ha/migrar-copia.sh   ensayo con un volcado ya sacado de otro
#       servidor: base.dump (pg_dump -Fc), globales.sql (pg_dumpall --globals-only) y antes.txt (huella)
#
# Por qué no copiar el directorio de datos: la imagen nueva cambia glibc (2.31 -> 2.41) y con ello el
# orden de los textos; reutilizar los archivos puede dejar índices corruptos sin avisar.
#
#   1. copia el volumen de origen (montado de SOLO LECTURA; su contenedor debe estar detenido);
#   2. arranca esa copia con la imagen VIEJA, sin red, y saca volcado, roles y huella del contenido;
#   3. crea un clúster Patroni VACÍO con la imagen nueva (proyecto clickclak-pg37-mig);
#   4. restaura por TLS en la primaria y compara la huella en la primaria y en la réplica.
set -eu
export MSYS_NO_PATHCONV=1
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-clickclak-pg37-mig}"
cd "$(dirname "$0")"
ORIGEN="${1:-infra_postgres_data}"
COPIA="${COMPOSE_PROJECT_NAME}_origen_copia"
VIEJA="postgis/postgis:16-3.4"
TMP=$(mktemp -d)
DESDE="${DESDE_VOLCADO:-}"
dc() { docker compose -f docker-compose.lab.yml --env-file .env.example "$@"; }
marca() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
limpiar() {
    docker rm -f "$COPIA" > /dev/null 2>&1 || true
    docker volume rm "$COPIA" > /dev/null 2>&1 || true   # solo la copia temporal que crea este guion
    rm -rf "$TMP"
}

if [ -z "$DESDE" ]; then
    [ -z "$(docker ps -q --filter "volume=$ORIGEN")" ] || { echo "Hay un contenedor usando $ORIGEN: detenerlo antes." >&2; exit 1; }
    docker volume inspect "$ORIGEN" > /dev/null
fi
if docker volume inspect "${COMPOSE_PROJECT_NAME}_nodo1_datos" > /dev/null 2>&1 || docker volume inspect "$COPIA" > /dev/null 2>&1; then
    echo "Ya existen volúmenes de $COMPOSE_PROJECT_NAME. Para repetir: docker compose -p $COMPOSE_PROJECT_NAME ... down -v" >&2; exit 1
fi
trap limpiar EXIT

cp prod/huella.sql "$TMP/huella.sql"

# Roles propios de la base. Se descartan solo las órdenes que crean o alteran al superusuario y a los de
# Patroni (los crea el clúster nuevo). OJO: los GRANT nombran a `clickclak` en "GRANTED BY": filtrar por la
# palabra borraría los permisos de `monitoreo` y `respaldo`.
filtrar_roles() { grep -E '^(CREATE ROLE|ALTER ROLE|GRANT) ' | grep -vE '^(CREATE|ALTER) ROLE (clickclak|postgres|replicador|rebobinador)[ ;]' || true; }
if [ -n "$DESDE" ]; then
    marca "== 1 y 2. Usando el volcado de $DESDE"
    cp "$DESDE/base.dump" "$DESDE/antes.txt" "$TMP/"
    filtrar_roles < "$DESDE/globales.sql" > "$TMP/roles.sql"
else
marca "== 1. Copiando $ORIGEN (solo lectura) a un volumen temporal"
docker volume create "$COPIA" > /dev/null
docker run --rm -v "$ORIGEN":/origen:ro -v "$COPIA":/destino --entrypoint sh "$VIEJA" -c 'cp -a /origen/. /destino/'

marca "== 2. Volcado con la imagen vieja (sin red)"
docker run -d --name "$COPIA" --network none -v "$COPIA":/var/lib/postgresql/data --entrypoint sh "$VIEJA" -c '
    rm -f /var/lib/postgresql/data/standby.signal
    exec gosu postgres postgres -D /var/lib/postgresql/data -c listen_addresses=' > /dev/null
for _ in $(seq 1 60); do docker exec "$COPIA" pg_isready -U clickclak -d clickclak > /dev/null 2>&1 && break; sleep 1; done
docker exec "$COPIA" pg_dump -U clickclak -Fc clickclak > "$TMP/base.dump"
docker exec "$COPIA" pg_dumpall -U clickclak --globals-only | filtrar_roles > "$TMP/roles.sql"
docker exec -i "$COPIA" psql -v ON_ERROR_STOP=1 -qtA -U clickclak -d clickclak < "$TMP/huella.sql" | tr -d '\r' | grep -v '^SET$' > "$TMP/antes.txt"
fi
echo "  volcado: $(wc -c < "$TMP/base.dump") bytes; roles propios: $(grep -c '^CREATE ROLE' "$TMP/roles.sql" || true)"

marca "== 3. Clúster nuevo vacío con Patroni"
dc up -d etcd1 etcd2 etcd3 cliente pg-nodo1 > /dev/null 2>&1
estado() { dc exec -T pg-nodo1 timeout 8 patronictl -c /etc/patroni/patroni.yml list 2>/dev/null; }
for _ in $(seq 1 60); do estado | grep -q 'nodo1.*Leader.*running' && break; sleep 2; done
estado | grep -q 'nodo1.*Leader.*running' || { marca "nodo1 no llegó a líder"; dc logs --tail 30 pg-nodo1; exit 1; }
dc up -d pg-nodo2 > /dev/null 2>&1
for _ in $(seq 1 90); do estado | grep -q 'nodo2.*Sync Standby.*streaming' && break; sleep 2; done
estado | grep -q 'nodo2.*Sync Standby.*streaming' || { marca "nodo2 no quedó sincronizado"; dc logs --tail 30 pg-nodo2; exit 1; }

marca "== 4. Restaurando en la primaria por TLS"
remoto() { dc exec -T cliente "$@"; }
if [ -s "$TMP/roles.sql" ]; then
    remoto psql -v ON_ERROR_STOP=1 -q "host=pg-nodo1 user=clickclak dbname=postgres" < "$TMP/roles.sql"
fi
# PostGIS 3.7 ya no trae `postgis_tiger_geocoder` (geocodificador de direcciones de EE. UU.), que la imagen
# vieja instalaba sola. Se omite, pero SOLO si no tiene datos propios.
remoto sh -c 'cat > /tmp/base.dump' < "$TMP/base.dump"
remoto sh -c 'pg_restore --create -l /tmp/base.dump > /tmp/completa'
if remoto grep -qE ' TABLE DATA tiger_data ' /tmp/completa; then
    echo "El volcado tiene datos en tiger_data: no se puede omitir el geocodificador sin revisarlos." >&2; exit 1
fi
remoto sh -c 'grep -vE " (SCHEMA - tiger(_data)?|EXTENSION - postgis_tiger_geocoder|COMMENT - (SCHEMA tiger(_data)?|EXTENSION postgis_tiger_geocoder)|TABLE DATA tiger) " /tmp/completa > /tmp/lista'
OMITIDAS=$(remoto sh -c 'diff /tmp/completa /tmp/lista | grep -c "^<" || true' | tr -d '\r')
echo "  entradas del geocodificador omitidas: $OMITIDAS"
sed -i '/^extension postgis_tiger_geocoder$/d' "$TMP/antes.txt"
# --create recrea la base con sus permisos y ajustes; --clean quita la vacía creada al iniciar el clúster.
remoto pg_restore --exit-on-error --clean --if-exists --create -L /tmp/lista -d "host=pg-nodo1 user=clickclak dbname=postgres" /tmp/base.dump
remoto psql -v ON_ERROR_STOP=1 -q "host=pg-nodo1 user=clickclak dbname=clickclak" -c "ANALYZE"
sleep 5

marca "== 5. Verificación"
huella() { dc exec -T "pg-nodo$1" psql -v ON_ERROR_STOP=1 -qtA -U clickclak -d clickclak < "$TMP/huella.sql" | tr -d '\r' | grep -v '^SET$'; }
huella 1 > "$TMP/n1.txt"; huella 2 > "$TMP/n2.txt"
grep '^tabla ' "$TMP/antes.txt" | sed 's/ md5=.*//; s/^/  /'
echo "  elementos comparados: $(grep -c '^tabla ' "$TMP/antes.txt") tablas, $(grep -c '^secuencia ' "$TMP/antes.txt") secuencias, $(grep -c '^indice ' "$TMP/antes.txt") índices, $(grep -c '^restriccion ' "$TMP/antes.txt") restricciones"
OK=si
diff "$TMP/antes.txt" "$TMP/n1.txt" > "$TMP/d1" && echo "  primaria: contenido idéntico" || { OK=no; echo "  primaria: DIFIERE"; cut -c1-200 "$TMP/d1"; }
diff "$TMP/antes.txt" "$TMP/n2.txt" > "$TMP/d2" && echo "  réplica : contenido idéntico" || { OK=no; echo "  réplica: DIFIERE"; cut -c1-200 "$TMP/d2"; }
dc exec -T pg-nodo1 psql -U clickclak -d clickclak -tAc "select 'versión ' || split_part(version(), ' ', 2) || ', PostGIS ' || postgis_lib_version() || ', collation ' || datcollversion from pg_database where datname = 'clickclak'" | sed 's/^/  /'
estado
[ "$OK" = si ] && marca "MIGRACIÓN APROBADA" || { marca "MIGRACIÓN NO APROBADA"; exit 1; }
