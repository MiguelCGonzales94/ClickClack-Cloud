# Laboratorio local: failover automático con Patroni + etcd

Entorno local donde se probó el failover antes de llevarlo a Azure (el despliegue se describe en el
[README principal](../../README.md)).
Evidencia en `docs/evidencias/failover-automatico-lab/`.

## Versión actual

| Componente | Versión |
|---|---|
| Base de datos | `postgis/postgis:16-3.7` (Debian 13): PostgreSQL 16.16, PostGIS 3.7.0, glibc 2.41 |
| Patroni | 4.0.4 (Python 3.13) |
| etcd | 3.5.21 |
| Cifrado | TLS en etcd, API de Patroni y PostgreSQL |

| Pieza | Contenedores |
|---|---|
| Nodo 1 | `etcd1` + `pg-nodo1` (+ `app1`) |
| Nodo 2 | `etcd2` + `pg-nodo2` (+ `app2`) |
| Testigo | `etcd3` |
| Usuario y balanceador simulados | `cliente`, `sonda` |

## Uso (Git Bash, desde la raíz del proyecto)

```bash
bash infra/ha/generar-certificados.sh      # una vez; quedan en infra/ha/certs/, fuera de git
docker build -t clickclak-backend:ha backend
bash infra/ha/migrar-copia.sh              # clúster clickclak-pg37-mig con una copia de la base local
export COMPOSE_PROJECT_NAME=clickclak-pg37-mig
bash infra/ha/verificar-tls.sh
bash infra/ha/prueba-app.sh                # apaga el nodo primario, con backend (~2 min)
bash infra/ha/prueba-failover.sh           # detiene PostgreSQL y etcd de la primaria (~1,5 min)
bash infra/ha/prueba-escenarios.sh         # otros fallos (~8 min)
```

Estado del clúster y apagado (conserva los datos), desde PowerShell:

```powershell
docker exec clickclak-pg37-mig-pg-nodo1-1 patronictl -c /etc/patroni/patroni.yml list
```

```powershell
docker compose -p clickclak-pg37-mig -f infra/ha/docker-compose.lab.yml -f infra/ha/docker-compose.app.yml --env-file infra/ha/.env.example stop
```

Los laboratorios anteriores (`clickclak-ha*`, `clickclak-tls*`) quedaron detenidos y usan la imagen
vieja: **no arrancarlos con el Compose actual** (reutilizaría sus datos con otra `glibc`).

## Resultados con la versión actual

**Migración** (`pg37-migracion.txt`): copia del volumen de desarrollo local `infra_postgres_data`
(no es la base de Azure). Contenido idéntico en primaria y réplica: 18 tablas (filas y md5),
12 secuencias, 53 índices y 63 restricciones.

**TLS** (`pg37-tls-verificacion.txt`): 13 de 13 comprobaciones; TLS 1.3 y replicación cifrada.

| Canal | Protección |
|---|---|
| etcd con clientes y entre miembros | TLS mutuo: certificado firmado por la CA |
| API de Patroni | HTTPS; las órdenes que cambian algo exigen certificado **y** usuario con clave |
| PostgreSQL | Solo `hostssl`; aplicación, réplica y `pg_rewind` con `verify-full`; mínimo TLS 1.2 |

**Apagado del nodo primario** (sin ejecutar ninguna promoción; el nodo vuelve solo como réplica):

| Prueba | Corte de escritura | Confirmadas / presentes |
|---|---|---|
| Con backend 1 (`pg37-app-1`) | 36 s | 75 / 75 |
| Con backend 2 (`pg37-app-2`) | 36 s | 78 / 78 |
| Contenedores detenidos (`pg37-failover`) | 39,4 s | 96 / 96 |

| Escenario (`pg37-escenarios.txt`) | Mayor corte | Confirmadas / presentes | Dos primarias |
|---|---|---|---|
| Cae la réplica | 8,4 s | 281 / 281 | no |
| Cae el testigo | 4,6 s | 263 / 263 | no |
| Primaria aislada | 40,2 s | 136 / 136 | no |
| Caen testigo y réplica (queda en **solo lectura**) | 65,1 s | 87 / 87 | no |
| `switchover` | 1,8 s | 288 / 288 | no |

El número de primarias se muestrea cada pocos segundos: no demuestra que no existiera un solape más
corto. Las pruebas con backend **no incluyen los ~10 s de detección del balanceador de Azure**.

## Aplicación completa y monitoreo

| Capa | Archivo | Contenido |
|---|---|---|
| Proxy y frontends | `docker-compose.web.yml` | Un juego por nodo, con las plantillas y Dockerfiles de producción |
| Observabilidad | `docker-compose.monitor.yml`, `monitor/` | Prometheus 2.53.0, Alertmanager 0.27.0, blackbox 0.25.0, Grafana 11.2.0, postgres_exporter 0.15.0 |

```bash
export COMPOSE_PROJECT_NAME=clickclak-pg37-mig
bash infra/ha/prueba-web.sh           # páginas, inicio de sesión y failover con la sesión abierta
bash infra/ha/prueba-monitoreo.sh     # alertas durante el apagado del primario
```

