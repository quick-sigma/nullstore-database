-- ============================================================================
-- Seed de benchmark: 200k productos + 200k filas de métricas.
--
-- ¡Requiere una base DEDICADA! Hace TRUNCATE products CASCADE.
-- Sembrar ANTES de aplicar migrations/0004_catalog_indexes.sql: la carga
-- masiva es más rápida sin los índices de catálogo/GIN.
-- ============================================================================

TRUNCATE products CASCADE;

INSERT INTO products (
    slug, name, description_markdown, short_description,
    sku, barcode, status, price_cents, published_at,
    attributes, category_id, brand_id, created_at, updated_at, deleted_at
)
SELECT
    'product-' || g,
    CASE WHEN g % 25 = 0 THEN 'Sudadera edición limitada ' || g
         ELSE 'Camiseta de algodón ' || g END,
    CASE WHEN g % 25 = 0
         THEN 'Sudadera de algodón, edición limitada, modelo ' || g || '.'
         ELSE 'Camiseta de algodón para uso diario, modelo ' || g || '.' END,
    'Prenda de algodón',
    'SKU-' || lpad(g::text, 8, '0'),
    lpad(g::text, 13, '0'),
    CASE WHEN g % 10 = 0 THEN 'draft'::product_status
         WHEN g % 17 = 0 THEN 'archived'::product_status
         ELSE 'active'::product_status END,
    100 + (g * 37) % 100000,
    CASE WHEN g % 50 = 0 THEN now() + interval '1 day'
         ELSE now() - ((g % 720) || ' hours')::interval END,
    jsonb_build_object(
        'color', (ARRAY['negro','blanco','rojo','azul','verde'])[1 + (g % 5)],
        'size', (ARRAY['S','M','L','XL'])[1 + (g % 4)],
        'material', (ARRAY['algodon','poliester'])[1 + (g % 2)]
    ),
    ('00000000-0000-0000-0000-' || lpad((g % 50)::text, 12, '0'))::uuid,
    ('00000000-0000-0000-0000-' || lpad((g % 20)::text, 12, '0'))::uuid,
    now() - ((g % 365) || ' days')::interval,
    now() - ((g % 1000) || ' minutes')::interval,
    CASE WHEN g % 20 = 0 THEN now() - interval '1 day' ELSE NULL END
FROM generate_series(1, 200000) AS g;

-- Datos selectivos para demostrar el uso de los GIN.
UPDATE products
SET description_markdown = 'Sudadera xyzunico edición limitada'
WHERE slug = 'product-12345';

UPDATE products
SET attributes = '{"color":"turquesa"}'::jsonb
WHERE slug = 'product-12346';

INSERT INTO product_metrics (
    product_id, views_total, cart_additions_total,
    last_viewed_at, last_activity_at
)
SELECT
    id,
    (random() * 100000)::bigint,
    (random() * 10000)::bigint,
    now() - (random() * 100000 || ' seconds')::interval,
    CASE WHEN random() < 0.1 THEN NULL
         ELSE now() - (random() * 100000 || ' seconds')::interval END
FROM products;

ANALYZE products;
ANALYZE product_metrics;
