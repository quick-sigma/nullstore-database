-- ============================================================================
-- Auditoría de índices. Ejecutar DESPUÉS de bench/queries.sql.
--
-- Regla: idx_scan = 0 tras la suite de consultas de referencia ⇒ el índice
-- se elimina. Excepción: PK y UNIQUE que existen por integridad (no por
-- consultas), p. ej. products_sku_uidx / products_barcode_uidx.
-- ============================================================================

\pset pager off

SELECT relname AS tabla,
       indexrelname AS indice,
       idx_scan,
       pg_size_pretty(pg_relation_size(indexrelid)) AS tamano
FROM pg_stat_user_indexes
WHERE relname IN ('products', 'product_metrics')
ORDER BY relname, idx_scan, pg_relation_size(indexrelid) DESC;
