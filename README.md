# ClickClak Cloud

**Proyecto final del curso Servicios Cloud (100000S91T), UTP, sección 43639.**

**Problema.** El personal deslocalizado de Indra Perú registraba su asistencia y sus incidencias por
canales semi-manuales: *«ineficiencia operativa y vulnerabilidad de control debido a la falta de un
sistema centralizado, seguro e interactivo para el registro de asistencia, puntualidad y gestión de
incidencias laborales»*.

**Solución.** ClickClak, un sistema de control de asistencia y gestión de incidencias con marcación
georreferenciada y trabajo sin conexión, sobre una arquitectura en **Azure** altamente disponible,
resiliente, escalable y observable, con **failover automático de la base de datos**.

## Arquitectura

```mermaid
flowchart TB
    U["Usuarios: app de campo (443) y panel (8443)"] --> LB["Azure Load Balancer<br/>sondeo HTTPS /salud"]
    subgraph VNet["Red virtual 10.0.0.0/24 · Chile Central"]
        LB --> N1
        LB --> N2
        subgraph N1["Nodo 1 · 10.0.0.4"]
            A1["Nginx + frontends + backend"]
            P1["Patroni + PostgreSQL"]
            E1["etcd"]
        end
        subgraph N2["Nodo 2 · 10.0.0.5"]
            A2["Nginx + frontends + backend"]
            P2["Patroni + PostgreSQL"]
            E2["etcd"]
        end
        subgraph T["Testigo · 10.0.0.6"]
            E3["etcd (quórum)"]
            M["Prometheus · Alertmanager · Grafana"]
            R["Respaldos"]
        end
        P1 <-->|"replicación síncrona (TLS)"| P2
        E1 <--> E2
        E2 <--> E3
        E1 <--> E3
    end
    R --> B["Azure Blob Storage"]
```

| Capa | Comportamiento |
|---|---|
| Aplicación | **Activo-activo**: el balanceador reparte entre los dos nodos |
| Base de datos | **Activo-pasivo**: una primaria y una réplica síncrona; Patroni elige y promueve solo |
| Quórum | etcd de 3 miembros: tolera la caída de uno |
| Aplicación hacia la base | JDBC con los dos hosts y `targetServerType=primary`: sigue a la primaria sola |
| Fencing | Watchdog por software: reinicia la máquina si Patroni deja de responder siendo líder |

| Servidor (recurso de Azure) | Hostname | Función |
|---|---|---|
| `vm-clickclak` | `clickclak-nodo1` | Aplicación, base de datos y etcd |
| `vm-clickclak-2` | `clickclak-nodo2` | Aplicación, base de datos y etcd |
| `vm-clickclak-3` | `clickclak-testigo` | etcd, monitoreo y respaldos |

El hostname no dice «primaria» ni «réplica» porque ese papel cambia con cada failover.

## Tecnologías

| Capa | Tecnología |
|---|---|
| Backend | Java 21, Spring Boot 3.5, Flyway, JWT, WebAuthn, Micrometer |
| Frontends | React + Vite: panel administrativo y PWA de marcación sin conexión |
| Datos | PostgreSQL 16 + PostGIS 3.7, Patroni 4.0.4, etcd 3.5.21 |
| Contenedores | Docker (multi-etapa, `HEALTHCHECK`, límites de memoria) y Docker Compose |
| Nube | Azure: 3 VM B2als_v2 con Ubuntu 24.04, Load Balancer Standard, VNet, NSG y Blob Storage |
| Observabilidad | Prometheus, Alertmanager, Grafana, blackbox, node-exporter, cAdvisor, postgres_exporter |
| Seguridad | ISO/IEC 27001:2022 y OWASP Top 10: TLS interno verificado, contenedores sin privilegios, Trivy en el CI |

## Resultados medidos

### Failover automático en Azure

| Prueba | Corte de la web | Corte de escritura | Escrituras confirmadas conservadas | Regreso del nodo |
|---|---|---|---|---|
| Apagar la VM primaria desde Azure | 37,6 s | 32,9 s | 416 de 416 | Réplica a los 49 s, solo |
| Congelar Patroni en la primaria (watchdog) | 8,2 s | 8,8 s | 359 de 359 | Réplica a los 65 s, con `pg_rewind` |

En la segunda prueba el corte es menor porque la base siguió escribiendo hasta que la VM se reinició.
La migración al clúster nuevo dejó el servicio cerrado unos **7 min 40 s**, con contenido, índices,
restricciones y roles idénticos al volcado.

### Pruebas anteriores

