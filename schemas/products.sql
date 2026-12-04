-- ============================================================================
-- NullStore · Esquema de productos
-- Archivo: schemas/products.sql
-- Motor objetivo: PostgreSQL 19
--
-- Aplicar sobre una base vacía:
--   psql -v ON_ERROR_STOP=1 -1 -f schemas/products.sql
--
-- Alcance (issues #1 y #2 + spec v2):
--   - enum product_status
--   - tabla products
--   - restricciones e índices únicos
--   - columna generada search_vector (STORED)
--   - función y trigger de updated_at
--   - product_metrics, product_metric_daily, product_metric_carryover
--   - NOTIFY de catálogo + índice watermark
--   - rollup y retención de métricas
--
-- Fuera de alcance / diferido:
--   - product_inventory, ledger de stock, reconciliación y GRANTs de
--     inventario: bloqueados por D1 (variantes).
--   - índices de catálogo/GIN y tablas relacionadas: issues #4-#5.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Estado del ciclo de vida del producto
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    CREATE TYPE product_status AS ENUM ('draft', 'active', 'archived');
EXCEPTION
    WHEN duplicate_object THEN NULL;
END
$$;

-- ---------------------------------------------------------------------------
-- products
--
-- Notas:
--   * id: UUID v7 generado por PostgreSQL 19. Es time-ordered y evita la
--     fragmentación de un UUID v4 aleatorio.
--   * category_id / brand_id: sin FK por ahora; las tablas categories y
--     brands se crean en el issue #5. Las FK se añadirán con ALTER TABLE.
--   * created_by / updated_by: UUID opacos del servicio de usuarios; no se
--     declara FK porque users vive en otra base/servicio.
--   * deleted_at: borrado lógico. El slug se puede reutilizar cuando el
--     producto está borrado; SKU y barcode no se reutilizan.
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS products (
    id uuid PRIMARY KEY DEFAULT uuidv7(),

    slug varchar(180) NOT NULL,
    name varchar(200) NOT NULL,
    description_markdown text NOT NULL DEFAULT '',
    short_description varchar(300),

    sku varchar(64),
    barcode varchar(64),

    status product_status NOT NULL DEFAULT 'draft',
    is_featured boolean NOT NULL DEFAULT false,

    category_id uuid,
    brand_id uuid,

    attributes jsonb NOT NULL DEFAULT '{}'::jsonb,
    internal_notes text,

    price_cents bigint NOT NULL,
    compare_at_price_cents bigint,
    cost_cents bigint,
    currency varchar(3) NOT NULL DEFAULT 'MXN',
    tax_included boolean NOT NULL DEFAULT true,
    tax_rate_bps integer,

    stock_quantity integer NOT NULL DEFAULT 0,
    reserved_quantity integer NOT NULL DEFAULT 0,
    low_stock_threshold integer NOT NULL DEFAULT 5,
    allow_backorder boolean NOT NULL DEFAULT false,

    weight_grams integer,
    length_mm integer,
    width_mm integer,
    height_mm integer,
    requires_shipping boolean NOT NULL DEFAULT true,

    published_at timestamptz,
    meta_title varchar(70),
    meta_description varchar(320),
    canonical_url text,

    search_vector tsvector GENERATED ALWAYS AS (
        to_tsvector(
            'spanish'::regconfig,
            coalesce(name, '') || ' ' ||
            coalesce(short_description, '') || ' ' ||
            coalesce(description_markdown, '')
        )
    ) STORED,

    version integer NOT NULL DEFAULT 1,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz,
    created_by uuid,
    updated_by uuid,

    CONSTRAINT products_slug_check CHECK (
        slug = lower(slug)
        AND slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
    ),
    CONSTRAINT products_name_check CHECK (btrim(name) <> ''),
    CONSTRAINT products_short_description_check CHECK (
        short_description IS NULL OR btrim(short_description) <> ''
    ),
    CONSTRAINT products_sku_check CHECK (
        sku IS NULL OR (sku = btrim(sku) AND btrim(sku) <> '')
    ),
    CONSTRAINT products_barcode_check CHECK (
        barcode IS NULL OR barcode ~ '^[0-9]{8,14}$'
    ),
    CONSTRAINT products_price_check CHECK (price_cents >= 0),
    CONSTRAINT products_compare_at_price_check CHECK (
        compare_at_price_cents IS NULL
        OR (compare_at_price_cents >= 0 AND compare_at_price_cents >= price_cents)
    ),
    CONSTRAINT products_cost_check CHECK (cost_cents IS NULL OR cost_cents >= 0),
    CONSTRAINT products_currency_check CHECK (currency ~ '^[A-Z]{3}$'),
    CONSTRAINT products_tax_rate_check CHECK (
        tax_rate_bps IS NULL OR tax_rate_bps BETWEEN 0 AND 10000
    ),
    CONSTRAINT products_stock_check CHECK (stock_quantity >= 0),
    CONSTRAINT products_reserved_check CHECK (reserved_quantity >= 0),
    CONSTRAINT products_reserved_stock_check CHECK (
        allow_backorder OR reserved_quantity <= stock_quantity
    ),
    CONSTRAINT products_low_stock_threshold_check CHECK (low_stock_threshold >= 0),
    CONSTRAINT products_weight_check CHECK (weight_grams IS NULL OR weight_grams >= 0),
    CONSTRAINT products_length_check CHECK (length_mm IS NULL OR length_mm >= 0),
    CONSTRAINT products_width_check CHECK (width_mm IS NULL OR width_mm >= 0),
    CONSTRAINT products_height_check CHECK (height_mm IS NULL OR height_mm >= 0),
    CONSTRAINT products_version_check CHECK (version > 0),
    CONSTRAINT products_published_at_check CHECK (
        status <> 'active' OR published_at IS NOT NULL
    )
);

-- El slug solo es único entre productos no borrados: un producto eliminado
-- lógicamente no bloquea la reutilización de su URL.
CREATE UNIQUE INDEX IF NOT EXISTS products_slug_active_uidx
    ON products (slug)
    WHERE deleted_at IS NULL;

-- SKU y barcode son globales: no se reutilizan aunque el producto esté
-- eliminado. El SKU se compara sin distinguir mayúsculas/minúsculas.
CREATE UNIQUE INDEX IF NOT EXISTS products_sku_uidx
    ON products (upper(sku))
    WHERE sku IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS products_barcode_uidx
    ON products (barcode)
    WHERE barcode IS NOT NULL;

-- Watermark para el resync de caché: poll de productos modificados desde la
-- última marca. Rompe HOT en products, pero products ya es escritura fría
-- respecto a inventario/métricas (spec v2, C2).
CREATE INDEX IF NOT EXISTS products_updated_at_idx
    ON products (updated_at);

-- ===========================================================================
-- Métricas nativas (spec v2, C3-C4)
--
-- product_metrics es una tabla de rollup derivada de:
--   product_metric_daily + product_metric_carryover
-- No es fuente de verdad. products.updated_at NO cambia por métricas.
-- ===========================================================================

-- Rollup ancho por producto. Los contadores se recalculan de forma absoluta
-- desde los shards diarios y el carryover; por eso es idempotente.
--
-- rating_avg es VIRTUAL: aritmética trivial, se calcula al leer y no ocupa
-- almacenamiento. Al ser virtual no se puede indexar; si hace falta filtrar
-- por rating, se indexa la expresión o rating_sum/rating_count.
CREATE TABLE IF NOT EXISTS product_metrics (
    product_id uuid PRIMARY KEY REFERENCES products(id) ON DELETE CASCADE,

    views_total bigint NOT NULL DEFAULT 0 CHECK (views_total >= 0),
    views_30d bigint NOT NULL DEFAULT 0 CHECK (views_30d >= 0),
    unique_views_total bigint NOT NULL DEFAULT 0 CHECK (unique_views_total >= 0),
    unique_views_30d bigint NOT NULL DEFAULT 0 CHECK (unique_views_30d >= 0),
    cart_additions_total bigint NOT NULL DEFAULT 0 CHECK (cart_additions_total >= 0),
    cart_additions_30d bigint NOT NULL DEFAULT 0 CHECK (cart_additions_30d >= 0),
    units_added_total bigint NOT NULL DEFAULT 0 CHECK (units_added_total >= 0),
    units_added_30d bigint NOT NULL DEFAULT 0 CHECK (units_added_30d >= 0),
    view_time_ms_total bigint NOT NULL DEFAULT 0 CHECK (view_time_ms_total >= 0),
    view_time_ms_30d bigint NOT NULL DEFAULT 0 CHECK (view_time_ms_30d >= 0),
    orders_total bigint NOT NULL DEFAULT 0 CHECK (orders_total >= 0),
    orders_30d bigint NOT NULL DEFAULT 0 CHECK (orders_30d >= 0),
    revenue_cents_total bigint NOT NULL DEFAULT 0 CHECK (revenue_cents_total >= 0),
    revenue_cents_30d bigint NOT NULL DEFAULT 0 CHECK (revenue_cents_30d >= 0),

    rating_sum bigint NOT NULL DEFAULT 0 CHECK (rating_sum >= 0),
    rating_count integer NOT NULL DEFAULT 0 CHECK (rating_count >= 0),
    rating_avg numeric(3,2) GENERATED ALWAYS AS (
        CASE WHEN rating_count = 0 THEN NULL
             ELSE round(rating_sum::numeric / rating_count, 2) END
    ) VIRTUAL,

    -- last_* los actualiza el writer de eventos; el rollup no los toca.
    last_viewed_at timestamptz,
    last_cart_addition_at timestamptz,
    last_activity_at timestamptz,

    -- Reemplaza updated_at de la v1: con rollup absoluto, computed_at basta.
    computed_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT product_metrics_rating_range_check
        CHECK (rating_sum <= rating_count::bigint * 5)
) WITH (fillfactor = 80);

-- Shards diarios: la escritura caliente no serializa en una sola fila.
-- El valor puede ser negativo para ajustes; el rollup lo suma tal cual.
-- Métricas actuales: views, unique_views, cart_additions, units_added,
-- view_time_ms, orders, revenue_cents.
--
-- Escritura recomendada (una sentencia por evento):
--   INSERT INTO product_metric_daily (product_id, metric, day, shard, value)
--   VALUES ($1, 'views', public.metric_day(), floor(random() * 8)::smallint, 1)
--   ON CONFLICT (product_id, metric, day, shard)
--   DO UPDATE SET value = product_metric_daily.value + 1;
CREATE TABLE IF NOT EXISTS product_metric_daily (
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    metric text NOT NULL,
    day date NOT NULL,
    shard smallint NOT NULL CHECK (shard BETWEEN 0 AND 7),
    value bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (product_id, metric, day, shard)
) WITH (fillfactor = 70);

-- Totales plegados de días ya podados. Fuente de verdad para esos días;
-- nunca se trunca al reconstruir product_metrics.
CREATE TABLE IF NOT EXISTS product_metric_carryover (
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    metric text NOT NULL,
    base bigint NOT NULL DEFAULT 0,
    PRIMARY KEY (product_id, metric)
);

-- Una sola definición del día de negocio para writer, rollup y retención.
-- Se usa UTC por defecto; cambiarlo desalinea las ventanas históricas.
CREATE OR REPLACE FUNCTION metric_day()
RETURNS date
LANGUAGE sql
STABLE
SET search_path = pg_catalog, pg_temp
AS $$ SELECT (now() AT TIME ZONE 'UTC')::date $$;

-- Rollup absoluto e idempotente. Cada métrica actualiza solo sus columnas;
-- el FULL JOIN conserva productos que solo tienen carryover.
CREATE OR REPLACE PROCEDURE run_metrics_rollup()
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_metric record;
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtext('metrics_rollup')) THEN
        RETURN;
    END IF;

    SET LOCAL lock_timeout = '2s';
    SET LOCAL statement_timeout = '20s';

    FOR v_metric IN
        SELECT *
        FROM (VALUES
            ('views',          'views_total',          'views_30d'),
            ('unique_views',   'unique_views_total',   'unique_views_30d'),
            ('cart_additions', 'cart_additions_total', 'cart_additions_30d'),
            ('units_added',    'units_added_total',    'units_added_30d'),
            ('view_time_ms',   'view_time_ms_total',   'view_time_ms_30d'),
            ('orders',         'orders_total',         'orders_30d'),
            ('revenue_cents',  'revenue_cents_total',  'revenue_cents_30d')
        ) AS t(metric, total_column, window_column)
    LOOP
        EXECUTE format($sql$
            WITH d AS (
                SELECT product_id,
                       sum(value) AS total,
                       sum(value) FILTER (
                           WHERE day >= public.metric_day() - 29
                       ) AS w30
                FROM public.product_metric_daily
                WHERE metric = %L
                GROUP BY product_id
            ), c AS (
                SELECT product_id, base
                FROM public.product_metric_carryover
                WHERE metric = %L
            )
            INSERT INTO public.product_metrics AS m
                (product_id, %I, %I, computed_at)
            SELECT product_id,
                   coalesce(c.base, 0) + coalesce(d.total, 0),
                   coalesce(d.w30, 0),
                   clock_timestamp()
            FROM d FULL JOIN c USING (product_id)
            ON CONFLICT (product_id) DO UPDATE
               SET %I = EXCLUDED.%I,
                   %I = EXCLUDED.%I,
                   computed_at = EXCLUDED.computed_at
        $sql$, v_metric.metric, v_metric.metric,
              v_metric.total_column, v_metric.window_column,
              v_metric.total_column, v_metric.total_column,
              v_metric.window_column, v_metric.window_column);
    END LOOP;
