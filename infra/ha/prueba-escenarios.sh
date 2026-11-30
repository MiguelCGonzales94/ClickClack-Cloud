#!/bin/bash
# Otros fallos del laboratorio. Cada escenario provoca algo, observa 60 s (corte de escritura y número
# de primarias cada segundo), restaura y comprueba que el clúster vuelve a estar sano.
#     bash infra/ha/prueba-escenarios.sh [standby|testigo|particion|sin-quorum|switchover ...]
set -u
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")" || exit 1
dc() { docker compose -f docker-compose.lab.yml --env-file .env.example "$@"; }
marca() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
CONN="host=pg-nodo1,pg-nodo2 dbname=clickclak user=clickclak target_session_attrs=read-write connect_timeout=3"
PROYECTO="${COMPOSE_PROJECT_NAME:-clickclak-pg37}"
RED="${PROYECTO}_default"
sql() { dc exec -T cliente timeout 15 psql "$CONN" -qtAc "$1" 2>/dev/null | tr -d '\r'; }
rol() { dc exec -T "pg-nodo$1" timeout 3 psql -U clickclak -d postgres -tAc 'select pg_is_in_recovery()' 2>/dev/null | tr -d '\r'; }
sincronas() { sql "select count(*) from pg_stat_replication where sync_state = 'sync' and state = 'streaming'"; }
desconectar() { docker network disconnect "$RED" "$PROYECTO-$1-1"; }
conectar() { docker network connect --alias "$1" "$RED" "$PROYECTO-$1-1" 2>/dev/null; }
sano() { for _ in $(seq 1 120); do [ "$(sincronas)" = 1 ] && return 0; sleep 1; done; return 1; }
lider() { if [ "$(rol 1)" = f ]; then echo 1; elif [ "$(rol 2)" = f ]; then echo 2; fi; }
fin() { dc exec -T cliente touch /tmp/parar 2>/dev/null; }
trap fin EXIT

escritor() {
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
}

FALLOS=0
for ESC in ${@:-standby testigo particion sin-quorum switchover}; do
    sano || { marca "El clúster no está sano antes de '$ESC'. Abortado."; exit 1; }
    L=$(lider); S=$((3 - L))
    marca "===== $ESC (primaria = nodo$L, réplica = nodo$S)"
    escritor; sleep 8
    case "$ESC" in
        standby)    dc kill "pg-nodo$S" "etcd$S" >/dev/null 2>&1 ;;
        testigo)    dc kill etcd3 >/dev/null 2>&1 ;;
        particion)  desconectar "pg-nodo$L"; desconectar "etcd$L" ;;
        sin-quorum) dc kill etcd3 "pg-nodo$S" "etcd$S" >/dev/null 2>&1 ;;
        switchover) dc exec -T "pg-nodo$L" patronictl -c /etc/patroni/patroni.yml switchover clickclak \
                        --leader "nodo$L" --candidate "nodo$S" --force ;;
        *) marca "escenario desconocido: $ESC"; exit 2 ;;
    esac
    DOS=0; FINAL=$(( $(date +%s) + 60 ))
    while [ "$(date +%s)" -lt "$FINAL" ]; do
        [ "$(rol 1)" = f ] && [ "$(rol 2)" = f ] && DOS=$((DOS+1))
        sleep 1
    done
    P1=$(rol 1); P2=$(rol 2)
    marca "durante el fallo: nodo1=${P1:-caído} nodo2=${P2:-caído} (f = primaria, t = réplica)"
    case "$ESC" in
        standby)    dc start "etcd$S" "pg-nodo$S" >/dev/null 2>&1 ;;
        testigo)    dc start etcd3 >/dev/null 2>&1 ;;
        particion)  conectar "etcd$L"; conectar "pg-nodo$L" ;;
        sin-quorum) dc start etcd3 "etcd$S" "pg-nodo$S" >/dev/null 2>&1 ;;
    esac
    if sano; then RECUPERA=si; else RECUPERA=no; fi
    sleep 5; fin; sleep 3
    dc exec -T cliente cat /tmp/escritor.log | tr -d '\r' > /tmp/escritor-lab.log
    TOTAL=$(awk '$3=="ok"' /tmp/escritor-lab.log | wc -l | tr -d ' ')
    LISTA=$(awk '$3=="ok"{print $2}' /tmp/escritor-lab.log | paste -sd, -)
    PRESENTES=$(sql "select count(*) from prueba_failover where id in (${LISTA:-0})")
    HUECO=$(awk '$3=="ok"{if (p != "" && $1-p > m) m=$1-p; p=$1} END{printf "%.1f", m}' /tmp/escritor-lab.log)
    echo "  mayor_corte_de_escritura_s : $HUECO"
    echo "  confirmadas / presentes    : $TOTAL / ${PRESENTES:-?}"
    echo "  muestras_con_dos_primarias : $DOS"
    echo "  cluster_sano_al_restaurar  : $RECUPERA   (primaria: nodo$(lider))"
    [ "$TOTAL" = "${PRESENTES:-x}" ] && [ "$DOS" = 0 ] && [ "$RECUPERA" = si ] || { FALLOS=$((FALLOS+1)); marca "$ESC: REVISAR"; }
done
marca "Escenarios a revisar: $FALLOS"
[ "$FALLOS" = 0 ]