| Tema | Resultado | Evidencia |
|---|---|---|
| Carga (k6) | 0 % de errores hasta 200 usuarios; con 2 instancias el p95 bajo estrés baja un 73 % (41,8 → 11,4 ms) | [`pruebas-de-carga/`](docs/evidencias/pruebas-de-carga/) |
| Failover manual con guiones (diseño anterior) | RPO 0 y RTO de 30 a 36 s | [`failover-1…`](docs/evidencias/) |
| Respaldo y restauración | Recupera un `DROP TABLE` que la réplica sí copia | [`respaldo-y-restauracion/`](docs/evidencias/respaldo-y-restauracion/) |
| Laboratorio local de failover automático | Fallos de réplica, testigo, red, quórum y cambio planificado | [Laboratorio](infra/ha/README.md) |

## Estructura del repositorio

| Ruta | Contenido |
|---|---|
| [`backend/`](backend/) | API REST (Spring Boot, Java 21, PostgreSQL/PostGIS) |
| [`frontend-admin/`](frontend-admin/) | Panel administrativo (React + Vite) |
| [`frontend-campo/`](frontend-campo/) | PWA de marcación (React + Vite) |
| [`infra/`](infra/) | Compose, Nginx, scripts de despliegue y operación |
| [`infra/ha/`](infra/ha/) | Failover automático: imagen con Patroni, laboratorio local y pruebas |
| [`infra/ha/prod/`](infra/ha/prod/) | Certificados, volcado, restauración, watchdog y simulación de producción |
| [`infra/azure/`](infra/azure/) | Balanceador, testigo y respaldos con Azure CLI |
| [`infra/monitoreo/`](infra/monitoreo/) | Prometheus, alertas, exportadores y tableros de Grafana |
| [`infra/respaldos/`](infra/respaldos/) | Respaldo a Blob y restauración de prueba |
| [`infra/carga/`](infra/carga/) | Guiones de k6 |
| [`.github/workflows/`](.github/workflows/) | Integración continua y escaneo de seguridad |
| [`docs/diagramas/`](docs/diagramas/) | Diagramas de arquitectura |
| [`docs/evidencias/`](docs/evidencias/) | Salidas y capturas de las pruebas |

### Archivos principales del despliegue

| Archivo | Para qué |
|---|---|
| [`infra/docker-compose.ha.yml`](infra/docker-compose.ha.yml) | Nodo de aplicación con Patroni |
| [`infra/docker-compose.etcd.yml`](infra/docker-compose.etcd.yml) | Miembro de etcd (los tres servidores) |
| [`infra/docker-compose.watchdog.yml`](infra/docker-compose.watchdog.yml) | Acceso al watchdog |
| [`infra/ha/prod/patroni.yml`](infra/ha/prod/patroni.yml) | Configuración de Patroni en producción |
| [`infra/scripts/desplegar-ha.sh`](infra/scripts/desplegar-ha.sh) | Despliegue por pasos |
| [`infra/scripts/verificar-ha.sh`](infra/scripts/verificar-ha.sh) | Estado del clúster |
| [`infra/monitoreo/docker-compose.testigo.ha.yml`](infra/monitoreo/docker-compose.testigo.ha.yml) | Monitoreo de Patroni y etcd |
| [`infra/monitoreo/grafana/dashboards/failover.json`](infra/monitoreo/grafana/dashboards/failover.json) | Tablero del failover |

`docker-compose.prod.yml`, `nodos/` y `failover/` pertenecen al **diseño anterior de promoción manual**
y se conservan como referencia. En un nodo con Patroni sus guiones se niegan a ejecutarse.
**No ejecutar a mano `docker compose -f docker-compose.prod.yml up` en esos nodos.**

## Cómo usarlo

### Laboratorio local (Docker y Git Bash)

```bash
bash infra/ha/generar-certificados.sh              # CA y certificados de prueba
docker build -t clickclak-backend:ha backend
docker compose -f infra/ha/docker-compose.lab.yml --env-file infra/ha/.env.example up -d --build
bash infra/ha/prueba-failover.sh                   # apaga la primaria y mide
bash infra/ha/prueba-escenarios.sh                 # réplica, testigo, red, quórum y switchover
bash infra/ha/prod/simular.sh                      # prueba los archivos de producción
```

Requiere descargar las imágenes base. Las claves de `.env.example` son solo de laboratorio. El detalle
(web, monitoreo y migración de una copia de la base) está en [`infra/ha/README.md`](infra/ha/README.md).

### Operación en Azure (en cada servidor, desde `infra/`)

```bash
sh scripts/desplegar-ha.sh etcd        # los tres servidores
sh scripts/desplegar-ha.sh construir   # nodos
sh scripts/desplegar-ha.sh base        # nodos: PostgreSQL con Patroni
sh scripts/desplegar-ha.sh app         # nodos: backend, frontends y proxy
sh scripts/verificar-ha.sh             # líder, réplica síncrona y etcd
```

Los secretos viven en `infra/.env` de cada servidor y **nunca** se versionan.

### Migración desde el diseño anterior

