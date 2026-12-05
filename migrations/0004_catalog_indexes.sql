-- ============================================================================
-- 0004 · Índices de catálogo y búsqueda full-text
--
-- Requiere el esquema base (schemas/products.sql: issues #1/#2).
--
-- No es idempotente a propósito: si se aplica dos veces, falla ruidosamente
-- en el primer CREATE INDEX. Para una instalación nueva:
--
--   psql -v ON_ERROR_STOP=1 -1 -f migrations/0004_catalog_indexes.sql
--
-- En una base viva, ejecutar cada CREATE INDEX con CONCURRENTLY, fuera de
-- transacción (sin psql -1). Si un CREATE INDEX CONCURRENTLY falla, puede
-- dejar un índice INVALID: DROP INDEX y reintentar.
-- ============================================================================

-- HOT en products está muerto: los índices de catálogo y el de updated_at
-- tocan columnas que cambian. products es una tabla de escritura fría, así
-- que no reservamos el 10 % de fillfactor 90. El HOT que importa está en
-- product_metric_daily (y en product_inventory cuando llegue).
ALTER TABLE products SET (fillfactor = 100);

-- ---------------------------------------------------------------------------
-- Catálogo público
--
-- Predicados constantes en el WHERE: solo filas activas y no borradas.
-- (published_at DESC, id DESC) sirve keyset pagination estable:
--   WHERE (published_at, id) < ($2, $3)
--   ORDER BY published_at DESC, id DESC
--
-- published_at puede ser futuro (publicación programada): las consultas
-- públicas añaden published_at <= now(); el índice recorre el rango.
-- ---------------------------------------------------------------------------
CREATE INDEX products_catalog_idx
    ON products (published_at DESC, id DESC)
    WHERE deleted_at IS NULL AND status = 'active';

CREATE INDEX products_category_published_idx
    ON products (category_id, published_at DESC, id DESC)
    WHERE deleted_at IS NULL AND status = 'active';

CREATE INDEX products_brand_published_idx
    ON products (brand_id, published_at DESC, id DESC)
    WHERE deleted_at IS NULL AND status = 'active';

CREATE INDEX products_price_idx
    ON products (price_cents, id DESC)
    WHERE deleted_at IS NULL AND status = 'active';

-- ---------------------------------------------------------------------------
-- Admin y papelera
-- ---------------------------------------------------------------------------

-- Admin/imports: ordena por fecha de alta e incluye borrados lógicos. No se
-- usa para "novedades" públicas: ahí manda id DESC (UUIDv7), que ya usa el PK.
CREATE INDEX products_created_at_idx
    ON products (created_at DESC);

-- Índice pequeño: solo filas en papelera.
CREATE INDEX products_deleted_at_idx
    ON products (deleted_at)
    WHERE deleted_at IS NOT NULL;

-- ---------------------------------------------------------------------------
-- Búsqueda y facetas
--
-- jsonb_path_ops: las facetas usan contención (@>), no operadores de
-- existencia (? / ?| / ?&). Es más pequeño y rápido que jsonb_ops.
-- Ambos GIN son parciales: no indexan la papelera.
-- ---------------------------------------------------------------------------
CREATE INDEX products_attributes_gin_idx
    ON products USING GIN (attributes jsonb_path_ops)
    WHERE deleted_at IS NULL;

CREATE INDEX products_search_vector_gin_idx
    ON products USING GIN (search_vector)
    WHERE deleted_at IS NULL;

-- ---------------------------------------------------------------------------
-- Ranking (evidencia en bench/plans/metrics.txt)
--
-- El join product_metrics -> products usa nested loop sobre estos índices.
-- Si la cabeza del ranking acumula muchos drafts/borrados, la solución es
-- una vista materializada de ranking (spec v2 §D.2), no otro índice.
-- ---------------------------------------------------------------------------
CREATE INDEX product_metrics_views_idx
    ON product_metrics (views_total DESC);

CREATE INDEX product_metrics_cart_idx
    ON product_metrics (cart_additions_total DESC);

-- DESC usaría NULLS FIRST por defecto; el parcial evita indexar nulls.
CREATE INDEX product_metrics_activity_idx
    ON product_metrics (last_activity_at DESC)
    WHERE last_activity_at IS NOT NULL;
