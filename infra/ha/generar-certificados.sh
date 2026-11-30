#!/bin/bash
# CA propia y un certificado por servicio para el LABORATORIO, en infra/ha/certs/ (fuera de git).
#     bash infra/ha/generar-certificados.sh            crea lo que no exista
# Se usa openssl dentro de un contenedor para no depender del sistema. Cada certificado vale como
# servidor y como cliente (etcd exige ambos usos entre sus miembros) y lleva su nombre en el SAN.
# En Azure se usarán las IP privadas en el SAN y la clave de la CA se guardará solo en el testigo.
set -eu
export MSYS_NO_PATHCONV=1
cd "$(dirname "$0")"
mkdir -p certs
DIR="$(pwd -W 2>/dev/null || pwd)/certs"

docker run --rm -i -v "$DIR":/c --entrypoint sh postgis/postgis:16-3.7 -s <<'EOF'
set -eu
cd /c
# La configuración por defecto de openssl ya marca CA:TRUE; repetirlo duplica la extensión y la invalida.
if [ ! -f ca.crt ]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 1095 -subj "/CN=ClickClak Lab CA" \
        -addext "keyUsage=critical,keyCertSign,cRLSign" \
        -keyout ca.key -out ca.crt 2> /dev/null
    echo "CA creada"
fi
for n in etcd1 etcd2 etcd3 pg-nodo1 pg-nodo2 monitor web; do
    [ -f "$n.crt" ] && continue
    # SKI/AKI explícitos: Python 3.13 valida en modo estricto y sin ellos Patroni no confía en etcd
    # (openssl 1.1.1 no los añadía; fue la causa de que el primer arranque con Debian 13 fallara).
    printf 'subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid\nbasicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1\n' "$n" > "$n.ext"
    openssl req -newkey rsa:2048 -nodes -subj "/CN=$n" -keyout "$n.key" -out "$n.csr" 2> /dev/null
    openssl x509 -req -in "$n.csr" -CA ca.crt -CAkey ca.key -CAcreateserial -days 365 -extfile "$n.ext" -out "$n.crt" 2> /dev/null
    rm -f "$n.csr" "$n.ext"
    echo "certificado de $n creado"
done
for n in etcd1 etcd2 etcd3 pg-nodo1 pg-nodo2 monitor web; do openssl verify -x509_strict -CAfile ca.crt "$n.crt"; done
# El proxy espera estos nombres (como los de Let's Encrypt).
mkdir -p web
cp web.crt web/fullchain.pem
cp web.key web/privkey.pem
EOF
