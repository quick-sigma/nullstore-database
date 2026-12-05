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
    v_category3 uuid;
    v_parent uuid;
    v_child uuid;
    v_brand uuid;
    v_tag uuid;
    v_tag2 uuid;
    v_image uuid;
    v_value uuid;
    v_updated timestamptz;
    v_updated2 timestamptz;
    v_count integer;
BEGIN
    -- ------------------------------------------------------------------
    -- Checks básicos de categorías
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

    BEGIN
        INSERT INTO categories (name, slug, position)
        VALUES ('Posición inválida', 'posicion-invalida', -1);
        RAISE EXCEPTION 'Se esperaba un error de posición negativa';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    -- ------------------------------------------------------------------
    -- Categorías: parent, soft delete y reutilización de slug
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

    INSERT INTO categories (name, slug) VALUES ('Categoría 3', 'categoria-3')
    RETURNING id INTO v_category3;

    -- ------------------------------------------------------------------
    -- Marca y tags
    -- ------------------------------------------------------------------
    INSERT INTO brands (name, slug) VALUES ('Marca', 'marca') RETURNING id INTO v_brand;
    INSERT INTO tags (name, slug) VALUES ('Tag', 'tag') RETURNING id INTO v_tag;
    INSERT INTO tags (name, slug) VALUES ('Tag 2', 'tag-2') RETURNING id INTO v_tag2;

    BEGIN
        INSERT INTO brands (name, slug) VALUES ('Duplicada', 'marca');
        RAISE EXCEPTION 'Se esperaba slug de marca duplicado';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    -- ------------------------------------------------------------------
    -- Producto 1 + categoría primaria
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

    -- Segunda primaria: debe fallar por el único parcial.
    BEGIN
        INSERT INTO product_categories (product_id, category_id, is_primary)
        VALUES (v_product, v_category3, true);
        RAISE EXCEPTION 'Se esperaba una segunda categoría primaria';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    -- Membresía no primaria: no debe cambiar la caché ni updated_at.
    SELECT updated_at INTO v_updated FROM products WHERE id = v_product;
    INSERT INTO product_categories (product_id, category_id, is_primary)
    VALUES (v_product, v_category3, false);

    SELECT category_id INTO v_value FROM products WHERE id = v_product;
    IF v_value IS DISTINCT FROM v_category2 THEN
        RAISE EXCEPTION 'Una membresía no primaria no debe cambiar la caché';
    END IF;

    SELECT updated_at INTO v_updated2 FROM products WHERE id = v_product;
    IF v_updated2 IS DISTINCT FROM v_updated THEN
        RAISE EXCEPTION 'Una membresía no primaria no debe tocar updated_at';
    END IF;

    -- PK compuesta: duplicar la misma relación debe fallar.
    BEGIN
        INSERT INTO product_categories (product_id, category_id, is_primary)
        VALUES (v_product, v_category2, false);
        RAISE EXCEPTION 'Se esperaba PK duplicada en product_categories';
    EXCEPTION WHEN unique_violation THEN NULL;
    END;

    -- Cambiar la primaria: primero desmarcar la actual, luego marcar la nueva.
    UPDATE product_categories
    SET is_primary = false
    WHERE product_id = v_product AND category_id = v_category2;

    UPDATE product_categories
    SET is_primary = true
    WHERE product_id = v_product AND category_id = v_category3;

    SELECT category_id INTO v_value FROM products WHERE id = v_product;
    IF v_value IS DISTINCT FROM v_category3 THEN
        RAISE EXCEPTION 'La nueva categoría primaria no se sincronizó';
    END IF;

    -- Borrar la primaria deja la caché en NULL.
    DELETE FROM product_categories
    WHERE product_id = v_product AND category_id = v_category3;

    SELECT category_id INTO v_value FROM products WHERE id = v_product;
    IF v_value IS NOT NULL THEN
        RAISE EXCEPTION 'La caché de categoría debería quedar NULL';
    END IF;

    -- ------------------------------------------------------------------
    -- Cambio de product_id: la caché debe actualizarse en ambos productos
    -- ------------------------------------------------------------------
    -- La fila category2 sigue existiendo como no primaria; reactivarla.
    UPDATE product_categories
    SET is_primary = true
    WHERE product_id = v_product AND category_id = v_category2;

    INSERT INTO products (slug, name, price_cents)
    VALUES ('catalog-test-2', 'Producto 2', 2000)
    RETURNING id INTO v_product2;

    UPDATE product_categories
    SET product_id = v_product2
    WHERE product_id = v_product AND category_id = v_category2;

    SELECT category_id INTO v_value FROM products WHERE id = v_product;
    IF v_value IS NOT NULL THEN
        RAISE EXCEPTION 'El producto viejo debería quedar sin categoría';
    END IF;

    SELECT category_id INTO v_value FROM products WHERE id = v_product2;
    IF v_value IS DISTINCT FROM v_category2 THEN
        RAISE EXCEPTION 'El producto nuevo debería recibir la categoría primaria';
    END IF;

    -- ------------------------------------------------------------------
    -- Imágenes: una primaria y checks de URL/posición/dimensiones/MIME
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

    BEGIN
        INSERT INTO product_images (product_id, url)
        VALUES (v_product, '   ');
        RAISE EXCEPTION 'Se esperaba un error de URL vacía';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        INSERT INTO product_images (product_id, url, position)
        VALUES (v_product, 'https://example.com/c.jpg', -1);
        RAISE EXCEPTION 'Se esperaba un error de posición negativa';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        INSERT INTO product_images (product_id, url, width_px)
        VALUES (v_product, 'https://example.com/d.jpg', 0);
        RAISE EXCEPTION 'Se esperaba un error de ancho no positivo';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        INSERT INTO product_images (product_id, url, height_px)
        VALUES (v_product, 'https://example.com/e.jpg', -1);
        RAISE EXCEPTION 'Se esperaba un error de alto no positivo';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        INSERT INTO product_images (product_id, url, mime_type)
        VALUES (v_product, 'https://example.com/f.txt', 'text/plain');
        RAISE EXCEPTION 'Se esperaba un error de MIME no image/*';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    -- ------------------------------------------------------------------
    -- Revisiones: snapshot objeto y changed_fields no vacío/sin NULL
    -- ------------------------------------------------------------------
    INSERT INTO product_revisions (product_id, snapshot, changed_fields)
    VALUES (v_product, '{}'::jsonb, ARRAY['name']);

    BEGIN
        INSERT INTO product_revisions (product_id, snapshot, changed_fields)
        VALUES (v_product, '1'::jsonb, ARRAY['name']);
        RAISE EXCEPTION 'Se esperaba un error de snapshot no objeto';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        INSERT INTO product_revisions (product_id, snapshot, changed_fields)
        VALUES (v_product, '{}'::jsonb, '{}'::text[]);
        RAISE EXCEPTION 'Se esperaba un error de changed_fields vacío';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    BEGIN
        INSERT INTO product_revisions (product_id, snapshot, changed_fields)
        VALUES (v_product, '{}'::jsonb, ARRAY['name', NULL]::text[]);
        RAISE EXCEPTION 'Se esperaba un error de NULL en changed_fields';
    EXCEPTION WHEN check_violation THEN NULL;
    END;

    -- ------------------------------------------------------------------
    -- Tags: relación y borrado en cascada sin borrar el producto
    -- ------------------------------------------------------------------
    INSERT INTO product_tags (product_id, tag_id) VALUES (v_product, v_tag);
    INSERT INTO product_tags (product_id, tag_id) VALUES (v_product2, v_tag2);

    DELETE FROM tags WHERE id = v_tag2;

    SELECT count(*) INTO v_count FROM product_tags WHERE product_id = v_product2;
    IF v_count <> 0 THEN
        RAISE EXCEPTION 'Borrar un tag debería limpiar product_tags';
    END IF;

    SELECT count(*) INTO v_count FROM products WHERE id = v_product2;
    IF v_count <> 1 THEN
        RAISE EXCEPTION 'Borrar un tag no debe borrar el producto';
    END IF;

    -- ------------------------------------------------------------------
    -- Borrar categoría primaria: caché NULL y relación eliminada
    -- ------------------------------------------------------------------
    DELETE FROM categories WHERE id = v_category2;

    SELECT category_id INTO v_value FROM products WHERE id = v_product2;
    IF v_value IS NOT NULL THEN
        RAISE EXCEPTION 'category_id debería quedar NULL al borrar la categoría';
    END IF;

    SELECT count(*) INTO v_count FROM product_categories WHERE product_id = v_product2;
    IF v_count <> 0 THEN
        RAISE EXCEPTION 'La relación con la categoría debería desaparecer';
    END IF;

    -- ------------------------------------------------------------------
    -- Borrar producto: cascada de imágenes, revisiones y tags
    -- ------------------------------------------------------------------
    DELETE FROM products WHERE id = v_product;

    SELECT count(*) INTO v_count FROM product_images WHERE product_id = v_product;
    IF v_count <> 0 THEN RAISE EXCEPTION 'Las imágenes no se borraron en cascada'; END IF;

    SELECT count(*) INTO v_count FROM product_revisions WHERE product_id = v_product;
    IF v_count <> 0 THEN RAISE EXCEPTION 'Las revisiones no se borraron en cascada'; END IF;

    SELECT count(*) INTO v_count FROM product_tags WHERE product_id = v_product;
    IF v_count <> 0 THEN RAISE EXCEPTION 'Los tags no se borraron en cascada'; END IF;

    -- Borrar marca deja brand_id NULL en el producto restante.
    DELETE FROM brands WHERE id = v_brand;
    SELECT brand_id INTO v_value FROM products WHERE id = v_product2;
    IF v_value IS NOT NULL THEN RAISE EXCEPTION 'brand_id debería quedar NULL'; END IF;

    -- ------------------------------------------------------------------
    -- FK inválida de categoría
    -- ------------------------------------------------------------------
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
