# Migraciones

## Orden de aplicación

Base (issues #1/#2):

```bash
psql -v ON_ERROR_STOP=1 -1 -f schemas/products.sql
```

Índices de catálogo (issue #4):

```bash
psql -v ON_ERROR_STOP=1 -1 -f migrations/0004_catalog_indexes.sql
```

En una base existente solo se aplica `0004`; no se vuelve a ejecutar la base.

## Convenciones

- Los archivos son DDL plano, **sin `IF NOT EXISTS`**. Si una migración se
  aplica dos veces, falla ruidosamente. Eso evita el caso silencioso de
  "el índice existe con la definición vieja".
- Cada migración es un cambio atómico de un issue.
- Para producción, ejecutar los `CREATE INDEX` con `CONCURRENTLY`, fuera de
  transacción (sin `psql -1`). Si un `CONCURRENTLY` falla, puede dejar un
  índice `INVALID`; hay que `DROP INDEX` y reintentar.
- En una base nueva, sembrar los datos **antes** de `0004` acelera la carga:
  los GIN y los índices de catálogo se construyen una sola vez al final.
  Ver `bench/README.md`.
- `ANALYZE` después de una carga masiva o de aplicar índices nuevos.

## Estado

| Migración | Issue | Contenido |
|---|---|---|
| `schemas/products.sql` | #1, #2 | Tabla `products`, métricas, triggers base |
| `0004_catalog_indexes.sql` | #4 | Índices de catálogo, GIN, ranking y fillfactor |

Las tablas relacionadas (#5a) y los triggers de relaciones (#3) tendrán sus
propias migraciones.
