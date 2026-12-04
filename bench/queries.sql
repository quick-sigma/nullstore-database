-- ============================================================================
-- Queries de referencia del catálogo (200k filas).
-- Ejecutar con: psql "$DATABASE_URL" -f bench/queries.sql
-- ============================================================================

\pset pager off

\echo '=== 1. Catálogo público: primera página (keyset) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name, price_cents
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND published_at <= now()
ORDER BY published_at DESC, id DESC
LIMIT 20;

\echo '=== 2. Categoría: keyset ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name, price_cents
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND category_id = '00000000-0000-0000-0000-000000000001'::uuid
  AND published_at <= now()
  AND (published_at, id) < (now() - interval '1 hour', '00000000-0000-0000-0000-000000000000'::uuid)
ORDER BY published_at DESC, id DESC
LIMIT 20;

\echo '=== 3. Marca: keyset ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name, price_cents
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND brand_id = '00000000-0000-0000-0000-000000000001'::uuid
  AND published_at <= now()
  AND (published_at, id) < (now() - interval '1 hour', '00000000-0000-0000-0000-000000000000'::uuid)
ORDER BY published_at DESC, id DESC
LIMIT 20;

\echo '=== 4. Precio: rango + keyset ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name, price_cents
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND price_cents BETWEEN 1000 AND 5000
ORDER BY price_cents, id DESC
LIMIT 20;

\echo '=== 5. FTS con recencia (término amplio: tradeoff) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND search_vector @@ websearch_to_tsquery('spanish', 'sudadera')
  AND published_at <= now()
ORDER BY published_at DESC, id DESC
LIMIT 20;

\echo '=== 6. FTS por relevancia (GIN) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND search_vector @@ websearch_to_tsquery('spanish', 'sudadera')
ORDER BY ts_rank(search_vector, websearch_to_tsquery('spanish', 'sudadera')) DESC,
         published_at DESC
LIMIT 20;

\echo '=== 7. FTS selectivo (GIN) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND search_vector @@ websearch_to_tsquery('spanish', 'xyzunico')
ORDER BY published_at DESC, id DESC
LIMIT 20;

\echo '=== 8. Faceta selectiva (GIN jsonb_path_ops) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name
FROM products
WHERE deleted_at IS NULL AND status = 'active'
  AND attributes @> '{"color":"turquesa"}'::jsonb
ORDER BY published_at DESC, id DESC
LIMIT 20;

\echo '=== 9. Watermark de catálogo ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, updated_at
FROM products
WHERE updated_at > now() - interval '1 hour'
ORDER BY updated_at;

\echo '=== 10. Admin: últimos creados (incluye borrados) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, created_at
FROM products
ORDER BY created_at DESC
LIMIT 20;

\echo '=== 11. Papelera ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, deleted_at
FROM products
WHERE deleted_at IS NOT NULL
LIMIT 20;

\echo '=== 12. Lookup por slug ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT id, slug, name
FROM products
WHERE slug = 'product-12345' AND deleted_at IS NULL;

\echo '=== 13. Ranking por vistas (join catálogo) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT p.id, p.slug, m.views_total
FROM product_metrics m
JOIN products p ON p.id = m.product_id
WHERE p.deleted_at IS NULL AND p.status = 'active'
ORDER BY m.views_total DESC
LIMIT 20;

\echo '=== 14. Ranking por carrito (join catálogo) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT p.id, p.slug, m.cart_additions_total
FROM product_metrics m
JOIN products p ON p.id = m.product_id
WHERE p.deleted_at IS NULL AND p.status = 'active'
ORDER BY m.cart_additions_total DESC
LIMIT 20;

\echo '=== 15. Actividad reciente (join catálogo) ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT p.id, p.slug, m.last_activity_at
FROM product_metrics m
JOIN products p ON p.id = m.product_id
WHERE p.deleted_at IS NULL AND p.status = 'active'
  AND m.last_activity_at IS NOT NULL
ORDER BY m.last_activity_at DESC
LIMIT 20;
