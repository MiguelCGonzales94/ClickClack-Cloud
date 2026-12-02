#!/bin/sh
# Actualiza la APLICACIÓN (backend, frontends y proxy) en ESTE nodo, sin tocar PostgreSQL/Patroni ni etcd.
# Se ejecuta EN la VM, desde infra/. Lo invoca el workflow .github/workflows/desplegar.yml, un nodo
# por vez (nodo 1 y después nodo 2, para que el balanceador siempre tenga un nodo sirviendo):
#     sh scripts/actualizar-app.sh [sha-del-commit]
#
# Qué hace, en orden:
#   1. Se niega a correr si el clúster ya está degradado (scripts/verificar-ha.sh), salvo FORZAR=1.
#   2. Guarda qué imágenes corren hoy, para poder volver atrás.
#   3. Construye las imágenes de una en una (la VM tiene 4 GiB). Si una falla, no se toca nada.
#   4. Recrea backend, frontends y proxy, y espera a que queden sanos.
#   5. Prueba de humo contra el proxy local. Si algo falla, restaura las imágenes anteriores.
#
# Qué NO hace a propósito: no recrea postgres ni etcd. Los cambios en infra/ha, en Patroni o en los
# certificados siguen siendo manuales (scripts/desplegar-ha.sh). Termina con código distinto de 0 si
# la actualización falló, haya podido revertir o no.
set -eu
cd "$(dirname "$0")/.."

SHA="${1:-desconocido}"
SERVICIOS="backend frontend-admin frontend-campo proxy"
DOCKER="sudo docker"

# Un solo despliegue a la vez en este nodo.
exec 9> /tmp/clickclak-actualizar.lock
flock -n 9 || { echo "Ya hay un despliegue en curso en este nodo." >&2; exit 1; }

# Identidad del nodo: igual que scripts/desplegar-ha.sh.
IP_NODO="${IP_NODO:-$(hostname -I | tr ' ' '\n' | grep -E '^10\.0\.0\.[456]$' | head -1)}"
case "$IP_NODO" in
    10.0.0.4) ETCD_NOMBRE=nodo1 ;;
    10.0.0.5) ETCD_NOMBRE=nodo2 ;;
    10.0.0.6) echo "El testigo no ejecuta la aplicación." >&2; exit 1 ;;
    *) echo "Esta máquina no tiene una IP prevista (10.0.0.4 o .5)." >&2; exit 1 ;;
esac
[ -f .env ] || { echo "Falta infra/.env" >&2; exit 1; }
APP="sudo env IP_NODO=$IP_NODO ETCD_NOMBRE=$ETCD_NOMBRE docker compose -f docker-compose.ha.yml --env-file .env"
[ -f /etc/clickclak/watchdog-activo ] && APP="$APP -f docker-compose.watchdog.yml"

paso() { printf '\n== %s\n' "$1"; }
codigo() { curl -ks -m 20 -o /dev/null -w '%{http_code}' "$@" || true; }

# Espera a que el contenedor del servicio esté sano (o, si no define HEALTHCHECK, en marcha).
esperar_sano() { # $1 = servicio, $2 = segundos máximos
    t=0; estado=ausente
    while [ "$t" -lt "$2" ]; do
        estado=$($DOCKER inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{if .State.Running}}running{{else}}detenido{{end}}{{end}}' "clickclak-$1-1" 2> /dev/null || echo ausente)
        case "$estado" in
            healthy|running) echo "OK     $1: $estado"; return 0 ;;
            unhealthy|detenido) break ;;
        esac
        sleep 3; t=$((t + 3))
    done
    echo "FALLA  $1: no quedó sano ($estado)" >&2
    return 1
}

# Reintenta unos segundos: el proxy y el backend tardan en responder tras recrearse.
verificar_url() { # $1 = descripción, $2 = código esperado, resto = argumentos de curl
    desc=$1; esperado=$2; shift 2; n=0; obtenido=000
    while [ "$n" -lt 10 ]; do
        obtenido=$(codigo "$@")
        if [ "$obtenido" = "$esperado" ]; then printf 'OK     %s\n' "$desc"; return 0; fi
        n=$((n + 1)); sleep 3
    done
    printf 'FALLA  %s (esperado %s, obtenido %s)\n' "$desc" "$esperado" "$obtenido" >&2
    return 1
}

