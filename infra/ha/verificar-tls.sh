#!/bin/bash
# Comprueba que el cifrado se EXIGE, no solo que está disponible: lo correcto entra y lo incorrecto se
# rechaza. Sobre un clúster en marcha:  COMPOSE_PROJECT_NAME=<proyecto> bash infra/ha/verificar-tls.sh
set -u
export MSYS_NO_PATHCONV=1
export COMPOSE_PROJECT_NAME="${COMPOSE_PROJECT_NAME:-clickclak-pg37-mig}"
cd "$(dirname "$0")" || exit 1
dc() { docker compose -f docker-compose.lab.yml --env-file .env.example "$@"; }
FALLOS=0
espera() { # $1 = si|no (debe funcionar o ser rechazado), $2 = descripción, resto = orden
    quiere="$1"; que="$2"; shift 2
    salida=$("$@" 2>&1); r=$?
    if { [ "$quiere" = si ] && [ $r = 0 ]; } || { [ "$quiere" = no ] && [ $r != 0 ]; }; then v=OK; else v=FALLA; FALLOS=$((FALLOS+1)); fi
    printf '  [%s] %s (%s)\n' "$v" "$que" "$([ $r = 0 ] && echo aceptado || echo rechazado)"
    [ $v = FALLA ] && printf '%s\n' "$salida" | tail -3
    return 0
}
L=1; [ "$(dc exec -T pg-nodo1 psql -U clickclak -d postgres -tAc 'select pg_is_in_recovery()' | tr -d '\r')" = f ] || L=2
BASE="host=pg-nodo$L dbname=clickclak user=clickclak connect_timeout=3"
sql() { dc exec -T cliente psql "$BASE $1" -tAc 'select 1'; }
etcdc() { dc exec -T etcd3 etcdctl --endpoints=https://etcd1:2379,https://etcd2:2379,https://etcd3:2379 --command-timeout=4s "$@"; }
# curl no está en las imágenes de la base: se usa Python dentro del nodo.
api() { # $1 = ruta, $2 = método, $3 = ca|cert|clave|ambos|nada
    dc exec -T pg-nodo2 /opt/patroni/bin/python -c '
import base64, os, ssl, sys, urllib.request
ruta, metodo, modo = sys.argv[1:]
ctx = ssl.create_default_context(cafile="/etc/patroni/tls/ca.crt")
if modo in ("cert", "ambos"): ctx.load_cert_chain("/etc/patroni/tls/node.crt", "/etc/patroni/tls/node.key")
esquema = "http" if modo == "nada" else "https"
peticion = urllib.request.Request(f"{esquema}://pg-nodo1:8008{ruta}", method=metodo, data=b"{}" if metodo == "POST" else None)
if modo in ("clave", "ambos"):
    par = os.environ["PATRONI_RESTAPI_USERNAME"] + ":" + os.environ["PATRONI_RESTAPI_PASSWORD"]
    peticion.add_header("Authorization", "Basic " + base64.b64encode(par.encode()).decode())
urllib.request.urlopen(peticion, context=ctx if esquema == "https" else None, timeout=4)
' "$1" "$2" "$3"
}

echo "PostgreSQL (primaria nodo$L)"
espera si "conexión con TLS verificado (verify-full)"      sql "sslmode=verify-full sslrootcert=/tls/ca.crt"
espera no "conexión sin cifrar"                            sql "sslmode=disable"
espera no "conexión verificando con otra CA"               sql "sslmode=verify-full sslrootcert=/etc/ssl/certs/ca-certificates.crt"
VERSION=$(dc exec -T cliente psql "$BASE" -tAc 'select version from pg_stat_ssl where pid = pg_backend_pid()' | tr -d '\r')
echo "      protocolo negociado: ${VERSION:-ninguno}"
SIN=$(dc exec -T "pg-nodo$L" psql -U clickclak -d postgres -tAc "select count(*) filter (where s.ssl) || ' de ' || count(*) from pg_stat_replication r join pg_stat_ssl s using (pid)" | tr -d '\r')
espera si "replicación cifrada: $SIN"                     test "$SIN" = "1 de 1"
echo "etcd"
espera si "con certificado de cliente"                     etcdc --cacert=/tls/ca.crt --cert=/tls/node.crt --key=/tls/node.key endpoint health
espera no "sin certificado de cliente"                     etcdc --cacert=/tls/ca.crt endpoint health
espera no "por http sin cifrar"                            dc exec -T etcd3 etcdctl --endpoints=http://etcd1:2379 --command-timeout=4s endpoint health
echo "API de Patroni"
espera si "consulta de estado por HTTPS"                   api /patroni GET ca
espera no "por http sin cifrar"                            api /patroni GET nada
espera no "orden de recarga sin credenciales"              api /reload POST ca
espera no "orden de recarga solo con certificado"          api /reload POST cert
espera no "orden de recarga solo con usuario y clave"      api /reload POST clave
espera si "orden de recarga con certificado y clave"       api /reload POST ambos
echo "Comprobaciones fallidas: $FALLOS"
[ "$FALLOS" = 0 ]