END;
$$;

-- Retención atómica: pliega días antiguos en carryover y los poda en una sola
-- sentencia. Reejecutar no duplica porque los días ya no existen.
CREATE OR REPLACE PROCEDURE run_metrics_retention()
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtext('metrics_retention')) THEN
        RETURN;
    END IF;

    SET LOCAL lock_timeout = '2s';
    SET LOCAL statement_timeout = '20s';

    WITH expired AS (
        DELETE FROM public.product_metric_daily
        WHERE day < public.metric_day() - 35
        RETURNING product_id, metric, value
    )
    INSERT INTO public.product_metric_carryover AS c (product_id, metric, base)
    SELECT product_id, metric, sum(value)
    FROM expired
    GROUP BY product_id, metric
    ON CONFLICT (product_id, metric)
    DO UPDATE SET base = c.base + EXCLUDED.base;
END;
$$;

-- ---------------------------------------------------------------------------
-- updated_at controlado por trigger
--
-- PostgreSQL 19 no permite una referencia whole-row (OLD.* / NEW.*) en el
-- WHEN de un trigger BEFORE UPDATE si la tabla tiene columnas generadas.
-- Por eso se enumeran explícitamente las columnas, excluyendo search_vector.
-- Si se añade una columna a products, añadirla también a este WHEN.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS products_set_updated_at ON products;
CREATE TRIGGER products_set_updated_at
    BEFORE UPDATE ON products
    FOR EACH ROW
    WHEN (
        OLD.id IS DISTINCT FROM NEW.id
        OR OLD.slug IS DISTINCT FROM NEW.slug
        OR OLD.name IS DISTINCT FROM NEW.name
        OR OLD.description_markdown IS DISTINCT FROM NEW.description_markdown
        OR OLD.short_description IS DISTINCT FROM NEW.short_description
        OR OLD.sku IS DISTINCT FROM NEW.sku
        OR OLD.barcode IS DISTINCT FROM NEW.barcode
        OR OLD.status IS DISTINCT FROM NEW.status
        OR OLD.is_featured IS DISTINCT FROM NEW.is_featured
        OR OLD.category_id IS DISTINCT FROM NEW.category_id
        OR OLD.brand_id IS DISTINCT FROM NEW.brand_id
        OR OLD.attributes IS DISTINCT FROM NEW.attributes
        OR OLD.internal_notes IS DISTINCT FROM NEW.internal_notes
        OR OLD.price_cents IS DISTINCT FROM NEW.price_cents
        OR OLD.compare_at_price_cents IS DISTINCT FROM NEW.compare_at_price_cents
        OR OLD.cost_cents IS DISTINCT FROM NEW.cost_cents
        OR OLD.currency IS DISTINCT FROM NEW.currency
        OR OLD.tax_included IS DISTINCT FROM NEW.tax_included
        OR OLD.tax_rate_bps IS DISTINCT FROM NEW.tax_rate_bps
        OR OLD.stock_quantity IS DISTINCT FROM NEW.stock_quantity
        OR OLD.reserved_quantity IS DISTINCT FROM NEW.reserved_quantity
        OR OLD.low_stock_threshold IS DISTINCT FROM NEW.low_stock_threshold
        OR OLD.allow_backorder IS DISTINCT FROM NEW.allow_backorder
        OR OLD.weight_grams IS DISTINCT FROM NEW.weight_grams
        OR OLD.length_mm IS DISTINCT FROM NEW.length_mm
        OR OLD.width_mm IS DISTINCT FROM NEW.width_mm
        OR OLD.height_mm IS DISTINCT FROM NEW.height_mm
        OR OLD.requires_shipping IS DISTINCT FROM NEW.requires_shipping
        OR OLD.published_at IS DISTINCT FROM NEW.published_at
        OR OLD.meta_title IS DISTINCT FROM NEW.meta_title
        OR OLD.meta_description IS DISTINCT FROM NEW.meta_description
        OR OLD.canonical_url IS DISTINCT FROM NEW.canonical_url
        OR OLD.version IS DISTINCT FROM NEW.version
        OR OLD.created_at IS DISTINCT FROM NEW.created_at
        OR OLD.updated_at IS DISTINCT FROM NEW.updated_at
        OR OLD.deleted_at IS DISTINCT FROM NEW.deleted_at
        OR OLD.created_by IS DISTINCT FROM NEW.created_by
        OR OLD.updated_by IS DISTINCT FROM NEW.updated_by
    )
    EXECUTE FUNCTION set_updated_at();

