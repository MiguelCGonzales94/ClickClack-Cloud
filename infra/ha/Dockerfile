# PostgreSQL 16 + PostGIS gestionado por Patroni (failover automático).
# Base con soporte: Debian 13 (trixie). La anterior (postgis 16-3.4, Debian 11) ya no recibe parches.
# OJO: cambia glibc respecto de 16-3.4, así que una base existente se migra con volcado y
# restauración (migrar-volcado.sh), nunca reutilizando su directorio de datos.
FROM postgis/postgis:16-3.7

# Patroni va en un entorno virtual propio para no mezclarse con el Python del sistema.
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3-venv \
 && python3 -m venv /opt/patroni \
 && /opt/patroni/bin/pip install --no-cache-dir "patroni[etcd3]==4.0.4" "psycopg[binary]==3.2.3" \
 && rm -rf /var/lib/apt/lists/*

ENV PATH=/opt/patroni/bin:$PATH

COPY patroni.yml /etc/patroni/patroni.yml
COPY entrada.sh post-bootstrap.sh /usr/local/bin/
# Por si el árbol se extrajo con CRLF en Windows.
RUN sed -i 's/\r$//' /etc/patroni/patroni.yml /usr/local/bin/entrada.sh /usr/local/bin/post-bootstrap.sh \
 && chmod 755 /usr/local/bin/entrada.sh /usr/local/bin/post-bootstrap.sh

ENTRYPOINT ["/usr/local/bin/entrada.sh"]
CMD ["/etc/patroni/patroni.yml"]
