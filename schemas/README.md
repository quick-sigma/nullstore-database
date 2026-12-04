# Esquema de productos y métricas

## Orden de aplicación

```bash
psql -v ON_ERROR_STOP=1 -1 -f schemas/products.sql
```

`schema/products.sql` es la fuente canónica del catálogo y las métricas. Se
puede aplicar sobre una base vacía o reaplicar de forma idempotente en desarrollo.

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

### Contrato del listener de caché

1. `LISTEN catalog_changed` e invalidar por `id`/`slug`.
2. Al reconectar y cada 30 s: `SELECT id, slug, updated_at FROM products
   WHERE updated_at > $watermark ORDER BY updated_at` y avanzar el watermark.
3. El payload es solo una pista (< 8 KB); no transporta estado.

`pg_notify` no es durable: si el listener está caído, el poll por watermark es
la red de seguridad.

## Decisiones

- **Sin bus externo:** contadores, rollups y retención viven en PostgreSQL.
- **`rating_avg` VIRTUAL:** no se indexa; filtrar por rating requiere índice
  sobre la expresión o sobre `rating_sum`/`rating_count`.
- **`search_vector` STORED:** sí se indexa con GIN (issue #4).
- **`product_metrics.computed_at`** reemplaza al `updated_at` de la v1. El rollup
  lo escribe; no hay trigger de `updated_at` en métricas.
- **Día de negocio UTC** por defecto. Cambiar `metric_day()` después desalinea
  las ventanas históricas.
- **`product_metrics` es derivado:** se reconstruye desde daily + carryover.
  `product_metric_carryover` es fuente de verdad de los días podados.

## Diferido por D1 (variantes)

D1 sigue bloqueante: `product_inventory` puede referenciar `product_id` o
`variant_id`. Por eso no se incluyen todavía:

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
