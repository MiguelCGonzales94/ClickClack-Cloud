#!/bin/bash
# Failover visto desde la APLICACIÓN. "Apaga la VM" del nodo primario: primero le quita la red en
# silencio (como un apagón) y luego detiene su PostgreSQL, su etcd y su backend. No promueve nada.
#     bash infra/ha/prueba-app.sh                  con socketTimeout y tcpKeepAlive
#     JDBC_EXTRA= bash infra/ha/prueba-app.sh      sin ellos, para comparar
# La sonda imita al balanceador (sin sus ~10 s de detección): cada petición es un inicio de sesión con
# un correo nuevo, que responde 401 y ESCRIBE una fila en intento_fallido.
set -u
export MSYS_NO_PATHCONV=1
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-clickclak-pg37-mig}"
cd "$(dirname "$0")" || exit 1
dc() { docker compose -f docker-compose.lab.yml -f docker-compose.app.yml --env-file .env.example "$@"; }
marca() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
RED="${COMPOSE_PROJECT_NAME}_default"
rol() { dc exec -T "pg-nodo$1" timeout 3 psql -U clickclak -d postgres -tAc 'select pg_is_in_recovery()' 2>/dev/null | tr -d '\r'; }
salud() { dc exec -T sonda curl -s -o /dev/null -w '%{http_code}' -m 3 "http://app$1:8080/actuator/health" 2>/dev/null; }
sincrona() { dc exec -T "pg-nodo$1" psql -U clickclak -d postgres -tAc "select count(*) from pg_stat_replication where sync_state = 'sync' and state = 'streaming'" 2>/dev/null | tr -d '\r'; }
fin() { dc exec -T sonda touch /tmp/parar 2>/dev/null; }
trap fin EXIT

marca "== 0. Levantando backends (JDBC_EXTRA='${JDBC_EXTRA-por defecto}')"
dc up -d app1 app2 sonda >/dev/null 2>&1
for _ in $(seq 1 60); do [ "$(salud 1)" = 200 ] && [ "$(salud 2)" = 200 ] && break; sleep 2; done
[ "$(salud 1)" = 200 ] && [ "$(salud 2)" = 200 ] || { marca "Los backends no están sanos"; dc logs --tail 30 app1; exit 1; }
if [ "$(rol 1)" = f ]; then L=1; S=2; elif [ "$(rol 2)" = f ]; then L=2; S=1; else marca "No hay primaria"; exit 1; fi
for _ in $(seq 1 60); do [ "$(sincrona $L)" = 1 ] && break; sleep 2; done
[ "$(sincrona $L)" = 1 ] || { marca "La réplica no está sincronizada"; exit 1; }
dc exec -T app1 printenv DB_URL | sed 's/^/  DB_URL: /'
marca "primaria = nodo$L; ambos backends responden 200"

RUN=$(date +%s)
dc exec -T sonda rm -f /tmp/parar /tmp/sonda.log
dc exec -d -e RUN="$RUN" sonda sh -c '
    i=0
    while [ ! -f /tmp/parar ]; do
        i=$((i+1))
        h1=$(curl -s -o /dev/null -w "%{http_code}" -m 3 http://app1:8080/actuator/health)
        h2=$(curl -s -o /dev/null -w "%{http_code}" -m 3 http://app2:8080/actuator/health)
        d=-
        if [ "$h1" = 200 ] && [ "$h2" = 200 ]; then d=app$((i % 2 + 1))
        elif [ "$h1" = 200 ]; then d=app1
        elif [ "$h2" = 200 ]; then d=app2; fi
        c=000
        [ $d != - ] && c=$(curl -s -o /dev/null -w "%{http_code}" -m 10 -H "Content-Type: application/json" \
            -d "{\"correo\":\"sonda-$RUN-$i@lab.test\",\"password\":\"no-valida\"}" "http://$d:8080/api/auth/login")
        echo "$(date +%s) $i $h1 $h2 $d $c" >> /tmp/sonda.log
        sleep 0.5
    done'
sleep 15

marca "== 1. Apagón del nodo$L (red, PostgreSQL, etcd y backend)"
T0=$(date +%s)
for s in "pg-nodo$L" "etcd$L" "app$L"; do docker network disconnect "$RED" "$COMPOSE_PROJECT_NAME-$s-1"; done
dc kill "pg-nodo$L" "etcd$L" "app$L" >/dev/null 2>&1

marca "== 2. Esperando (máximo 150 s) a que el backend del nodo$S vuelva a escribir con la nueva primaria"
RECUPERO=""
for _ in $(seq 1 150); do
    if [ "$(rol $S)" = f ] && [ "$(salud $S)" = 200 ]; then RECUPERO=$(( $(date +%s) - T0 )); break; fi
    sleep 1
done
marca "nodo$S sirviendo: ${RECUPERO:-NO} s"
sleep 20

marca "== 3. Encendiendo el nodo$L"
for s in "etcd$L" "pg-nodo$L" "app$L"; do docker network connect --alias "$s" "$RED" "$COMPOSE_PROJECT_NAME-$s-1"; done
dc start "etcd$L" "pg-nodo$L" "app$L" >/dev/null 2>&1
VOLVIO=""
for _ in $(seq 1 120); do
    if [ "$(rol $L)" = t ] && [ "$(sincrona $S)" = 1 ] && [ "$(salud $L)" = 200 ]; then VOLVIO=si; break; fi
    sleep 1
done
sleep 10; fin; sleep 12

marca "== 4. Resultados"
dc exec -T sonda cat /tmp/sonda.log | tr -d '\r' > /tmp/sonda-app.log
OK=$(awk '$6==401' /tmp/sonda-app.log | wc -l | tr -d ' ')
MAL=$(awk '$6!=401' /tmp/sonda-app.log | wc -l | tr -d ' ')
CORTE=$(awk '$6==401{if (p != "" && $1-p > m) m=$1-p; p=$1} END{print m+0}' /tmp/sonda-app.log)
LISTA=$(awk -v r="$RUN" '$6==401{printf "%s\047sonda-%s-%s@lab.test\047", s, r, $2; s=","}' /tmp/sonda-app.log)
PRESENTES=$(dc exec -T "pg-nodo$S" psql -U clickclak -d clickclak -tAc "select count(*) from intento_fallido where correo in (${LISTA:-''})" | tr -d '\r')
echo "  backend_vuelve_a_servir_s : ${RECUPERO:-no}"
echo "  mayor_corte_visto_s       : $CORTE"
echo "  peticiones ok / fallidas  : $OK / $MAL"
echo "  codigos_distintos_de_401  : $(awk '$6!=401{print $6}' /tmp/sonda-app.log | sort | uniq -c | tr -s ' ' | paste -sd';' -)"
echo "  confirmadas / presentes   : $OK / $PRESENTES"
echo "  nodo_apagado_vuelve_solo  : ${VOLVIO:-no}"
dc exec -T "pg-nodo$S" patronictl -c /etc/patroni/patroni.yml list
[ -n "$RECUPERO" ] && [ "$VOLVIO" = si ] && [ "$OK" = "$PRESENTES" ] && { marca "APROBADA"; exit 0; }
marca "NO APROBADA"; exit 1
