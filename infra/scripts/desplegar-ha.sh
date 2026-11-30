#!/bin/sh
# Despliegue de un servidor con failover automático. Se ejecuta EN la VM, desde infra/, por pasos:
#     sh scripts/desplegar-ha.sh etcd        (en los tres servidores) levanta el miembro de etcd
#     sh scripts/desplegar-ha.sh construir   (nodos) construye las imágenes, de una en una; no arranca nada
#     sh scripts/desplegar-ha.sh base        (nodos) arranca PostgreSQL con Patroni
#     sh scripts/desplegar-ha.sh app         (nodos) arranca backend, frontends y proxy
# Necesita los certificados en /etc/clickclak/tls-ha/ (ver ha/prod/certificados.sh).
set -eu
cd "$(dirname "$0")/.."

IP_NODO="${IP_NODO:-$(hostname -I | tr ' ' '\n' | grep -E '^10\.0\.0\.[456]$' | head -1)}"
case "$IP_NODO" in
    10.0.0.4) ETCD_NOMBRE=nodo1 ;;
    10.0.0.5) ETCD_NOMBRE=nodo2 ;;
    10.0.0.6) ETCD_NOMBRE=testigo ;;
    *) echo "Esta máquina no tiene una IP prevista (10.0.0.4, .5 o .6)." >&2; exit 1 ;;
esac
export IP_NODO ETCD_NOMBRE
for f in ca.crt node.crt node.key; do
    sudo test -f "/etc/clickclak/tls-ha/$f" || { echo "Falta /etc/clickclak/tls-ha/$f" >&2; exit 1; }
done
printf 'IP_NODO=%s\nETCD_NOMBRE=%s\n' "$IP_NODO" "$ETCD_NOMBRE" > .env.etcd
APP="sudo env IP_NODO=$IP_NODO ETCD_NOMBRE=$ETCD_NOMBRE docker compose -f docker-compose.ha.yml --env-file .env"
[ -f /etc/clickclak/watchdog-activo ] && APP="$APP -f docker-compose.watchdog.yml"

exigir_secretos() {
    [ "$ETCD_NOMBRE" != testigo ] || { echo "El testigo no ejecuta la aplicación." >&2; exit 1; }
    [ -f .env ] || { echo "Falta infra/.env" >&2; exit 1; }
    for v in DOMINIO DB_PASSWORD JWT_SECRET REPLICA_PASSWORD METRICAS_CLAVE RESPALDO_CLAVE REWIND_CLAVE PATRONI_API_CLAVE; do
        grep -q "^$v=." .env || { echo "Falta $v en infra/.env (debe ser IGUAL en los dos nodos)." >&2; exit 1; }
    done
}

case "${1:-}" in
    etcd)
        sudo docker compose -f docker-compose.etcd.yml --env-file .env.etcd up -d
        echo "Miembro $ETCD_NOMBRE arrancado. Con los tres en marcha: sh scripts/verificar-ha.sh etcd" ;;
    construir)
        exigir_secretos
        for s in postgres backend frontend-admin frontend-campo proxy; do echo "== construyendo $s"; $APP build "$s"; done ;;
    base)
        exigir_secretos
        $APP up -d --wait postgres
        echo "PostgreSQL gestionado por Patroni en marcha." ;;
    app)
        exigir_secretos
        chmod +x nginx/10-seleccionar-certificado.envsh
        $APP up -d
        $APP up -d --force-recreate --no-deps proxy
        $APP ps ;;
    *) echo "Uso: sh scripts/desplegar-ha.sh {etcd|construir|base|app}" >&2; exit 2 ;;
esac
