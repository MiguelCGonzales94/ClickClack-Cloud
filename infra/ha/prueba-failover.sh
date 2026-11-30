#!/bin/bash
# Prueba cronometrada del failover AUTOMÁTICO en el laboratorio. Desde Git Bash:
#     bash infra/ha/prueba-failover.sh
# "Apaga el servidor" de la primaria (su PostgreSQL y su etcd), NO ejecuta ninguna promoción,
# espera a que Patroni la haga solo, enciende el nodo caído y comprueba que vuelve como réplica.
set -u
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1
dc() { docker compose -f docker-compose.lab.yml --env-file .env.example "$@"; }
marca() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
CONN="host=pg-nodo1,pg-nodo2 dbname=clickclak user=clickclak target_session_attrs=read-write connect_timeout=3"
sql() { dc exec -T cliente timeout 15 psql "$CONN" -qtAc "$1" 2>/dev/null | tr -d '\r'; }
# Devuelve f (primaria), t (réplica) o vacío (caído).
rol() { dc exec -T "pg-nodo$1" psql -U clickclak -d postgres -tAc 'select pg_is_in_recovery()' 2>/dev/null | tr -d '\r'; }
sincronas() { sql "select count(*) from pg_stat_replication where sync_state = 'sync' and state = 'streaming'"; }
fin() { dc exec -T cliente touch /tmp/parar 2>/dev/null; }
trap fin EXIT

marca "== 0. Precondiciones"
if [ "$(rol 1)" = f ]; then VIEJO=1; NUEVO=2; elif [ "$(rol 2)" = f ]; then VIEJO=2; NUEVO=1
else marca "No hay primaria. Abortado."; exit 1; fi
[ "$(rol $NUEVO)" = t ] || { marca "El otro nodo no es réplica. Abortado."; exit 1; }
[ "$(sincronas)" = 1 ] || { marca "La réplica no está sincronizada. Abortado."; exit 1; }
marca "primaria = nodo$VIEJO, réplica síncrona = nodo$NUEVO"

marca "== 1. Escritor continuo"
sql "create table if not exists prueba_failover(id int primary key); truncate prueba_failover" >/dev/null
dc exec -T cliente rm -f /tmp/parar /tmp/escritor.log
dc exec -d -e CONN="$CONN" cliente sh -c '
    i=0
    while [ ! -f /tmp/parar ]; do
        i=$((i+1))
        if timeout 15 psql "$CONN" -qtAc "insert into prueba_failover values ($i)" >/dev/null 2>&1; then r=ok; else r=err; fi
        echo "$(date +%s.%N) $i $r" >> /tmp/escritor.log
        sleep 0.2
    done'
sleep 10

marca "== 2. Se apaga el nodo$VIEJO (pg-nodo$VIEJO y etcd$VIEJO). Nadie promueve a mano."
T0=$(date +%s)
dc kill "pg-nodo$VIEJO" "etcd$VIEJO" >/dev/null 2>&1

marca "== 3. Esperando la promoción automática (máximo 120 s)"
PROMOVIDO=""
for _ in $(seq 1 120); do
    [ "$(rol $NUEVO)" = f ] && { PROMOVIDO=$(( $(date +%s) - T0 )); break; }
    sleep 1
done
[ -n "$PROMOVIDO" ] || { marca "FALLÓ: nodo$NUEVO no se promovió."; dc start "etcd$VIEJO" "pg-nodo$VIEJO"; exit 1; }
marca "nodo$NUEVO es primaria a los ${PROMOVIDO} s"
sleep 15

marca "== 4. Se enciende el nodo$VIEJO. Nadie lo reincorpora a mano."
dc start "etcd$VIEJO" "pg-nodo$VIEJO" >/dev/null 2>&1
VOLVIO=""
for _ in $(seq 1 120); do
    if [ "$(rol $VIEJO)" = t ] && [ "$(sincronas)" = 1 ]; then VOLVIO=si; break; fi
    sleep 1
done
fin; sleep 3

marca "== 5. Resultados"
dc exec -T cliente cat /tmp/escritor.log | tr -d '\r' > /tmp/escritor-lab.log
CONFIRMADAS=$(awk '$3=="ok"{print $2}' /tmp/escritor-lab.log)
TOTAL=$(printf '%s\n' "$CONFIRMADAS" | grep -c .)
LISTA=$(printf '%s\n' "$CONFIRMADAS" | paste -sd, -)
PRESENTES=$(sql "select count(*) from prueba_failover where id in (${LISTA:-0})")
RTO=$(awk '$3=="ok"{if (p != "" && $1-p > m) m=$1-p; p=$1} END{printf "%.1f", m}' /tmp/escritor-lab.log)
PRIMARIAS=0; for n in 1 2; do [ "$(rol $n)" = f ] && PRIMARIAS=$((PRIMARIAS+1)); done
echo "  promocion_automatica_s : $PROMOVIDO"
echo "  corte_de_escritura_s   : $RTO"
echo "  escrituras_confirmadas : $TOTAL"
echo "  escrituras_presentes   : ${PRESENTES:-?}"
echo "  primarias_al_final     : $PRIMARIAS"
echo "  nodo_caido_es_replica  : ${VOLVIO:-no}"
dc exec -T "pg-nodo$NUEVO" patronictl -c /etc/patroni/patroni.yml list
[ "$TOTAL" -gt 0 ] && [ "${PRESENTES:-x}" = "$TOTAL" ] && [ "$PRIMARIAS" = 1 ] && [ "$VOLVIO" = si ] \
    && { marca "APROBADA"; exit 0; }
marca "NO APROBADA"; exit 1
