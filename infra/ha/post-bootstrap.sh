#!/bin/sh
# Patroni lo ejecuta UNA vez, al crear el clúster. $1 es la cadena de conexión del superusuario.
set -eu
psql -v ON_ERROR_STOP=1 "$1" -c "CREATE DATABASE clickclak"