prueba_humo() {
    fallos=0
    verificar_url "salud del backend a través del proxy" 200 https://localhost/salud || fallos=1
    verificar_url "app de campo (443)" 200 https://localhost/ || fallos=1
    verificar_url "PWA: manifest" 200 https://localhost/manifest.webmanifest || fallos=1
    verificar_url "panel administrativo (8443)" 200 https://localhost:8443/ || fallos=1
    verificar_url "la API exige token" 401 https://localhost/api/incidencias/mias || fallos=1
    return "$fallos"
}

# ---------------------------------------------------------------- comprobaciones previas
paso "Nodo $ETCD_NOMBRE ($IP_NODO): comprobaciones previas"
LIBRE_KB=$(df -Pk / | awk 'NR==2 {print $4}')
if [ -n "$LIBRE_KB" ] && [ "$LIBRE_KB" -lt 2097152 ]; then
    echo "Menos de 2 GiB libres en /: se cancela para no dejar el nodo sin espacio a mitad de la construcción." >&2
    exit 1
fi
if [ "${FORZAR:-0}" = 1 ]; then
    echo "FORZAR=1: se omite la comprobación del clúster."
else
    sh scripts/verificar-ha.sh || {
        echo "El clúster no está sano: no se despliega encima de un problema. Corrige primero o usa FORZAR=1." >&2
        exit 1
    }
fi

# ---------------------------------------------------------------- imágenes actuales (para volver atrás)
PREVIAS=$(mktemp -d)
trap 'rm -rf "$PREVIAS"' EXIT
for s in $SERVICIOS; do
    $DOCKER inspect -f '{{.Image}}' "clickclak-$s-1" > "$PREVIAS/$s.id" 2> /dev/null || : > "$PREVIAS/$s.id"
    $DOCKER inspect -f '{{.Config.Image}}' "clickclak-$s-1" > "$PREVIAS/$s.nombre" 2> /dev/null || : > "$PREVIAS/$s.nombre"
done

# ---------------------------------------------------------------- construcción (no toca lo que corre)
paso "Construyendo imágenes ($SHA)"
for s in $SERVICIOS; do
    echo "-- $s"
    $APP build "$s"
done

# ---------------------------------------------------------------- recreación
# Dentro de una función usada en un `if`, `set -e` no corta: cada paso lleva `|| return 1`.
aplicar() {
    $APP up -d --no-deps backend || return 1
    esperar_sano backend 300 || return 1
    $APP up -d --no-deps frontend-admin frontend-campo || return 1
    esperar_sano frontend-admin 90 || return 1
    esperar_sano frontend-campo 90 || return 1
    # Nginx resuelve los nombres de los upstream al arrancar: hay que recrearlo tras recrear los demás.
    $APP up -d --no-deps --force-recreate proxy || return 1
    esperar_sano proxy 60 || return 1
    prueba_humo || return 1
}

revertir() {
    echo "!! La actualización falló: se restauran las imágenes anteriores." >&2
    hubo=0
    for s in $SERVICIOS; do
        id=$(cat "$PREVIAS/$s.id"); nombre=$(cat "$PREVIAS/$s.nombre")
        [ -n "$id" ] && [ -n "$nombre" ] || continue
        case "$nombre" in *:*) ref=$nombre ;; *) ref="$nombre:latest" ;; esac
        $DOCKER tag "$id" "$ref" || return 1
        hubo=1
    done
    [ "$hubo" = 1 ] || { echo "No había una versión anterior que restaurar." >&2; return 1; }
    $APP up -d --no-deps --no-build backend frontend-admin frontend-campo || return 1
    esperar_sano backend 300 || return 1
    $APP up -d --no-deps --no-build --force-recreate proxy || return 1
    prueba_humo
}

paso "Recreando contenedores"
if aplicar; then
    echo "$SHA $(date -u +%Y-%m-%dT%H:%M:%SZ)" > ../.desplegado
    $DOCKER image prune -f > /dev/null 2>&1 || true
    paso "Estado final"
    $APP ps
    echo
    echo "Nodo $ETCD_NOMBRE actualizado a $SHA."
else
    if revertir; then
        echo "REVERTIDO: el nodo $ETCD_NOMBRE volvió a la versión anterior y responde bien." >&2
    else
        echo "LA REVERSIÓN TAMBIÉN FALLÓ en $ETCD_NOMBRE: revisar a mano ($APP ps, logs). El otro nodo no se ha tocado." >&2
    fi
    exit 1
fi
