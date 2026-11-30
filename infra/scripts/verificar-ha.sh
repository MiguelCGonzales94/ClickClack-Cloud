#!/bin/sh
# Comprobación del clúster con failover automático. Se ejecuta EN un nodo (o en el testigo para `etcd`):
#     sh scripts/verificar-ha.sh etcd    los tres miembros de etcd responden
#     sh scripts/verificar-ha.sh         además: un líder, una réplica síncrona en streaming y misma línea de tiempo
# Solo lee. Termina con código distinto de 0 si algo falla.
DOCKER="${DOCKER:-sudo docker}"
PG="${PG_CONTENEDOR:-clickclak-postgres-1}"
ETCD="${ETCD_CONTENEDOR:-clickclak-etcd-etcd-1}"
FALLOS=0
ok() { if [ "$2" = "$3" ]; then printf 'OK     %-48s %s\n' "$1" "$3"; else printf 'FALLA  %-48s esperado %s, obtenido %s\n' "$1" "$2" "$3"; FALLOS=$((FALLOS + 1)); fi; }

SANOS=$($DOCKER exec "$ETCD" etcdctl --endpoints="${ETCD_URLS:-https://10.0.0.4:2379,https://10.0.0.5:2379,https://10.0.0.6:2379}" \
    --cacert=/tls/ca.crt --cert=/tls/node.crt --key=/tls/node.key --command-timeout=5s endpoint health 2>&1 | grep -c 'is healthy')
ok "miembros de etcd sanos" 3 "$SANOS"
if [ "${1:-}" != etcd ]; then
    LISTA=$($DOCKER exec "$PG" timeout 10 patronictl -c /etc/patroni/patroni.yml list 2>&1)
    echo "$LISTA"
    ok "líderes en marcha" 1 "$(echo "$LISTA" | grep -cE 'Leader +\| running')"
    ok "réplica síncrona en streaming" 1 "$(echo "$LISTA" | grep -cE 'Sync Standby +\| streaming')"
    ok "líneas de tiempo distintas" 1 "$(echo "$LISTA" | awk -F'|' '/Leader|Standby|Replica/ {gsub(/ /,"",$6); print $6}' | sort -u | wc -l | tr -d ' ')"
    ok "parámetros pendientes de reinicio" 0 "$(echo "$LISTA" | grep -c '\*')"
    q() { $DOCKER exec "$PG" psql -U clickclak -d postgres -tAc "$1" | tr -d '\r '; }
    ok "TLS en PostgreSQL" on "$(q 'SHOW ssl')"
    if [ "$(q 'SELECT pg_is_in_recovery()')" = f ]; then
        ok "replicación cifrada" t "$(q 'SELECT bool_and(s.ssl) FROM pg_stat_replication r JOIN pg_stat_ssl s USING (pid)')"
        ok "permisos de pg_rewind en la base postgres" t "$(q "SELECT has_function_privilege('rebobinador', 'pg_read_binary_file(text)', 'EXECUTE')")"
    fi
fi
[ "$FALLOS" -eq 0 ]
