-- ============================================================================
-- 0005 · Tablas relacionadas del catálogo (#5a)
--
-- Requiere schemas/products.sql (#1/#2) + migrations/0004_catalog_indexes.sql.
-- No es idempotente: si se aplica dos veces, falla ruidosamente.
--
-- Aplicar en una base nueva:
--   psql -v ON_ERROR_STOP=1 -1 -f migrations/0005_catalog_relations.sql
--
-- En una base viva, revisar primero que products.category_id/brand_id no
-- tengan UUIDs huérfanos: las FKs del final validan los datos existentes.
-- ============================================================================

-- ---------------------------------------------------------------------------
-- categories
-- ---------------------------------------------------------------------------
CREATE TABLE categories (
    id uuid PRIMARY KEY DEFAULT uuidv7(),
    parent_id uuid REFERENCES categories(id) ON DELETE SET NULL,
    name varchar(200) NOT NULL,
    slug varchar(180) NOT NULL,
    description_markdown text NOT NULL DEFAULT '',
    position integer NOT NULL DEFAULT 0,
    is_active boolean NOT NULL DEFAULT true,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    deleted_at timestamptz,

    CONSTRAINT categories_name_check CHECK (btrim(name) <> ''),
    CONSTRAINT categories_slug_check CHECK (
        slug = lower(slug)
        AND slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
    ),
    CONSTRAINT categories_position_check CHECK (position >= 0),
    CONSTRAINT categories_parent_check CHECK (parent_id IS NULL OR parent_id <> id)
);

-- Un slug puede reutilizarse cuando la categoría está soft-deleted.
CREATE UNIQUE INDEX categories_slug_active_uidx
    ON categories (slug)
    WHERE deleted_at IS NULL;

CREATE INDEX categories_parent_idx
    ON categories (parent_id);

CREATE INDEX categories_active_position_idx
    ON categories (is_active, position)
    WHERE deleted_at IS NULL;

-- ---------------------------------------------------------------------------
-- brands
-- ---------------------------------------------------------------------------
CREATE TABLE brands (
    id uuid PRIMARY KEY DEFAULT uuidv7(),
    name varchar(200) NOT NULL,
    slug varchar(180) NOT NULL,
    logo_url text,
    description_markdown text NOT NULL DEFAULT '',
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT brands_name_check CHECK (btrim(name) <> ''),
    CONSTRAINT brands_slug_check CHECK (
        slug = lower(slug)
        AND slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
    ),
    CONSTRAINT brands_logo_url_check CHECK (
        logo_url IS NULL OR btrim(logo_url) <> ''
    )
);

CREATE UNIQUE INDEX brands_slug_uidx
    ON brands (slug);

-- ---------------------------------------------------------------------------
-- tags
-- ---------------------------------------------------------------------------
CREATE TABLE tags (
    id uuid PRIMARY KEY DEFAULT uuidv7(),
    name varchar(100) NOT NULL,
    slug varchar(120) NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT tags_name_check CHECK (btrim(name) <> ''),
    CONSTRAINT tags_slug_check CHECK (
        slug = lower(slug)
        AND slug ~ '^[a-z0-9]+(-[a-z0-9]+)*$'
    )
);

CREATE UNIQUE INDEX tags_slug_uidx
    ON tags (slug);

-- ---------------------------------------------------------------------------
-- product_categories
--
-- product_categories es la fuente de verdad de la pertenencia, incluida la
-- primaria. products.category_id es una caché para filtros rápidos y la
-- mantiene el trigger sync_primary_category.
-- ---------------------------------------------------------------------------
CREATE TABLE product_categories (
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    category_id uuid NOT NULL REFERENCES categories(id) ON DELETE CASCADE,
    is_primary boolean NOT NULL DEFAULT false,
    PRIMARY KEY (product_id, category_id)
);

CREATE UNIQUE INDEX product_categories_primary_uidx
    ON product_categories (product_id)
    WHERE is_primary;

-- Índice único inmediato (no DEFERRABLE). Para reasignar la primaria:
--   1) UPDATE ... SET is_primary = false WHERE ...actual;
--   2) UPDATE/INSERT ... SET is_primary = true WHERE ...nueva;
-- dentro de la misma transacción. Intentar activar la nueva antes de
-- desmarcar la actual produce unique_violation.
CREATE INDEX product_categories_category_idx
    ON product_categories (category_id);

-- ---------------------------------------------------------------------------
-- product_tags
-- ---------------------------------------------------------------------------
CREATE TABLE product_tags (
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    tag_id uuid NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    PRIMARY KEY (product_id, tag_id)
);

CREATE INDEX product_tags_tag_idx
    ON product_tags (tag_id);

