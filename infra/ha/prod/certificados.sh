#!/bin/sh
# Certificados para el failover automático. Se ejecuta EN EL TESTIGO (donde vive la clave de la CA):
#     sh certificados.sh            (PKI=~/pki por defecto)
# No toca ningún certificado existente: todo queda en $PKI/ha/.
#
# La CA actual no declara `keyUsage` y la imagen nueva (Python 3.13, validación estricta) la rechaza.
# Se REEMITE con la misma clave y el mismo nombre añadiendo ese campo: los certificados que ya existen
# siguen siendo válidos con ella y con la anterior.
set -eu
PKI="${PKI:-$HOME/pki}"
HA="$PKI/ha"
[ -f "$PKI/ca.crt" ] && [ -f "$PKI/ca.key" ] || { echo "Faltan $PKI/ca.crt o ca.key" >&2; exit 1; }
umask 077
mkdir -p "$HA"
DIAS_CA=$(( ($(date -d "$(openssl x509 -in "$PKI/ca.crt" -noout -enddate | cut -d= -f2)" +%s) - $(date +%s)) / 86400 ))

if [ ! -f "$HA/ca.crt" ]; then
    printf '[v3]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\n' > "$HA/ca.ext"
    openssl x509 -x509toreq -in "$PKI/ca.crt" -signkey "$PKI/ca.key" -out "$HA/ca.csr" 2> /dev/null
    openssl x509 -req -in "$HA/ca.csr" -signkey "$PKI/ca.key" -days "$DIAS_CA" -extfile "$HA/ca.ext" -extensions v3 -out "$HA/ca.crt" 2> /dev/null
    rm -f "$HA/ca.csr" "$HA/ca.ext"
    echo "CA reemitida (vence igual que la actual: en $DIAS_CA días)"
fi

emitir() { # $1 = nombre, $2 = IP privada
    d="$HA/$1"
    [ -f "$d/node.crt" ] && { echo "$1: ya existe, no se toca"; return; }
    mkdir -p "$d"
    printf 'subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=IP:%s,IP:127.0.0.1,DNS:localhost,DNS:postgres\n' "$2" > "$d/ext"
    openssl req -newkey rsa:2048 -nodes -subj "/O=ClickClak/CN=$1" -keyout "$d/node.key" -out "$d/csr" 2> /dev/null
    openssl x509 -req -in "$d/csr" -CA "$HA/ca.crt" -CAkey "$PKI/ca.key" -CAcreateserial -days 365 -extfile "$d/ext" -out "$d/node.crt" 2> /dev/null
    rm -f "$d/csr" "$d/ext"
    cp "$HA/ca.crt" "$d/ca.crt"
    echo "$1 ($2): certificado emitido"
}
emitir nodo1 10.0.0.4
emitir nodo2 10.0.0.5
emitir testigo 10.0.0.6
emitir monitor 10.0.0.6
for n in nodo1 nodo2 testigo monitor; do openssl verify -x509_strict -CAfile "$HA/ca.crt" "$HA/$n/node.crt"; done
echo "Copiar cada carpeta SOLO a su servidor, en /etc/clickclak/tls-ha/ (ca.crt, node.crt, node.key)."