-- ===========================================================================
-- Invalidación de caché de catálogo (spec v2, C2)
--
-- pg_notify es transaccional: se entrega solo si la transacción commitea.
-- Sin WHEN: la tabla tiene columnas generadas y el cuerpo no necesita
-- comparar OLD/NEW. El payload es solo una pista de invalidación.
-- ===========================================================================
CREATE OR REPLACE FUNCTION notify_catalog_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pg_notify('catalog_changed', json_build_object(
        'op',   TG_OP,
        'id',   coalesce(NEW.id, OLD.id),
        'slug', coalesce(NEW.slug, OLD.slug)
    )::text);
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS products_notify_catalog ON products;
CREATE TRIGGER products_notify_catalog
    AFTER INSERT OR UPDATE OR DELETE ON products
    FOR EACH ROW EXECUTE FUNCTION notify_catalog_change();

-- ===========================================================================
-- Almacenamiento / autovacuum (spec v2, C5)
-- ===========================================================================
ALTER TABLE products SET (fillfactor = 90);

ALTER TABLE product_metrics SET (fillfactor = 80);

ALTER TABLE product_metric_daily SET (
    fillfactor = 70,
    autovacuum_vacuum_scale_factor = 0.05,
    autovacuum_vacuum_cost_delay = 0
);

-- ---------------------------------------------------------------------------
-- Diferido por D1 (variantes): product_inventory, product_stock_movements,
-- reconciliation_findings, run_stock_reconcile, autovacuum del ledger y
-- GRANTs de inventario. Ver schemas/README.md.
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- FKs diferidas hasta que existan categories y brands (issue #5):
--
-- ALTER TABLE products
--     ADD CONSTRAINT products_category_id_fkey
--         FOREIGN KEY (category_id) REFERENCES categories(id) ON DELETE SET NULL,
--     ADD CONSTRAINT products_brand_id_fkey
--         FOREIGN KEY (brand_id) REFERENCES brands(id) ON DELETE SET NULL;
-- ---------------------------------------------------------------------------
