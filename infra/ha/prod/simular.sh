#!/bin/bash
# SIMULACIÓN LOCAL de los archivos de producción antes de usarlos en Azure: red 10.0.0.0/24 con las mismas
# IP, certificados emitidos desde una CA como la actual (sin keyUsage), patroni.yml de producción, volcado
# de una base 16-3.4 con volcar.sh, restauración con restaurar-lider.sh, backend con la URL de producción y
# un failover. Desde Git Bash:  bash infra/ha/prod/simular.sh      (al terminar borra todo lo que creó)
set -eu
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")/../.."          # infra/
RAIZ="$(pwd -W 2>/dev/null || pwd)"
TMP=$(mktemp -d); TMPW="$(cd "$TMP" && (pwd -W 2>/dev/null || pwd))"
P=clickclak-sim; RED=${P}-vms; IMG=clickclak-patroni:lab-trixie; VIEJA=postgis/postgis:16-3.4
marca() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
FALLOS=0
ok() { if [ "$2" = "$3" ]; then echo "  [OK] $1 ($3)"; else echo "  [FALLA] $1: esperado $2, obtenido $3"; FALLOS=$((FALLOS+1)); fi; }
limpiar() {
    docker ps -aq --filter "label=sim=$P" | xargs -r docker rm -f -v > /dev/null 2>&1 || true
    docker volume ls -q --filter "label=sim=$P" | xargs -r docker volume rm > /dev/null 2>&1 || true
    docker network rm "$RED" "$P-ajena" > /dev/null 2>&1 || true
    rm -rf "$TMP"
}
trap limpiar EXIT
limpiar; mkdir -p "$TMP"

marca "== 1. CA como la actual y certificados de producción"
docker run --rm -i -v "$TMPW":/t -v "$RAIZ/ha/prod":/prod:ro --entrypoint sh "$IMG" -s <<'EOF' | sed 's/^/  /'
set -e
mkdir -p /t/pki && cd /t/pki
openssl req -x509 -newkey rsa:2048 -nodes -days 900 -subj "/O=ClickClak/CN=CA simulada" -config /dev/null \
    -addext "basicConstraints=critical,CA:TRUE" -addext "subjectKeyIdentifier=hash" -keyout ca.key -out ca.crt 2>/dev/null
tr -d '\r' < /prod/certificados.sh > /tmp/certificados.sh
PKI=/t/pki sh /tmp/certificados.sh
chmod -R a+rX /t/pki/ha
EOF