| Paso | Qué se hace |
|---|---|
| 1 | Respaldo con restauración de prueba e instantáneas de los discos |
| 2 | Certificados nuevos ([`certificados.sh`](infra/ha/prod/certificados.sh)), imagen de PostgreSQL y etcd en los tres servidores |
| 3 | Detener la aplicación y exportar la base ([`volcar.sh`](infra/ha/prod/volcar.sh)) |
| 4 | Arrancar Patroni con volúmenes nuevos y restaurar en el líder ([`restaurar-lider.sh`](infra/ha/prod/restaurar-lider.sh)) |
| 5 | Verificar contenido, cambio de primaria y backend antes de abrir el servicio |
| 6 | Monitoreo, respaldos, watchdog ([`watchdog.sh`](infra/ha/prod/watchdog.sh)) y pruebas de fallo |

El volumen anterior se conserva: antes de abrir el servicio se puede volver atrás.

### Problemas encontrados y cómo se resolvieron

| Problema | Solución |
|---|---|
| La imagen `postgis:16-3.4` usaba Debian 11, sin soporte | Imagen 16-3.7; la base se migra exportando y restaurando porque cambia `glibc` |
| La autoridad certificadora no declaraba `keyUsage` y la imagen nueva la rechazaba | Se reemite con la misma clave |
| La extensión `postgis_tiger_geocoder` no existe en 16-3.7 | Se omite al restaurar tras comprobar que nada la usa |
| Permisos de `pg_rewind` concedidos en otra base | Se conceden en la base `postgres` |
| Certificados sin `localhost` y regla de acceso local ausente | Certificados reemitidos y regla añadida en `pg_hba` |
| Ubuntu bloquea la carga automática de `softdog` | Un servicio propio lo carga antes de Docker |
| Métricas antiguas de un nodo apagado simulaban dos primarias | Las reglas y paneles solo cuentan nodos que responden |

### Acceso

| Qué | Dirección |
|---|---|
| App de campo | <https://clickclak-utp.chilecentral.cloudapp.azure.com> |
| Panel administrativo | <https://clickclak-utp.chilecentral.cloudapp.azure.com:8443> |
| Grafana | Solo por túnel SSH al testigo; tablero «ClickClak: failover automático» |

```bash
ssh -i <tu-llave> -p 2203 -L 3000:10.0.0.6:3000 azureuser@clickclak-utp.chilecentral.cloudapp.azure.com
# y abrir http://localhost:3000
```

Los servidores se apagan fuera de las ventanas de prueba, así que las direcciones pueden no responder.

### Demostración del failover

1. Encender los tres servidores y comprobar con `verificar-ha.sh` quién es la primaria.
2. Abrir el tablero de failover en Grafana.
3. Desde el portal de Azure, detener **solo** la VM primaria.
4. Mostrar las alertas, la nueva primaria y que la web vuelve a responder en menos de un minuto.
5. Encender la VM: regresa como réplica sin intervención.

Apagado ordenado al terminar: réplica, primaria y testigo.

## Documentación

| Documento | Contenido |
|---|---|
| Este README | Arquitectura, resultados, operación y pendientes |
| [Laboratorio local](infra/ha/README.md) | Failover automático en local: uso, resultados y problemas |
| [Diagramas](docs/diagramas/) | Físico, lógico, de failover y de red (`.drawio` y `.png`) |
| [Evidencias](docs/evidencias/) | Registros de las pruebas |

Los diagramas describen el **diseño anterior** (replicación asíncrona y promoción manual); el estado
actual es el del esquema de [Arquitectura](#arquitectura).

## Evidencias

| Carpeta en [`docs/evidencias/`](docs/evidencias/) | Qué demuestra |
|---|---|
| `failover-automatico-azure/` | Migración, apagado de la primaria, watchdog, respaldos y monitoreo en Azure |
| `failover-automatico-lab/` | Pruebas del failover automático en local |
| `failover-1…4-*/`, `caida-de-un-backend/` | Ensayos del diseño con promoción manual |
| `respaldo-y-restauracion/` | Respaldo y recuperación |
| `pruebas-de-carga/` | Resultados de k6 |

## Limitaciones y pendientes

- No se ha probado en Azure el aislamiento por red ni la caída del testigo.
- El watchdog está en modo `automatic`.
- etcd usa certificados de cliente, sin usuarios ni roles; los certificados de servidor duran un año y
  no se renuevan solos.
- Las pruebas del CI usan todavía la imagen `postgis:16-3.4`; producción usa 16-3.7.
- Falta actualizar los diagramas al failover automático.
- Las excepciones de `.trivyignore.yaml` caducan el 2026-12-31.
- Las imágenes de los frontends y del proxy usan `nginx:1.30-alpine` en este repositorio (probadas en local);
  en Azure siguen las construidas sobre 1.27 hasta que se vuelvan a desplegar.

## Convención de commits

Los mensajes se escriben **en español** y describen qué cambia y por qué (por ejemplo:
`Agrega el guion de failover con aislamiento de la primaria`). Un commit por cambio coherente; nunca se
versionan secretos ni claves.