-- ---------------------------------------------------------------------------
-- product_images
-- ---------------------------------------------------------------------------
CREATE TABLE product_images (
    id uuid PRIMARY KEY DEFAULT uuidv7(),
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    url text NOT NULL,
    alt_text varchar(300),
    width_px integer,
    height_px integer,
    mime_type varchar(100),
    position integer NOT NULL DEFAULT 0,
    is_primary boolean NOT NULL DEFAULT false,
    created_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT product_images_url_check CHECK (btrim(url) <> ''),
    -- NULL = dimensión desconocida; si se informa, debe ser positiva.
    CONSTRAINT product_images_width_check CHECK (width_px IS NULL OR width_px > 0),
    CONSTRAINT product_images_height_check CHECK (height_px IS NULL OR height_px > 0),
    CONSTRAINT product_images_position_check CHECK (position >= 0),
    CONSTRAINT product_images_mime_check CHECK (
        mime_type IS NULL OR mime_type ~ '^image/'
    )
);

CREATE UNIQUE INDEX product_images_primary_uidx
    ON product_images (product_id)
    WHERE is_primary;

-- Igual que product_categories: para promover otra imagen primaria, primero
-- desmarcar la actual y luego marcar la nueva, en una transacción.
CREATE INDEX product_images_product_position_idx
    ON product_images (product_id, position);

-- ---------------------------------------------------------------------------
-- product_revisions (append-only)
-- ---------------------------------------------------------------------------
CREATE TABLE product_revisions (
    id bigserial PRIMARY KEY,
    product_id uuid NOT NULL REFERENCES products(id) ON DELETE CASCADE,
    snapshot jsonb NOT NULL,
    changed_fields text[] NOT NULL,
    edited_by uuid,
    created_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT product_revisions_snapshot_check
        CHECK (jsonb_typeof(snapshot) = 'object'),
    CONSTRAINT product_revisions_changed_fields_check CHECK (
        cardinality(changed_fields) > 0
        AND array_position(changed_fields, NULL::text) IS NULL
    )
);

CREATE INDEX product_revisions_product_created_idx
    ON product_revisions (product_id, created_at DESC);

-- ---------------------------------------------------------------------------
-- FKs de products (diferidas desde #1)
-- ---------------------------------------------------------------------------
ALTER TABLE products
    ADD CONSTRAINT products_category_id_fkey
        FOREIGN KEY (category_id) REFERENCES categories(id) ON DELETE SET NULL,
    ADD CONSTRAINT products_brand_id_fkey
        FOREIGN KEY (brand_id) REFERENCES brands(id) ON DELETE SET NULL;

-- ---------------------------------------------------------------------------
-- Sincronización de la categoría primaria
--
-- Si cambia product_id en una fila, hay que sincronizar el producto viejo y
-- el nuevo. En el resto de casos, basta con el producto afectado.
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION sync_primary_category()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF TG_OP = 'UPDATE'
       AND OLD.product_id IS DISTINCT FROM NEW.product_id THEN
        WITH target AS (
            SELECT p.id,
                   (
                       SELECT pc.category_id
                       FROM public.product_categories pc
                       WHERE pc.product_id = p.id AND pc.is_primary
                       LIMIT 1
                   ) AS new_category_id
            FROM public.products p
            WHERE p.id IN (OLD.product_id, NEW.product_id)
        )
        UPDATE public.products p
        SET category_id = target.new_category_id
        FROM target
        WHERE p.id = target.id
          AND p.category_id IS DISTINCT FROM target.new_category_id;
    ELSE
        WITH target AS (
            SELECT p.id,
                   (
                       SELECT pc.category_id
                       FROM public.product_categories pc
                       WHERE pc.product_id = p.id AND pc.is_primary
                       LIMIT 1
                   ) AS new_category_id
            FROM public.products p
            WHERE p.id = coalesce(NEW.product_id, OLD.product_id)
        )
        UPDATE public.products p
        SET category_id = target.new_category_id
        FROM target
        WHERE p.id = target.id
          AND p.category_id IS DISTINCT FROM target.new_category_id;
    END IF;

    RETURN NULL;
END;
$$;

CREATE TRIGGER product_categories_sync_primary
    AFTER INSERT OR UPDATE OR DELETE ON product_categories
    FOR EACH ROW EXECUTE FUNCTION sync_primary_category();

-- ---------------------------------------------------------------------------
-- Nota: los triggers de updated_at de categories/brands y los triggers de
-- relaciones (product_images/product_categories/product_tags) pertenecen a
-- #3 y se aplican en migrations/0006_catalog_triggers.sql.
-- ---------------------------------------------------------------------------
