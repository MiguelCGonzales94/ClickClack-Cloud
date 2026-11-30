#!/bin/bash
# La aplicación completa (proxy, frontends, inicio de sesión) y el failover visto con una sesión abierta.
#     bash infra/ha/prueba-web.sh
# `sonda` hace de usuario y de balanceador: pregunta /salud a los dos proxies y usa uno sano.
# El usuario es el administrador de la SEMILLA DE DESARROLLO; la contraseña se lee de ese archivo.
set -u
export MSYS_NO_PATHCONV=1
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-clickclak-pg37-mig}"
cd "$(dirname "$0")" || exit 1
dc() { docker compose -f docker-compose.lab.yml -f docker-compose.app.yml -f docker-compose.web.yml --env-file .env.example "$@"; }
marca() { printf '[%s] %s\n' "$(date +%T)" "$*"; }
SEMILLA=../../backend/src/main/resources/db/dev/R__semilla_desarrollo.sql
CORREO=$(sed -n 's/^--[[:space:]]*correo:[[:space:]]*//p' "$SEMILLA" | tr -d '\r')
CLAVE=$(sed -n 's/^--[[:space:]]*contraseña:[[:space:]]*//p' "$SEMILLA" | tr -d '\r')
RED="${COMPOSE_PROJECT_NAME}_default"
FALLOS=0
ok() { if [ "$2" = "$3" ]; then echo "  [OK] $1 ($3)"; else echo "  [FALLA] $1: esperado $2, obtenido $3"; FALLOS=$((FALLOS+1)); fi; }
# web NODO PUERTO RUTA [opciones de curl...]  — se presenta como https://localhost:PUERTO, como un navegador.
web() { n=$1; p=$2; r=$3; shift 3; dc exec -T sonda curl -sk -m 8 --connect-to "localhost:$p:proxy$n:$p" "$@" "https://localhost:$p$r"; }
codigo() { web "$@" -o /dev/null -w '%{http_code}'; }
entrar() { # nodo puerto clave -> cuerpo y código en la última línea
    web "$1" "$2" /api/auth/login -w '\n%{http_code}' -H "Content-Type: application/json" -H "Origin: https://localhost:$2" \
        -d "{\"correo\":\"$CORREO\",\"password\":\"$3\"}"; }
token() { printf '%s' "$1" | head -1 | sed -n 's/.*"token":"\([^"]*\)".*/\1/p'; }
rol() { dc exec -T "pg-nodo$1" timeout 3 psql -U clickclak -d postgres -tAc 'select pg_is_in_recovery()' 2>/dev/null | tr -d '\r'; }
sincrona() { dc exec -T "pg-nodo$1" psql -U clickclak -d postgres -tAc "select count(*) from pg_stat_replication where sync_state = 'sync' and state = 'streaming'" 2>/dev/null | tr -d '\r'; }
fin() { dc exec -T sonda touch /tmp/parar-web 2>/dev/null; }
trap fin EXIT

marca "== 0. Levantando la aplicación completa"
dc up -d app1 app2 sonda campo1 campo2 admin1 admin2 proxy1 proxy2 >/dev/null 2>&1
for _ in $(seq 1 90); do [ "$(codigo 1 443 /salud)" = 200 ] && [ "$(codigo 2 443 /salud)" = 200 ] && break; sleep 2; done

marca "== 1. Frontends y proxy"
for n in 1 2; do
    ok "nodo$n /salud" 200 "$(codigo $n 443 /salud)"
    for p in 443 8443; do
        html=$(web $n $p /)
        ok "nodo$n puerto $p: página" si "$(printf '%s' "$html" | grep -q 'id="root"' && echo si || echo no)"
        js=$(printf '%s' "$html" | grep -oE '/assets/[^"]+\.js' | head -1)
        ok "nodo$n puerto $p: código de la página (${js:-sin archivo})" 200 "$(codigo $n $p "${js:-/no-existe}")"
    done
    ok "nodo$n cabecera X-Nodo" "nodo$n" "$(web $n 443 /salud -D - -o /dev/null | tr -d '\r' | sed -n 's/^[Xx]-[Nn]odo: //p')"
done
ok "/actuator no se publica" 404 "$(codigo 1 443 /actuator/health)"

