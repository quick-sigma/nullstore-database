-- ============================================================================
-- Pruebas de migrations/0005_catalog_relations.sql
--
-- Requiere: schemas/products.sql + migrations/0004 + migrations/0005.
-- Ejecutar en una base de pruebas:
--   psql -v ON_ERROR_STOP=1 -f tests/0005_catalog_relations.sql
--
-- Todo ocurre en una transacción que termina en ROLLBACK.
-- ============================================================================

BEGIN;

DO $$
DECLARE
    v_product uuid;
    v_product2 uuid;
    v_category uuid;
    v_category2 uuid;
    v_parent uuid;
    v_child uuid;
    v_brand uuid;
    v_tag uuid;
    v_image uuid;
    v_value uuid;
    v_count integer;
BEGIN
    -- ------------------------------------------------------------------
    -- Slugs y checks básicos
    -- ------------------------------------------------------------------
    BEGIN
        INSERT INTO categories (name, slug) VALUES ('Inválida', 'Upper-Case');
        RAISE EXCEPTION 'Se esperaba un error de slug inválido';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        INSERT INTO categories (id, parent_id, name, slug)
        VALUES ('00000000-0000-0000-0000-000000000001',
                '00000000-0000-0000-0000-000000000001',
                'Auto padre', 'auto-padre');
        RAISE EXCEPTION 'Se esperaba un error de auto-padre';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    -- ------------------------------------------------------------------
    -- Categorías: parent, slug reutilizable tras soft delete
    -- ------------------------------------------------------------------
    INSERT INTO categories (name, slug) VALUES ('Padre', 'padre')
    RETURNING id INTO v_parent;

    INSERT INTO categories (parent_id, name, slug) VALUES (v_parent, 'Hija', 'hija')
    RETURNING id INTO v_child;

    DELETE FROM categories WHERE id = v_parent;
    SELECT parent_id INTO v_value FROM categories WHERE id = v_child;
    IF v_value IS NOT NULL THEN
        RAISE EXCEPTION 'El hijo debería quedar con parent_id NULL';
    END IF;

    INSERT INTO categories (name, slug) VALUES ('Reutilizable', 'reutilizable')
    RETURNING id INTO v_category;
    UPDATE categories SET deleted_at = now() WHERE id = v_category;
    INSERT INTO categories (name, slug) VALUES ('Reutilizada', 'reutilizable')
    RETURNING id INTO v_category2;

    -- ------------------------------------------------------------------
    -- Marca y tag
    -- ------------------------------------------------------------------
    INSERT INTO brands (name, slug) VALUES ('Marca', 'marca') RETURNING id INTO v_brand;
    INSERT INTO tags (name, slug) VALUES ('Tag', 'tag') RETURNING id INTO v_tag;

    BEGIN
        INSERT INTO brands (name, slug) VALUES ('Duplicada', 'marca');
        RAISE EXCEPTION 'Se esperaba slug de marca duplicado';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    -- ------------------------------------------------------------------
    -- Producto + categoría primaria
    -- ------------------------------------------------------------------
    INSERT INTO products (slug, name, price_cents, brand_id)
    VALUES ('catalog-test', 'Producto de prueba', 1000, v_brand)
    RETURNING id INTO v_product;

    INSERT INTO product_categories (product_id, category_id, is_primary)
    VALUES (v_product, v_category2, true);

    SELECT category_id INTO v_value FROM products WHERE id = v_product;
    IF v_value IS DISTINCT FROM v_category2 THEN
        RAISE EXCEPTION 'La categoría primaria no se sincronizó';
    END IF;

    BEGIN
        INSERT INTO product_categories (product_id, category_id, is_primary)
        VALUES (v_product, v_category, true);
        RAISE EXCEPTION 'Se esperaba una segunda categoría primaria';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    -- Cambiar la primaria: primero quitar la actual, luego marcar la nueva.
    UPDATE product_categories
    SET is_primary = false
    WHERE product_id = v_product AND category_id = v_category2;

    INSERT INTO product_categories (product_id, category_id, is_primary)
    VALUES (v_product, v_category, true);

    SELECT category_id INTO v_value FROM products WHERE id = v_product;
    IF v_value IS DISTINCT FROM v_category THEN
        RAISE EXCEPTION 'La nueva categoría primaria no se sincronizó';
    END IF;

    -- Borrar la primaria deja la caché en NULL.
    DELETE FROM product_categories
    WHERE product_id = v_product AND category_id = v_category;

    SELECT category_id INTO v_value FROM products WHERE id = v_product;
    IF v_value IS NOT NULL THEN
        RAISE EXCEPTION 'La caché de categoría debería quedar NULL';
    END IF;

    -- ------------------------------------------------------------------
    -- Imágenes: una primaria, cascada al borrar producto
    -- ------------------------------------------------------------------
    INSERT INTO product_images (product_id, url, mime_type, is_primary)
    VALUES (v_product, 'https://example.com/a.jpg', 'image/jpeg', true)
    RETURNING id INTO v_image;

    BEGIN
        INSERT INTO product_images (product_id, url, is_primary)
        VALUES (v_product, 'https://example.com/b.jpg', true);
        RAISE EXCEPTION 'Se esperaba una segunda imagen primaria';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    -- ------------------------------------------------------------------
    -- Relaciones, revisiones y cascadas
    -- ------------------------------------------------------------------
    INSERT INTO product_tags (product_id, tag_id) VALUES (v_product, v_tag);
    INSERT INTO product_revisions (product_id, snapshot, changed_fields)
    VALUES (v_product, '{}'::jsonb, ARRAY['name']);

    INSERT INTO products (slug, name, price_cents)
    VALUES ('catalog-test-2', 'Producto 2', 2000)
    RETURNING id INTO v_product2;

    INSERT INTO product_categories (product_id, category_id, is_primary)
    VALUES (v_product2, v_category2, true);

    DELETE FROM products WHERE id = v_product;

    SELECT count(*) INTO v_count FROM product_images WHERE product_id = v_product;
    IF v_count <> 0 THEN RAISE EXCEPTION 'Las imágenes no se borraron en cascada'; END IF;

    SELECT count(*) INTO v_count FROM product_revisions WHERE product_id = v_product;
    IF v_count <> 0 THEN RAISE EXCEPTION 'Las revisiones no se borraron en cascada'; END IF;

    SELECT count(*) INTO v_count FROM product_tags WHERE product_id = v_product;
    IF v_count <> 0 THEN RAISE EXCEPTION 'Los tags no se borraron en cascada'; END IF;

    SELECT count(*) INTO v_count FROM product_categories WHERE product_id = v_product;
    IF v_count <> 0 THEN RAISE EXCEPTION 'Las categorías no se borraron en cascada'; END IF;

    -- Borrar marca deja brand_id NULL en el producto restante.
    DELETE FROM brands WHERE id = v_brand;
    SELECT brand_id INTO v_value FROM products WHERE id = v_product2;
    IF v_value IS NOT NULL THEN RAISE EXCEPTION 'brand_id debería quedar NULL'; END IF;

    -- Borrar categoría deja category_id NULL y borra la relación.
    DELETE FROM categories WHERE id = v_category2;
    SELECT category_id INTO v_value FROM products WHERE id = v_product2;
    IF v_value IS NOT NULL THEN RAISE EXCEPTION 'category_id debería quedar NULL'; END IF;

    -- FK de categoría inválida.
    BEGIN
        INSERT INTO products (slug, name, price_cents, category_id)
        VALUES ('catalog-fk', 'FK inválida', 1000,
                '00000000-0000-0000-0000-000000000099');
        RAISE EXCEPTION 'Se esperaba una violación de FK de categoría';
    EXCEPTION WHEN foreign_key_violation THEN NULL;
    END;

    RAISE NOTICE '0005 catalog relations: OK';
END;
$$;

ROLLBACK;