docker network create --subnet 10.0.0.0/24 "$RED" > /dev/null
CLUSTER="nodo1=https://10.0.0.4:2380,nodo2=https://10.0.0.5:2380,testigo=https://10.0.0.6:2380"
# En Azure etcd comparte la IP de la VM (red del host). Aquí cada "VM" es un contenedor de red que posee la
# IP, y etcd y PostgreSQL se unen a él.
for par in nodo1:4 nodo2:5 testigo:6; do
    n=${par%:*}; ip=10.0.0.${par#*:}
    docker run -d --label sim=$P --name $P-vm-$n --network "$RED" --ip $ip --entrypoint sleep "$IMG" infinity > /dev/null
    docker run -d --label sim=$P --name $P-etcd-$n --network "container:$P-vm-$n" -v "$TMPW/pki/ha/$n":/tls:ro \
        -e ETCD_NAME=$n -e ETCD_DATA_DIR=/etcd-data -e ETCD_INITIAL_CLUSTER="$CLUSTER" \
        -e ETCD_INITIAL_CLUSTER_STATE=new -e ETCD_INITIAL_CLUSTER_TOKEN=sim \
        -e ETCD_LISTEN_CLIENT_URLS="https://$ip:2379,https://127.0.0.1:2379" -e ETCD_ADVERTISE_CLIENT_URLS="https://$ip:2379" \
        -e ETCD_LISTEN_PEER_URLS="https://$ip:2380" -e ETCD_INITIAL_ADVERTISE_PEER_URLS="https://$ip:2380" \
        -e ETCD_CERT_FILE=/tls/node.crt -e ETCD_KEY_FILE=/tls/node.key -e ETCD_TRUSTED_CA_FILE=/tls/ca.crt -e ETCD_CLIENT_CERT_AUTH=true \
        -e ETCD_PEER_CERT_FILE=/tls/node.crt -e ETCD_PEER_KEY_FILE=/tls/node.key -e ETCD_PEER_TRUSTED_CA_FILE=/tls/ca.crt -e ETCD_PEER_CLIENT_CERT_AUTH=true \
        quay.io/coreos/etcd:v3.5.21 > /dev/null
done

marca "== 2. Base de origen 16-3.4, como la actual (con las extensiones que instala esa imagen y sus roles)"
docker run -d --label sim=$P --name $P-vieja -e POSTGRES_USER=clickclak -e POSTGRES_DB=clickclak -e POSTGRES_PASSWORD=sim-super "$VIEJA" > /dev/null
for _ in $(seq 1 90); do docker exec $P-vieja pg_isready -h 127.0.0.1 -U clickclak -d clickclak > /dev/null 2>&1 && break; sleep 2; done
vieja() { docker exec -i $P-vieja psql -v ON_ERROR_STOP=1 -q -U clickclak -d clickclak; }
for f in $(ls ../backend/src/main/resources/db/migration/V*.sql | sort -V); do vieja < "$f" > /dev/null; done
vieja < ../backend/src/main/resources/db/dev/R__semilla_desarrollo.sql > /dev/null
vieja > /dev/null <<'SQL'
CREATE ROLE monitoreo LOGIN PASSWORD 'sim-metricas'; GRANT pg_monitor TO monitoreo;
CREATE ROLE respaldo LOGIN PASSWORD 'sim-respaldo'; GRANT pg_read_all_data TO respaldo;
CREATE ROLE replicador LOGIN REPLICATION PASSWORD 'vieja';
REVOKE CONNECT ON DATABASE clickclak FROM PUBLIC; GRANT CONNECT ON DATABASE clickclak TO monitoreo, respaldo;
SQL
DOCKER=docker PG_CONTENEDOR=$P-vieja sh ha/prod/volcar.sh "$TMP/volcado" | sed 's/^/  /'
ok "la base de origen tiene el geocodificador" 1 "$(grep -c '^extension postgis_tiger_geocoder$' "$TMP/volcado/antes.txt")"

marca "== 3. Patroni con la configuración de producción"
pg() { # nombre ip
    docker volume create --label sim=$P $P-datos-$1 > /dev/null
    docker run -d --label sim=$P --name $P-pg-$1 --network "container:$P-vm-$1" \
        -v $P-datos-$1:/var/lib/postgresql/data -v "$RAIZ/ha/prod/patroni.yml":/etc/patroni/patroni.yml:ro -v "$TMPW/pki/ha/$1":/tls-origen:ro \
        -e PATRONI_NAME=$1 -e PATRONI_RESTAPI_CONNECT_ADDRESS=$2:8008 -e PATRONI_POSTGRESQL_CONNECT_ADDRESS=$2:5432 \
        -e PATRONI_SUPERUSER_USERNAME=clickclak -e PATRONI_SUPERUSER_PASSWORD=sim-super \
        -e PATRONI_REPLICATION_USERNAME=replicador -e PATRONI_REPLICATION_PASSWORD=sim-replica \
        -e PATRONI_REWIND_USERNAME=rebobinador -e PATRONI_REWIND_PASSWORD=sim-rewind \
        -e PATRONI_RESTAPI_USERNAME=patroni -e PATRONI_RESTAPI_PASSWORD=sim-api "$IMG" > /dev/null; }
lista() { docker exec $P-pg-$1 timeout 8 patronictl -c /etc/patroni/patroni.yml list 2>/dev/null || true; }
pg nodo1 10.0.0.4
for _ in $(seq 1 90); do lista nodo1 | grep -q 'nodo1.*Leader.*running' && break; sleep 2; done
pg nodo2 10.0.0.5
for _ in $(seq 1 120); do lista nodo1 | grep -q 'nodo2.*Sync Standby.*streaming' && break; sleep 2; done
ok "clúster formado" si "$(lista nodo1 | grep -q 'nodo2.*Sync Standby.*streaming' && echo si || echo no)"

marca "== 4. Restauración con restaurar-lider.sh"
DOCKER=docker PG_CONTENEDOR=$P-pg-nodo1 sh ha/prod/restaurar-lider.sh "$TMP/volcado" > "$TMP/restaurar.log" 2>&1 && R=si || R=no
tail -4 "$TMP/restaurar.log" | cut -c1-200 | sed 's/^/  /'
ok "restauración aprobada" si "$R"
ok "una segunda restauración se rechaza" no "$(DOCKER=docker PG_CONTENEDOR=$P-pg-nodo1 sh ha/prod/restaurar-lider.sh "$TMP/volcado" > /dev/null 2>&1 && echo si || echo no)"
sleep 5
verificar() { DOCKER=docker PG_CONTENEDOR=$P-pg-$1 ETCD_CONTENEDOR=$P-etcd-testigo sh scripts/verificar-ha.sh; }
verificar nodo1 > "$TMP/v1.log" 2>&1 && R=si || R=no; grep -E '^(OK|FALLA)' "$TMP/v1.log" | sed 's/^/  /'
ok "verificar-ha.sh en el líder" si "$R"

marca "== 5. Acceso: solo cifrado y solo desde las redes previstas"
acceso() { docker run --rm --label sim=$P --network "$1" -e PGPASSWORD="$3" -v "$TMPW/pki/ha/nodo1/ca.crt":/ca.crt:ro "$VIEJA" \
    psql "host=10.0.0.4 dbname=clickclak user=$2 connect_timeout=4 sslmode=$4 sslrootcert=/ca.crt" -tAc 'select 1' > /dev/null 2>&1 && echo entra || echo rechazado; }
ok "monitoreo (clave restaurada) con verify-full" entra "$(acceso "$RED" monitoreo sim-metricas verify-full)"
ok "respaldo (clave restaurada), cliente 16-3.4" entra "$(acceso "$RED" respaldo sim-respaldo verify-full)"
ok "sin cifrar" rechazado "$(acceso "$RED" respaldo sim-respaldo disable)"
docker network create --subnet 192.168.77.0/24 "$P-ajena" > /dev/null
docker network connect --ip 192.168.77.4 "$P-ajena" $P-vm-nodo1
ok "desde una red no prevista" rechazado "$(docker run --rm --label sim=$P --network "$P-ajena" -e PGPASSWORD=sim-respaldo "$VIEJA" psql "host=192.168.77.4 dbname=clickclak user=respaldo connect_timeout=4 sslmode=require" -tAc 'select 1' > /dev/null 2>&1 && echo entra || echo rechazado)"

marca "== 6. Backend con la URL de producción y failover"
URL=$(sed -n 's/^ *DB_URL: *//p' docker-compose.ha.yml)
docker run -d --label sim=$P --name $P-app --network "$RED" -v "$TMPW/pki/ha/nodo1/ca.crt":/certs/ca.crt:ro \
    -e SPRING_PROFILES_ACTIVE=prod -e DB_URL="$URL" -e DB_USER=clickclak -e DB_PASSWORD=sim-super \
    -e SPRING_FLYWAY_BASELINE_ON_MIGRATE=true -e SPRING_FLYWAY_BASELINE_VERSION=5 \
    -e JWT_SECRET=sim-jwt-solo-local-0123456789-0123456789-0123456789 -e WEBAUTHN_RP_ID=localhost -e WEBAUTHN_ORIGENES=https://localhost \
    clickclak-backend:ha > /dev/null
salud() { docker exec $P-app curl -s -o /dev/null -w '%{http_code}' -m 3 http://localhost:8080/actuator/health 2>/dev/null || true; }
for _ in $(seq 1 60); do [ "$(salud)" = 200 ] && break; sleep 2; done
ok "backend sano con la URL de producción" 200 "$(salud)"
T0=$(date +%s)
docker network disconnect "$RED" $P-vm-nodo1; docker kill $P-pg-nodo1 $P-etcd-nodo1 > /dev/null
VOLVIO=""
for _ in $(seq 1 120); do lista nodo2 | grep -q 'nodo2.*Leader.*running' && [ "$(salud)" = 200 ] && { VOLVIO=$(( $(date +%s) - T0 )); break; }; sleep 1; done
ok "nodo2 se promueve y el backend vuelve (${VOLVIO:-?} s)" si "$([ -n "$VOLVIO" ] && echo si || echo no)"
docker network connect --ip 10.0.0.4 "$RED" $P-vm-nodo1; docker start $P-etcd-nodo1 $P-pg-nodo1 > /dev/null
for _ in $(seq 1 120); do lista nodo2 | grep -q 'nodo1.*Sync Standby.*streaming' && break; sleep 2; done
sleep 5
verificar nodo2 > "$TMP/v2.log" 2>&1 && R=si || R=no; grep -E '^(OK|FALLA)|nodo[12]' "$TMP/v2.log" | sed 's/^/  /'
ok "tras volver el nodo1, verificar-ha.sh en el nuevo líder" si "$R"
echo "Comprobaciones fallidas: $FALLOS"
[ "$FALLOS" = 0 ]
