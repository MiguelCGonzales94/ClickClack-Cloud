# Despliegue continuo a Azure

Un push a `main` con el CI en verde actualiza **los dos nodos de aplicación, uno por vez**, desde GitHub Actions
([`desplegar.yml`](../.github/workflows/desplegar.yml)). Nadie entra a las VM a mano para una actualización normal.

```mermaid
flowchart LR
    P["push a main"] --> CI["CI del commit<br/>(backend, frontends, seguridad)"]
    CI -->|"en verde"| A["Aprobación<br/>(environment produccion)"]
    A --> N1["Nodo 1<br/>construir, recrear, probar"]
    N1 -->|"sano"| N2["Nodo 2<br/>construir, recrear, probar"]
    N1 -->|"falla"| R1["se revierte solo<br/>y el nodo 2 no se toca"]
    N2 --> V["Sondeo público<br/>/salud y manifest"]
```

## Qué actualiza y qué no

| Sí lo hace | No lo toca (sigue siendo manual) |
|---|---|
| Backend, panel administrativo, PWA de campo y proxy Nginx | PostgreSQL con Patroni y etcd |
| Reconstruye las imágenes en cada nodo y recrea solo esos 4 contenedores | Cambios en `infra/ha/`, certificados, `docker-compose.etcd.yml` y monitoreo |
| Prueba de humo local y, si falla, **restaura las imágenes anteriores** | El testigo (`10.0.0.6`) |

Los cambios de base de datos que lleva el backend (migraciones Flyway) se aplican al arrancar el backend, como hasta ahora.
Para cambiar Patroni o la base se sigue usando [`infra/scripts/desplegar-ha.sh`](../infra/scripts/desplegar-ha.sh).

## Cómo protege la alta disponibilidad

1. **No despliega un commit con el CI en rojo**: espera a los workflows de ese commit.
2. **Un nodo por vez**, nodo 1 y luego nodo 2. El balanceador (sondeo `/salud`) saca del reparto al nodo que se está
   recreando; el otro sigue sirviendo.
3. **No despliega sobre un clúster enfermo**: antes de cada nodo corre `scripts/verificar-ha.sh` (etcd, líder, réplica
   síncrona). Si falla, se detiene. En una emergencia: *Run workflow* con **forzar**.
4. **Si el nodo no queda sano, revierte**: restaura las imágenes que corrían antes y vuelve a probar. El workflow termina
   en rojo y **el nodo 2 no se toca**.
5. Un solo despliegue a la vez (`concurrency` en GitHub y `flock` en la VM) y se cancela si quedan menos de 2 GiB libres.

Durante la recreación de cada nodo el balanceador tarda ~10 s en retirarlo (2 sondeos de 5 s): esas pocas peticiones pueden fallar.

## Preparación única

Requisitos en cada nodo (ya se cumplen si se desplegó con `desplegar-ha.sh`): `~/clickclak/infra/.env` y `.env.etcd`,
y el usuario `azureuser` con `sudo` sin contraseña. Los comandos son para PowerShell en tu equipo; `HOST` es
`clickclak-utp.chilecentral.cloudapp.azure.com`.

**1. Crear una llave SSH exclusiva para el despliegue** (sin frase de paso, solo se usa desde GitHub):

```powershell
ssh-keygen -t ed25519 -f $HOME\.ssh\clickclak_deploy -N '""' -C "github-actions-despliegue"
```

**2. Autorizarla en los dos nodos**, entrando con tu llave habitual:

```powershell
Get-Content $HOME\.ssh\clickclak_deploy.pub | ssh -i $HOME\.ssh\clickclak_azure -p 2201 azureuser@HOST "cat >> ~/.ssh/authorized_keys"
Get-Content $HOME\.ssh\clickclak_deploy.pub | ssh -i $HOME\.ssh\clickclak_azure -p 2202 azureuser@HOST "cat >> ~/.ssh/authorized_keys"
```

**3. Fijar las llaves de host** (así GitHub no confía en «la primera vez»):

```powershell
ssh-keyscan -p 2201 HOST | Out-File -Encoding ascii $HOME\.ssh\hosts_despliegue.txt
ssh-keyscan -p 2202 HOST | Out-File -Encoding ascii -Append $HOME\.ssh\hosts_despliegue.txt
```

**4. Crear el environment y los secretos** (requiere `gh auth login`):

```powershell
gh api -X PUT repos/MiguelCGonzales94/ClickClack-Cloud/environments/produccion
Get-Content -Raw $HOME\.ssh\clickclak_deploy | gh secret set SSH_PRIVATE_KEY --env produccion
Get-Content -Raw $HOME\.ssh\hosts_despliegue.txt | gh secret set SSH_KNOWN_HOSTS --env produccion
```

**5. Recomendado: exigir aprobación y limitar la rama.** En GitHub → *Settings → Environments → produccion*: agrega
*Required reviewers* (tú) y, en *Deployment branches*, solo `main`. Así cada despliegue espera tu clic.

Opcional, variables del repositorio si algo difiere: `DEPLOY_HOST`, `DEPLOY_USER` (por defecto `azureuser`) y
`DEPLOY_DIR` (por defecto `clickclak`, relativo al home).

**6. Primera prueba**: *Actions → desplegar → Run workflow*, `nodos = nodo2` (el log de cada paso queda agrupado). Si
termina bien, repite con `ambos` o deja que el siguiente push lo haga.

## Operación

| Quiero | Cómo |
|---|---|
| Desplegar | `git push` a `main` (o *Run workflow*) |
| Ver qué commit corre en un nodo | `cat ~/clickclak/.desplegado` en el nodo |
| Volver a una versión anterior | `git revert <commit>` y push: se despliega como cualquier otro cambio |
| Actualizar un solo nodo | *Run workflow* con `nodo1` o `nodo2` |
| Rotar la llave | Repite los pasos 1, 2 y 4 y borra la antigua de `authorized_keys` |

## Límites y riesgos a conocer

- **Los puertos SSH 2201/2202 deben ser alcanzables desde Internet**: los runners de GitHub no tienen IP fija. Hoy lo son
  (autenticación solo por llave y `fail2ban`). Si algún día el NSG los restringe por IP, el paso de conexión fallará con un
  error claro.
- **El repositorio es público**: por eso el workflow no corre con pull requests, los secretos están en un environment y la
  llave solo sirve para entrar por SSH como `azureuser`. Quien pueda hacer push a `main` puede desplegar código: protege la rama.
- **Las imágenes se construyen en cada nodo** (4 GiB de RAM, de una en una) mientras sirve tráfico. Es lo que ya hacía
  `desplegar-ha.sh construir`; una evolución natural es construir en GitHub y publicar en un registro.
- El envío sobrescribe los archivos **versionados** de `~/clickclak`; `infra/.env`, `.env.etcd` y cualquier archivo propio del
  nodo no están en el commit y se respetan. Un archivo versionado editado a mano en la VM se pierde.
