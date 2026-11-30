#!/bin/bash
# Comprueba que el monitoreo VE el failover: todo en verde, se apaga el nodo primario, aparecen las
# alertas esperadas y el nuevo líder, se enciende y las alertas se apagan.
#     bash infra/ha/prueba-monitoreo.sh
set -u
export MSYS_NO_PATHCONV=1
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-clickclak-pg37-mig}"
cd "$(dirname "$0")" || exit 1
dc() { docker compose -f docker-compose.lab.yml -f docker-compose.app.yml -f docker-compose.web.yml -f docker-compose.monitor.yml --env-file .env.example "$@"; }
marca() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
# shellcheck disable=SC1091
. ./.env.example
RED="${COMPOSE_PROJECT_NAME}_default"
PROM="http://localhost:19090"
FALLOS=0
ok() { if [ "$2" = "$3" ]; then echo "  [OK] $1 ($3)"; else echo "  [FALLA] $1: esperado $2, obtenido $3"; FALLOS=$((FALLOS+1)); fi; }
rol() { dc exec -T "pg-nodo$1" timeout 3 psql -U clickclak -d postgres -tAc 'select pg_is_in_recovery()' 2>/dev/null | tr -d '\r'; }
disparadas() { curl -s -m 5 "$PROM/api/v1/alerts" | python -I -c 'import sys,json; print(" ".join(sorted({a["labels"]["alertname"] for a in json.load(sys.stdin)["data"]["alerts"] if a["state"]=="firing"})))' | tr -d '\r'; }
valor() { curl -s -m 5 --data-urlencode "query=$1" "$PROM/api/v1/query" | python -I -c 'import sys,json; r=json.load(sys.stdin)["data"]["result"]; print(r[0]["value"][1] if r else "-")' | tr -d '\r'; }

marca "== 0. Levantando el monitoreo"
if [ "$(rol 1)" = f ]; then L=1; else L=2; fi
dc exec -T "pg-nodo$L" psql -v ON_ERROR_STOP=1 -q -U clickclak -d clickclak -v clave="$LAB_METRICAS_CLAVE" <<'SQL'
SELECT 'CREATE ROLE monitoreo' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'monitoreo') \gexec
ALTER ROLE monitoreo WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE PASSWORD :'clave';
GRANT pg_monitor TO monitoreo;
GRANT CONNECT ON DATABASE clickclak TO monitoreo;
SQL
dc up -d >/dev/null 2>&1
SANO=""
for _ in $(seq 1 90); do
    [ "$(valor 'count(up == 1)')" = 11 ] && [ -z "$(disparadas)" ] && { SANO=si; break; }
    sleep 3
done
ok "objetivos arriba (11)" 11 "$(valor 'count(up == 1)')"
ok "sin alertas con todo sano" "" "$(disparadas)"
ok "Grafana responde" 200 "$(curl -s -o /dev/null -w '%{http_code}' -m 5 http://localhost:13000/api/health)"
ok "tablero cargado" 200 "$(curl -s -o /dev/null -w '%{http_code}' -m 5 -u "admin:$LAB_GRAFANA_CLAVE" http://localhost:13000/api/dashboards/uid/failover)"
[ -n "$SANO" ] || { marca "No se parte de un estado sano; no se provoca el fallo."; exit 1; }

if [ "$(rol 1)" = f ]; then L=1; S=2; else L=2; S=1; fi
marca "== 1. Se apaga el nodo$L (primaria)"
T0=$(date +%s)
for s in pg-nodo$L etcd$L app$L proxy$L exportador$L; do docker network disconnect "$RED" "$COMPOSE_PROJECT_NAME-$s-1"; done
dc kill pg-nodo$L etcd$L app$L proxy$L campo$L admin$L exportador$L >/dev/null 2>&1
ESPERADAS="PatroniMiembroCaido EtcdMiembroCaido PostgresSinMetricas BackendCaido NodoFueraDelReparto SinReplicaSincrona"
VISTAS=""
for _ in $(seq 1 60); do
    ahora=$(disparadas)
    for a in $ahora; do case " $VISTAS " in *" $a "*) ;; *) VISTAS="$VISTAS $a"; echo "      +$(( $(date +%s) - T0 )) s  $a" ;; esac; done
    faltan=0; for a in $ESPERADAS; do case " $VISTAS " in *" $a "*) ;; *) faltan=1 ;; esac; done
    [ $faltan = 0 ] && [ "$(valor "patroni_primary{nodo=\"nodo$S\"}")" = 1 ] && break
    sleep 3
done
for a in $ESPERADAS; do ok "alerta $a" si "$(case " $VISTAS " in *" $a "*) echo si ;; *) echo no ;; esac)"; done
ok "el tablero ve al nodo$S como primaria" 1 "$(valor "patroni_primary{nodo=\"nodo$S\"}")"
ok "nunca dos líderes" no "$(case " $VISTAS " in *" PatroniDosLideres "*|*" DosPrimarias "*) echo si ;; *) echo no ;; esac)"

marca "== 2. Se enciende el nodo$L"
for s in etcd$L pg-nodo$L app$L proxy$L exportador$L; do docker network connect --alias "$s" "$RED" "$COMPOSE_PROJECT_NAME-$s-1"; done
dc start etcd$L pg-nodo$L app$L campo$L admin$L proxy$L exportador$L >/dev/null 2>&1
T1=$(date +%s); LIMPIO=no
for _ in $(seq 1 100); do
    resto=$(disparadas | tr ' ' '\n' | grep -vx CambioDeLider | paste -sd' ' -)
    [ -z "$resto" ] && [ "$(valor 'count(up == 1)')" = 11 ] && { LIMPIO=si; break; }
    sleep 3
done
ok "las alertas se apagan solas ($(( $(date +%s) - T1 )) s)" si "$LIMPIO"
[ "$LIMPIO" = si ] || echo "      siguen activas: $(disparadas)"
echo "Comprobaciones fallidas: $FALLOS"
[ "$FALLOS" = 0 ]