| Dirección | Qué es |
|---|---|
| `https://localhost:18443` / `19443` | Nodo 1: app de campo / panel (el navegador advertirá del certificado) |
| `https://localhost:28443` / `29443` | Nodo 2: app de campo / panel |
| `http://localhost:13000` | Grafana (usuario `admin`; clave en `.env.example`) |
| `http://localhost:19090` / `19093` | Prometheus / Alertmanager |

**Web** (`web-1.txt`, `web-2.txt`): páginas y su código en los dos nodos, cabecera `X-Nodo`,
`/actuator` oculto, inicio y cierre de sesión válidos en ambos nodos. Con la sesión abierta y el nodo
primario apagado:

| Prueba | Vuelve a atender | Mayor corte | Peticiones ok / fallidas | Sesión conservada |
|---|---|---|---|---|
| 1 | 51 s | 44 s | 93 / 6 | sí |
| 2 | 32 s | 30 s | 68 / 4 | sí |

El inicio de sesión se probó **por la API a través del proxy**, no escribiendo en el formulario del
navegador. No se probaron WebAuthn, la cola sin conexión ni las pantallas internas.

**Monitoreo** (`monitoreo-1.txt`, `monitoreo-2.txt`): 11 de 11 objetivos arriba, sin alertas con todo
sano; al apagar el primario aparecen `PatroniMiembroCaido`, `EtcdMiembroCaido`, `BackendCaido`,
`NodoFueraDelReparto` y `PostgresSinMetricas` entre 27 y 39 s, `SinReplicaSincrona` hacia los 65 s, y se
apagan solas entre 31 y 52 s después de encender. Captura: `tablero-grafana-tras-4-failovers.jpg` (el
panel de peticiones solo muestra datos cuando hay tráfico). Sin node_exporter ni cAdvisor.

## Resultados de versiones anteriores del laboratorio (imagen 16-3.4)

| Versión | Apagado del primario | Corte | Pérdida de escrituras confirmadas |
|---|---|---|---|
| Sin TLS, clúster vacío (`ensayo-*`) | 5 de 5 | 29,1 a 36,0 s | 0 |
| Sin TLS, con backend (`app-*`) | 5 | 29 a 44 s | 0 |
| Con TLS, con backend (`tls-app-*`) | 3 | 30 a 42 s | 0 |

Con y sin `socketTimeout` y `tcpKeepAlive` **no se vio diferencia medible** (brecha G8 no demostrada);
se mantienen como precaución.

## Problemas encontrados y lo que implican para Azure

1. **`pg_rewind` sin permisos.** Concedidos en la base `clickclak` no sirven: son por base de datos y
   `pg_rewind` se conecta a `postgres`. El nodo caído no volvía y `patronictl list` lo mostraba
   `running`: hay que exigir `streaming` y la misma línea de tiempo. En un clúster creado desde un
   volcado Patroni crea el usuario y sus permisos.
2. **Imagen sin soporte.** `16-3.4` usa Debian 11, cuyo soporte extendido terminó; sus repositorios
   PGDG y de seguridad respondían 404.
3. **Cambio de `glibc`.** La base se migra con **volcado y restauración**, no copiando archivos.
4. **Certificados y Python 3.13.** Valida en modo estricto: sin *Authority Key Identifier* Patroni no
   confía en etcd. **Revisar los certificados actuales de Azure** antes de migrar.
5. **Reglas `CHECK` reescritas.** Al restaurar cambian de forma, no de significado.
6. **Parámetros pendientes** (solo al reutilizar un directorio de datos): reiniciar primero el líder y
   después la réplica.

7. **Falsa alarma de dos primarias.** Prometheus siguió devolviendo el último valor de un nodo apagado
   y se dispararon `DosPrimarias` y `PatroniDosLideres` (`monitoreo-falsa-alarma-dos-primarias.txt`). Las
   muestras guardadas y los registros confirman que el nodo viejo ya no estaba. Las reglas que suman
   roles ahora exigen `up == 1`; se corrigió también `infra/monitoreo/prometheus/alertas.yml` **en esta
   copia**. Conviene llevar ese cambio a Azure.
8. **`PostgresCaido` no cubre un nodo apagado:** su exportador desaparece con él. Se añadió
   `PostgresSinMetricas`.
9. **Clave de Prometheus:** corre como usuario 65534 y no leía su clave; se copia a un volumen con ese
   dueño.

## Lo que este laboratorio NO prueba

- **Watchdog** (`/dev/watchdog` no existe aquí): un Patroni congelado no está cubierto.
- El formulario de inicio de sesión en un navegador, WebAuthn, la cola sin conexión y las pantallas.
- La **base de Azure**: tamaño, roles propios (`monitoreo`, `respaldo`), ranuras y `pg_hba` actuales.
- El apagado real de una VM, el balanceador de Azure, los respaldos y las métricas de las VM.

## Pendiente de seguridad para Azure

- Certificados con las IP privadas y plan de renovación (aquí duran 1 año); clave de la CA solo en el testigo.
- `pg_hba` limitado a las IP de los nodos (aquí admite cualquier origen cifrado).
- etcd sin usuarios ni roles: cualquier certificado de la CA tiene acceso total.
- Exportador de métricas y respaldos con TLS.
- Claves reales en lugar de las de laboratorio.
