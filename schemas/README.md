# Esquema de productos y métricas

## Orden de aplicación

Base (issues #1/#2):

```bash
psql -v ON_ERROR_STOP=1 -1 -f schemas/products.sql
```

Índices de catálogo (issue #4):

```bash
psql -v ON_ERROR_STOP=1 -1 -f migrations/0004_catalog_indexes.sql
```

Tablas relacionadas del catálogo (issue #5a):

```bash
psql -v ON_ERROR_STOP=1 -1 -f migrations/0005_catalog_relations.sql
```

Pruebas de la migración (transacción con ROLLBACK):

```bash
psql -v ON_ERROR_STOP=1 -f tests/0005_catalog_relations.sql
```

En una base existente solo se aplican las migraciones pendientes; no se vuelve
a ejecutar la base.
En producción, los `CREATE INDEX` van con `CONCURRENTLY` fuera de transacción.
Si un `CONCURRENTLY` falla puede dejar un índice `INVALID`: `DROP INDEX` y
reintentar. Ver `migrations/README.md`.

`schemas/products.sql` es la base canónica de #1/#2; los issues posteriores se
añaden como migraciones separadas.

Los permisos por servicio son un paso separado, solo cuando existan los roles
`storefront`, `checkout` y `analytics`:

```bash
psql -v ON_ERROR_STOP=1 -f schemas/grants.sql
```

Los jobs de rollup/retención se configuran con `jobs/pg_cron.sql` o con el
fallback del sistema operativo descrito en `jobs/README.md`.

## Objetos incluidos

- `products`, `product_status`, índices únicos, `search_vector` y trigger de `updated_at`.
- `product_metrics`: rollup ancho por producto; `rating_avg` es `VIRTUAL`.
- `product_metric_daily`: shards diarios por producto/métrica/día.
- `product_metric_carryover`: totales de días podados; no truncar.
- `metric_day()`, `run_metrics_rollup()`, `run_metrics_retention()`.
- Trigger `products_notify_catalog` (`pg_notify('catalog_changed', ...)`) e
  índice `products_updated_at_idx` para el poll por watermark.
- `categories`, `brands`, `tags`, `product_categories`, `product_tags`,
  `product_images` y `product_revisions` (migración `0005`).

### Catálogo relacional

- `categories` usa soft delete (`deleted_at`) y `parent_id` con
  `ON DELETE SET NULL`; el check solo impide auto-padre.
- `brands` y `tags` son hard delete; `products.brand_id` queda en `NULL` y
  `product_tags` cae en cascada.
- `product_categories` es la fuente de verdad de la pertenencia, incluida la
  primaria (`is_primary` + índice único parcial). `products.category_id` es una
  **caché** mantenida por `product_categories_sync_primary` para filtros
  rápidos; la API debe escribir la primaria en `product_categories`, no
  directamente en `products.category_id`.
- **Contrato de primaria:** el único parcial es inmediato, no `DEFERRABLE`.
  Para reasignar, primero desmarcar la primaria actual y luego marcar la nueva,
  en una transacción. Aplica igual a `product_images.is_primary`.
- `product_images` permite una sola imagen primaria por producto (índice único
  parcial); dimensiones desconocidas `NULL`, informadas `> 0`.
- `product_revisions` es append-only, usa `bigserial`, `snapshot` debe ser un
  objeto JSON y `changed_fields` no puede estar vacío ni contener `NULL`.
- `products.category_id` y `products.brand_id` ya tienen FK con
  `ON DELETE SET NULL`.
- Los triggers de `updated_at` de categorías/marcas y los de relaciones
  (`product_images`, `product_categories`, `product_tags`) se añaden en
  `0006_catalog_triggers.sql` (#3).
- `categories_parent_check` solo bloquea la auto-referencia; los ciclos
  profundos se validan con consulta recursiva en la aplicación.
- Variantes e inventario quedan en #10, bloqueados por D1.

Decisiones y trade-offs completos: `docs/adr/0005-catalog-relations.md`.

### Índices y búsqueda full-text

Los índices de catálogo viven en `migrations/0004_catalog_indexes.sql` y están
probados en `bench/` (200k filas, `EXPLAIN ANALYZE` y auditoría de uso).

- Catálogo público: `products_catalog_idx (published_at DESC, id DESC)`,
  `products_category_published_idx`, `products_brand_published_idx` y
  `products_price_idx`, con `WHERE deleted_at IS NULL AND status = 'active'`.
  Los predicados constantes van en el `WHERE`, no en la clave. `id DESC` es el
  desempate estable para keyset pagination.
- `products_created_at_idx` es para admin/imports que ordenan por fecha de alta
  e incluyen borrados. Las novedades públicas usan `id DESC` (UUIDv7) y el PK;
  no se duplica ese índice.
- `products_deleted_at_idx` parcial `WHERE deleted_at IS NOT NULL`.
- `products_updated_at_idx` cubre `ORDER BY updated_at DESC` con backward scan.
- Full-text: `products_search_vector_gin_idx` parcial `WHERE deleted_at IS NULL`.
- Facetas: `products_attributes_gin_idx` con `jsonb_path_ops`, parcial. Las
  facetas usan `@>`; si se necesitan `?`/`?|`/`?&`, cambiar a `jsonb_ops`.
- Ranking: `product_metrics_views_idx`, `product_metrics_cart_idx` y
  `product_metrics_activity_idx` (este último parcial
  `WHERE last_activity_at IS NOT NULL`). Evidencia en
  `bench/plans/explain.txt`. Si la cabeza del ranking acumula drafts/borrados,
  la solución es una vista materializada (spec v2 §D.2), no otro índice.
- `rating_avg` es VIRTUAL y no se puede indexar. Para ordenar por rating,
  indexar una expresión sobre `rating_sum`/`rating_count` (no sobre la columna
  generada), o añadir un `rating_score` STORED en una migración futura.
- `products` usa `fillfactor = 100`: con ~13 índices HOT está muerto y reservar
  el 10 % no compra nada. El HOT que importa está en `product_metric_daily` y
  en `product_inventory` cuando llegue.
- En una base viva, `CREATE INDEX CONCURRENTLY` fuera de transacción; si falla,
  puede dejar el índice `INVALID`: `DROP INDEX` y reintentar.

Publicación programada: `status = 'active'` permite `published_at` futuro. Las
consultas públicas añaden `published_at <= now()`; el índice parcial no puede
incluir `now()` (no es inmutable), pero el índice sobre `published_at` resuelve
el rango.

Búsqueda: para recencia usar `ORDER BY published_at DESC, id DESC`; para
relevancia usar `ts_rank(...) DESC, published_at DESC`. El primer caso puede
usar el índice de catálogo y filtrar en el heap para términos amplios; el
segundo usa GIN. Ejemplo:

```sql
SELECT id, slug, name
FROM products
WHERE search_vector @@ websearch_to_tsquery('spanish', 'camiseta')
  AND status = 'active'
  AND deleted_at IS NULL
ORDER BY ts_rank(search_vector, websearch_to_tsquery('spanish', 'camiseta')) DESC,
         published_at DESC
LIMIT 20;
```

Auditoría: `bench/index_audit.sql`; regla `idx_scan = 0` tras la suite ⇒
eliminar, salvo PK/UNIQUE que existen por integridad. Convención: `*_at` es un
instante de negocio (`created_at`, `published_at`, `last_viewed_at`);
`computed_at` es el instante de cálculo del rollup.

### Contrato del listener de caché

1. `LISTEN catalog_changed` e invalidar por `id`/`slug`.
2. Al reconectar y cada 30 s: `SELECT id, slug, updated_at FROM products
   WHERE updated_at > $watermark ORDER BY updated_at` y avanzar el watermark.
3. El payload es solo una pista (< 8 KB); no transporta estado.

`pg_notify` no es durable: si el listener está caído, el poll por watermark es
la red de seguridad.

## Decisiones

- **Sin bus externo:** contadores, rollups y retención viven en PostgreSQL.
- **`rating_avg` VIRTUAL:** no se indexa. Para ordenar por rating, usar un
  índice de expresión sobre las columnas base `rating_sum`/`rating_count`
  (nunca sobre la columna generada), o añadir un `rating_score` STORED
  bayesiano en otra migración.
- **`search_vector` STORED:** se indexa con GIN (`products_search_vector_gin_idx`).
- **Presupuesto de índices:** `products` es una tabla de escritura fría; se
  acepta perder HOT a cambio de lecturas de catálogo. `fillfactor = 100` evita
  reservar espacio que HOT no usaría; el HOT de `product_metric_daily`/
  `product_inventory` es el que se protege.
- **`product_metrics.computed_at`** reemplaza al `updated_at` de la v1. El rollup
  lo escribe; no hay trigger de `updated_at` en métricas.
- **Día de negocio UTC** por defecto. Cambiar `metric_day()` después desalinea
  las ventanas históricas.
- **`product_metrics` es derivado:** se reconstruye desde daily + carryover.
  `product_metric_carryover` es fuente de verdad de los días podados.

## Diferido por D1 (variantes)

D1 sigue bloqueante: `product_inventory` puede referenciar `product_id` o
`variant_id`. El alcance detallado de variantes/inventario vive en **#10**. Por
eso no se incluyen todavía:

- `product_inventory` y su columna `available` VIRTUAL.
- `product_stock_movements`, `reconciliation_findings` y
  `run_stock_reconcile()`.
- Autovacuum/fillfactor del inventario y del ledger.
- GRANTs de inventario/ledger.

La reconciliación saldo ↔ ledger y los GRANTs se implementarán cuando D1 esté
resuelto. El resto de la v2 (métricas, NOTIFY, rollup, retención) es
independiente de esa decisión.

## Notas de operación

- `pg_cron` es opcional; el fallback usa `psql` + timer del SO.
- `run_metrics_rollup()` y `run_metrics_retention()` usan advisory locks: dos
  ejecuciones concurrentes no se solapan.
- La retención conserva 35 días de shards; la ventana de 30 días no se ve
  afectada.
- El rollup no modifica `products.updated_at`; solo `product_metrics`.
