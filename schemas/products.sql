-- ============================================================================
-- NullStore · Esquema de productos
-- Archivo: schemas/products.sql
-- Motor objetivo: PostgreSQL 19
--
-- Aplicar sobre una base vacía:
--   psql -v ON_ERROR_STOP=1 -1 -f schemas/products.sql
--
-- Alcance de este archivo (issue #1):
--   - enum product_status
--   - tabla products
--   - restricciones e índices únicos
--   - columna generada search_vector (STORED)
--   - función y trigger de updated_at
--
-- Fuera de alcance (issues #2-#5):
--   - product_metrics, tablas relacionadas, triggers de relaciones,
--     índices de catálogo y GIN.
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

-- ---------------------------------------------------------------------------
-- FKs diferidas hasta que existan categories y brands (issue #5):
--
-- ALTER TABLE products
--     ADD CONSTRAINT products_category_id_fkey
--         FOREIGN KEY (category_id) REFERENCES categories(id) ON DELETE SET NULL,
--     ADD CONSTRAINT products_brand_id_fkey
--         FOREIGN KEY (brand_id) REFERENCES brands(id) ON DELETE SET NULL;
-- ---------------------------------------------------------------------------
