# Benchmark de catálogo

Evidencia para los índices del issue #4 sobre PostgreSQL 19 con **200.000
productos** y **200.000 filas de métricas**.

```bash
DATABASE_URL=postgres://user:pass@127.0.0.1:5432/bench ./bench/run.sh
```

El script:

1. Recrea el schema `public` (por eso exige una base dedicada).
2. Aplica la base (`schemas/products.sql`, issues #1/#2).
3. Siembra 200k filas **antes** de los índices de catálogo.
4. Aplica `migrations/0004_catalog_indexes.sql`.
5. Ejecuta `bench/queries.sql` con `EXPLAIN (ANALYZE, BUFFERS)`.
6. Ejecuta la auditoría de `pg_stat_user_indexes`.

Salidas:

- `bench/plans/explain.txt`: 15 planes reales.
- `bench/plans/index_audit.txt`: uso y tamaño por índice.

Los tiempos son de un contenedor PostgreSQL 19 con 512 MB; sirven para comparar
rutas de acceso, no como benchmark absoluto.

## Qué demuestra

- **Catálogo/categoría/marca/precio**: `Index Scan` con el predicado
  `deleted_at IS NULL AND status = 'active'` y keyset `(published_at, id)`.
- **Full-text**: GIN para términos selectivos y para ordenar por `ts_rank`.
- **Facetas**: GIN `jsonb_path_ops` para `attributes @> ...`.
- **Ranking**: nested loop `product_metrics` → `products` usando los índices de
  vistas/carrito/actividad.
- **Admin/papelera/watermark/slug**: usan sus índices.

## FTS: recencia vs relevancia

El catálogo público ordena por `published_at DESC, id DESC` (recencia). Para un
término amplio como `sudadera` (miles de filas), el planner puede preferir
`products_catalog_idx` y filtrar el `tsvector` en el heap; es la decisión
correcta si el producto prioriza recencia.

Para resultados de búsqueda se recomienda relevancia:

```sql
ORDER BY ts_rank(search_vector, websearch_to_tsquery('spanish', 'sudadera')) DESC,
         published_at DESC
```

Ese plan sí usa `products_search_vector_gin_idx`. Los dos casos están en
`bench/plans/explain.txt` (consultas 5 y 6).

## Ranking: límite conocido

Los índices de ranking funcionan cuando la cabeza del ranking es de productos
activos. Si muchos de los primeros son `draft`/`archived`/borrados, el nested
loop recorre más filas. La solución de la spec v2 (§D.2) es una vista
materializada de ranking; no se añade otro índice especulativo.

## Auditoría

Regla: **`idx_scan = 0` después de la suite ⇒ se elimina el índice**, salvo
PK/UNIQUE que existen por integridad (`products_sku_uidx`,
`products_barcode_uidx`, PKs). La auditoría real está en
`bench/plans/index_audit.txt`.

## Presupuesto de índices y HOT

`products` tiene ~13 índices. Cada INSERT/UPDATE los mantiene y el índice de
`updated_at` rompe HOT. Aceptamos ese coste porque `products` es una tabla de
escritura fría (catálogo) y las lecturas de catálogo son la ruta caliente.
Por eso `products` usa `fillfactor = 100`: no reservamos espacio para HOT que
no se va a producir. El HOT que importa está en `product_metric_daily` y, cuando
llegue, en `product_inventory`.

## Notas

- `products_created_at_idx` es para admin/imports que ordenan por fecha de alta
  e incluyen borrados. Las "novedades" públicas usan `id DESC` (UUIDv7), que ya
  usa el PK; no se duplica ese índice.
- `published_at` puede ser futuro (publicación programada). Las consultas
  públicas añaden `published_at <= now()`; el índice parcial no puede incluir
  `now()` porque no es inmutable, pero el índice sobre `published_at` resuelve
  el rango.
- Convención: `*_at` es un instante de negocio (`created_at`, `published_at`,
  `last_viewed_at`); `computed_at` es el instante de cálculo del rollup.
- `rating_avg` es VIRTUAL y no se indexa. Para ordenar por rating se indexa una
  expresión sobre `rating_sum`/`rating_count`, no sobre la columna generada; o
  se añade un `rating_score` STORED (bayesiano) en una migración futura.
- En una base viva, usar `CREATE INDEX CONCURRENTLY` fuera de transacción; si
  falla, el índice puede quedar `INVALID` y hay que `DROP INDEX` + reintentar.
  Ver `migrations/README.md`.
