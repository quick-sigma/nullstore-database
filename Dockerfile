# syntax=docker/dockerfile:1.7

# PostgreSQL 19 (GA 2026-11-19) sobre Alpine.
# La imagen oficial 18+ usa:
#   PGDATA  = /var/lib/postgresql/19/docker
#   VOLUME  = /var/lib/postgresql
# Por eso el volumen se monta en /var/lib/postgresql, NO en .../data.
ARG PG_VERSION=19

FROM docker.io/library/postgres:${PG_VERSION}-alpine

LABEL org.opencontainers.image.title="tienda-postgres" \
      org.opencontainers.image.description="PostgreSQL 19 tuneado para un contenedor de 256 MB" \
      org.opencontainers.image.base.name="docker.io/library/postgres:${PG_VERSION}-alpine" \
      org.opencontainers.image.licenses="PostgreSQL"

# ---------------------------------------------------------------------------
# Ajuste para un límite duro de 256 MB (podman run --memory=256m):
#
#   shared_buffers       64 MB  (25 % del límite)
#   max_connections      30     (pool pequeño; cada backend consume RAM)
#   work_mem              4 MB  (por operación y conexión)
#   maintenance_work_mem 32 MB  (VACUUM / CREATE INDEX)
#   autovacuum_work_mem  16 MB  (techo por worker de autovacuum)
#   wal_buffers           2 MB
#   jit                  off    (evita cargar LLVM en un servidor pequeño)
#
# Los flags -c se aplican al arrancar y ganan sobre postgresql.conf.
# Ajusta los valores si cambias --memory (ver README.md):
#   128 MB -> shared_buffers=32MB, maintenance_work_mem=16MB
#   512 MB -> shared_buffers=128MB, maintenance_work_mem=64MB
# ---------------------------------------------------------------------------
CMD ["postgres", \
     "-c", "shared_buffers=64MB", \
     "-c", "effective_cache_size=128MB", \
     "-c", "work_mem=4MB", \
     "-c", "maintenance_work_mem=32MB", \
     "-c", "autovacuum_work_mem=16MB", \
     "-c", "temp_buffers=2MB", \
     "-c", "wal_buffers=2MB", \
     "-c", "max_connections=30", \
     "-c", "autovacuum_max_workers=2", \
     "-c", "max_worker_processes=4", \
     "-c", "max_parallel_workers=2", \
     "-c", "max_parallel_workers_per_gather=1", \
     "-c", "max_parallel_maintenance_workers=1", \
     "-c", "huge_pages=off", \
     "-c", "jit=off"]

# pg_isready usa el usuario/base creados por el entrypoint oficial.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=5 \
    CMD pg_isready -h 127.0.0.1 -p 5432 \
        -U "${POSTGRES_USER:-postgres}" \
        -d "${POSTGRES_DB:-${POSTGRES_USER:-postgres}}"

EXPOSE 5432
