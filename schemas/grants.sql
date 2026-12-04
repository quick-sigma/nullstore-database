-- ============================================================================
-- Permisos por servicio (spec v2, C7)
--
-- Aplicar solo cuando existan los roles:
--   storefront, checkout, analytics
-- No forma parte de schemas/products.sql; es un paso operativo posterior.
--
-- La lista de columnas de products debe mantenerse al añadir columnas.
-- Los GRANT de product_inventory / product_stock_movements están diferidos
-- por D1 (variantes) y se añadirán cuando existan esas tablas.
-- ============================================================================

REVOKE ALL ON products FROM PUBLIC;

-- storefront: catálogo público sin coste ni notas internas.
GRANT SELECT (
    id, slug, name, short_description, description_markdown,
    status, is_featured, price_cents, compare_at_price_cents,
    currency, tax_included, published_at, meta_title,
    meta_description, canonical_url, search_vector
) ON products TO storefront;

GRANT SELECT ON product_metrics TO storefront;

GRANT INSERT (product_id, metric, day, shard, value),
      UPDATE (value) ON product_metric_daily TO storefront;

-- checkout: lectura de catálogo; no escribe productos ni métricas.
GRANT SELECT ON products TO checkout;

-- analytics: rollup y retención; catálogo solo lectura.
GRANT SELECT ON products, product_metric_daily TO analytics;
GRANT SELECT ON product_metrics TO analytics;
GRANT SELECT, INSERT, UPDATE ON product_metric_carryover, product_metrics TO analytics;

-- Diferido por D1 (variantes):
-- GRANT SELECT ON product_inventory TO storefront;
-- GRANT SELECT, UPDATE ON product_inventory TO checkout;
-- GRANT INSERT ON product_stock_movements TO checkout;
-- GRANT SELECT ON product_inventory, product_stock_movements TO analytics;