marca "== 2. Inicio de sesión"
ok "contraseña equivocada" 401 "$(entrar 1 8443 no-es-la-clave | tail -1)"
R=$(entrar 1 8443 "$CLAVE"); ok "administrador entra por el panel (nodo1)" 200 "$(printf '%s' "$R" | tail -1)"
T=$(token "$R")
[ -n "$T" ] || { marca "Sin token: no se puede continuar"; exit 1; }
ok "la sesión del nodo1 sirve en el nodo2" 200 "$(codigo 2 8443 /api/auth/yo -H "Authorization: Bearer $T")"
ok "cierre de sesión en el nodo2" 204 "$(codigo 2 8443 /api/auth/logout -X POST -H "Authorization: Bearer $T" -H "Origin: https://localhost:8443")"
ok "la sesión cerrada ya no sirve en el nodo1" 401 "$(codigo 1 8443 /api/auth/yo -H "Authorization: Bearer $T")"
R=$(entrar 2 443 "$CLAVE"); ok "entra por la app de campo (nodo2)" 200 "$(printf '%s' "$R" | tail -1)"
T=$(token "$R")

marca "== 3. Failover con la sesión abierta"
if [ "$(rol 1)" = f ]; then L=1; S=2; else L=2; S=1; fi
for _ in $(seq 1 60); do [ "$(sincrona $L)" = 1 ] && break; sleep 2; done
[ "$(sincrona $L)" = 1 ] || { marca "La réplica no está sincronizada"; exit 1; }
dc exec -T sonda rm -f /tmp/parar-web /tmp/web.log
dc exec -d -e T="$T" sonda sh -c '
    i=0
    while [ ! -f /tmp/parar-web ]; do
        i=$((i+1)); d=-
        h1=$(curl -sk -o /dev/null -w "%{http_code}" -m 3 https://proxy1/salud)
        h2=$(curl -sk -o /dev/null -w "%{http_code}" -m 3 https://proxy2/salud)
        if [ "$h1" = 200 ] && [ "$h2" = 200 ]; then d=$((i % 2 + 1)); elif [ "$h1" = 200 ]; then d=1; elif [ "$h2" = 200 ]; then d=2; fi
        c=000
        [ $d != - ] && c=$(curl -sk -o /dev/null -w "%{http_code}" -m 8 -H "Authorization: Bearer $T" https://proxy$d/api/auth/yo)
        echo "$(date +%s) $d $c" >> /tmp/web.log
        sleep 0.5
    done'
sleep 10
marca "primaria = nodo$L: se apaga el nodo completo"
CONT="pg-nodo$L etcd$L app$L proxy$L campo$L admin$L"
T0=$(date +%s)
for s in pg-nodo$L etcd$L app$L proxy$L; do docker network disconnect "$RED" "$COMPOSE_PROJECT_NAME-$s-1"; done
dc kill $CONT >/dev/null 2>&1
VOLVIO=""
for _ in $(seq 1 150); do [ "$(rol $S)" = f ] && [ "$(codigo $S 443 /salud)" = 200 ] && { VOLVIO=$(( $(date +%s) - T0 )); break; }; sleep 1; done
ok "el nodo$S vuelve a atender" si "$([ -n "$VOLVIO" ] && echo si || echo no)"
ok "la sesión sigue abierta en el nodo$S" 200 "$(codigo $S 443 /api/auth/yo -H "Authorization: Bearer $T")"
ok "se puede iniciar sesión con el nodo$L apagado" 200 "$(entrar $S 8443 "$CLAVE" | tail -1)"
sleep 10

marca "== 4. Se enciende el nodo$L"
for s in etcd$L pg-nodo$L app$L; do docker network connect --alias "$s" "$RED" "$COMPOSE_PROJECT_NAME-$s-1"; done
docker network connect --alias "proxy$L" "$RED" "$COMPOSE_PROJECT_NAME-proxy$L-1"
dc start etcd$L pg-nodo$L app$L campo$L admin$L proxy$L >/dev/null 2>&1
REGRESO=no
for _ in $(seq 1 120); do
    [ "$(rol $L)" = t ] && [ "$(sincrona $S)" = 1 ] && [ "$(codigo $L 443 /salud)" = 200 ] && { REGRESO=si; break; }
    sleep 1
done
ok "el nodo$L vuelve solo como réplica y atiende" si "$REGRESO"
sleep 8; fin; sleep 10
dc exec -T sonda cat /tmp/web.log | tr -d '\r' > /tmp/web.log.local
echo "  atiende_de_nuevo_a_los_s : ${VOLVIO:-no}"
echo "  mayor_corte_visto_s      : $(awk '$3==200{if (p != "" && $1-p > m) m=$1-p; p=$1} END{print m+0}' /tmp/web.log.local)"
echo "  peticiones ok / fallidas : $(awk '$3==200' /tmp/web.log.local | wc -l | tr -d ' ') / $(awk '$3!=200' /tmp/web.log.local | wc -l | tr -d ' ')"
ok "ninguna petición autenticada rechazada (401/403)" 0 "$(awk '$3==401 || $3==403' /tmp/web.log.local | wc -l | tr -d ' ')"
echo "Comprobaciones fallidas: $FALLOS"
[ "$FALLOS" = 0 ]
