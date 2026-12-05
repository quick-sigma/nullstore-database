# ADR 0005 · Relaciones del catálogo

- **Estado:** aceptado
- **Fecha:** 2026-12-05
- **Contexto:** migración `0005_catalog_relations.sql` (#5a)

## Decisiones

### 1. Categoría primaria: fuente y caché

`product_categories.is_primary` es la fuente de verdad de la categoría primaria.
`products.category_id` es una **caché denormalizada** para filtros rápidos y
para los índices de catálogo de #4.

El trigger `sync_primary_category` recalcula la caché después de INSERT/UPDATE/
DELETE en `product_categories` y solo actualiza `products` cuando el valor
cambia. Así se disparan `products_set_updated_at` y `products_notify_catalog`
solo cuando la primaria cambia de verdad.

**Contrato de escritura:** el índice único parcial
`product_categories_primary_uidx` es inmediato (no `DEFERRABLE`). Para reasignar
la primaria hay que hacer, en una misma transacción:

1. `UPDATE product_categories SET is_primary = false WHERE ...actual;`
2. `UPDATE/INSERT ... SET is_primary = true WHERE ...nueva;`

Hacerlo al revés produce `unique_violation`. La API escribe la primaria en
`product_categories`; no debe escribir `products.category_id` directamente.

### 2. Imagen primaria

Mismo contrato que la categoría: `product_images_primary_uidx` es un único
parcial inmediato. Para promover otra imagen, primero se desmarca la actual y
luego se marca la nueva, en una transacción.

### 3. Soft delete vs hard delete

- `categories` usa `deleted_at` porque el árbol y las URLs pueden necesitar
  historia y reutilización de slug. El único de slug es parcial
  (`WHERE deleted_at IS NULL`).
- `brands` y `tags` usan hard delete: son catálogos planos, sin jerarquía.
  `products.brand_id` queda en `NULL` y `product_tags` cae en cascada.

### 4. Árbol de categorías

`categories_parent_check` solo bloquea la auto-referencia directa
(`parent_id = id`). No intenta detectar ciclos profundos en un CHECK: no es
posible sin recursión y sería caro en cada escritura.

La aplicación debe:

- validar el nuevo padre con una consulta recursiva antes de asignarlo;
- usar `WITH RECURSIVE ... CYCLE` (o un `path` con detección) al recorrer el
  árbol.

Si en el futuro se necesita garantía en la base, se puede añadir un trigger
recursivo en una migración aparte.

### 5. Revisiones e imágenes: CHECKs

- `product_revisions.snapshot` debe ser un objeto JSON (`jsonb_typeof = 'object'`).
- `changed_fields` no puede estar vacío ni contener `NULL`.
- `product_images.width_px`/`height_px` son `NULL` si se desconocen; si se
  informan, deben ser positivos (`> 0`). `position >= 0`.
- `product_images.url` no puede ser vacía; `mime_type` debe empezar por `image/`.

## Consecuencias

- La caché `products.category_id` puede desincronizarse si se escribe
  directamente; la API debe usar `product_categories`.
- Las FKs de `products` validan datos existentes: una base con
  `category_id`/`brand_id` huérfanos debe limpiarse antes de aplicar `0005`.
- Los triggers de `updated_at` de categorías/marcas y los de relaciones no
  forman parte de este ADR; llegan en `0006` (#3).
- Variantes e inventario quedan en #10, bloqueados por D1.
