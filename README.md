# PostgreSQL 19 para la Tienda (Podman, 256 MB)

Imagen derivada de `postgres:19-alpine` (PostgreSQL **19.0**, GA 2026-11-19)
con el servidor tuneado para un límite de **256 MB de RAM**.

> PostgreSQL 18 cambió el layout de datos: `PGDATA=/var/lib/postgresql/19/docker`
> y el volumen declarado es `/var/lib/postgresql`. Si montas
> `/var/lib/postgresql/data` la imagen se niega a arrancar (o ignorará el volumen).

## Construir

```bash
podman build --format docker --pull -t tienda-postgres:19 .
```

`--format docker` conserva el `HEALTHCHECK`: Podman 4.x lo ignora al construir
imágenes en formato OCI.

## Requisito del sistema de archivos

`PGDATA` debe vivir en un sistema de archivos con soporte real de permisos
Unix: **ext4, btrfs, xfs o tmpfs**. En NTFS/exFAT montados vía FUSE
(`fuseblk`), PostgreSQL no puede inicializar y falla con:

```text
chmod: /var/lib/postgresql/19/docker: Operation not permitted
initdb: error: could not change permissions of directory
```

Comprueba dónde guarda Podman las imágenes y volúmenes:

```bash
podman info --format '{{.Store.GraphRoot}}'
df -T "$(podman info --format '{{.Store.GraphRoot}}')"
```

Si el `graphroot` está en `fuseblk`, mueve el almacenamiento de Podman a un
disco Linux (o usa un bind mount de datos en ext4/btrfs). No es un problema de
la imagen ni del tuning: es el sistema de archivos.

## Ejecutar

```bash
podman volume create tienda-pgdata

podman run -d --name tienda-postgres \
  --memory=256m --memory-swap=256m \
  --shm-size=64m \
  -e POSTGRES_USER=tienda \
  -e POSTGRES_PASSWORD='cambia-esta-clave' \
  -e POSTGRES_DB=tienda \
  -e TZ=UTC \
  -v tienda-pgdata:/var/lib/postgresql \
  -p 127.0.0.1:5432:5432 \
  tienda-postgres:19
```

- `--memory-swap` igual a `--memory` desactiva swap para el contenedor: si se pasa
  del límite, falla rápido en vez de degradar el host.
- `--shm-size=64m` da espacio a la memoria dinámica compartida de PostgreSQL
  (el límite por defecto de `/dev/shm` en Podman suele ser 64 MB).
- `-p 127.0.0.1:5432:5432` expone la base solo en local. Si el backend corre en
  otro contenedor, usa una red de Podman y no publiques el puerto.

### Volumen de datos

- **Volumen con nombre** (recomendado): `/var/lib/postgresql`, sin `:Z`.
- **Bind mount**: `/ruta/datos:/var/lib/postgresql:Z` (la `:Z` relabela SELinux).
  El directorio debe pertenecer al UID/GID `999:999`; en rootless:
  `podman unshare chown -R 999:999 /ruta/datos`.

## Verificar el tuning

```bash
podman exec tienda-postgres psql -U tienda -d tienda \
  -c "SHOW shared_buffers;" \
  -c "SHOW max_connections;" \
  -c "SHOW work_mem;"

podman stats --no-stream tienda-postgres
```

`podman stats` muestra el uso del cgroup; parte del page cache es reclamable,
así que compara el RSS con el límite y no con el total del host.

## Tabla de ajuste según RAM

Los valores del `Dockerfile` corresponden a la columna de 256 MB. Si cambias el
límite, ajusta también los flags `-c`:

| Límite | `shared_buffers` | `maintenance_work_mem` | `work_mem` | `max_connections` |
| -----: | ---------------: | ---------------------: | ---------: | ----------------: |
| 128 MB |            32 MB |                 16 MB |       2 MB |                20 |
| 256 MB |            64 MB |                 32 MB |       4 MB |                30 |
| 512 MB |           128 MB |                 64 MB |       4 MB |                50 |

Regla práctica: `shared_buffers` ≈ 25 % del límite y deja el resto para
backends, autovacuum, WAL y page cache.

## Conexión desde el backend Rust

```text
postgres://tienda:cambia-esta-clave@127.0.0.1:5432/tienda
```

Con `sqlx`, la URL se pasa en `DATABASE_URL` al arrancar el backend.

## Producción: contraseña como secreto

Evita la contraseña en `podman run` o en el historial del shell:

```bash
printf '%s' 'cambia-esta-clave' | podman secret create tienda_pg_pass -

podman run -d --name tienda-postgres \
  --memory=256m --memory-swap=256m --shm-size=64m \
  -e POSTGRES_USER=tienda -e POSTGRES_DB=tienda \
  -e POSTGRES_PASSWORD_FILE=/run/secrets/pg_pass \
  --secret tienda_pg_pass,type=mount,target=pg_pass \
  -v tienda-pgdata:/var/lib/postgresql \
  -p 127.0.0.1:5432:5432 \
  tienda-postgres:19
```

## Backup y restauración

```bash
# Backup lógico comprimido
podman exec tienda-postgres pg_dump -U tienda -d tienda -Fc > tienda.dump

# Restauración
podman exec -i tienda-postgres pg_restore -U tienda -d tienda --clean --if-exists < tienda.dump
```

## Actualizaciones

- Las versiones menores (19.x) comparten `PGDATA`: basta con reconstruir la
  imagen y recrear el contenedor.
- Un salto de major (19 → 20) requiere `pg_dump`/`pg_restore` o `pg_upgrade`;
  el directorio de datos cambia a `/var/lib/postgresql/20/docker`.
- Reconstruye periódicamente para recibir parches de seguridad:
  `podman build --pull -t tienda-postgres:19 .`
