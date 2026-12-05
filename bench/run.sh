#!/usr/bin/env bash
# Reproduce el benchmark de 200k filas.
# Requisitos: psql y una base PostgreSQL 19 DEDICADA (hace TRUNCATE).
#
#   DATABASE_URL=postgres://... ./bench/run.sh
set -euo pipefail

: "${DATABASE_URL:?Define DATABASE_URL (base dedicada; el seed hace TRUNCATE)}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
mkdir -p bench/plans

psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public;"
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -1 -f schemas/products.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f bench/seed.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -1 -f migrations/0004_catalog_indexes.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -c "ANALYZE products; ANALYZE product_metrics;"

psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f bench/queries.sql > bench/plans/explain.txt
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f bench/index_audit.sql > bench/plans/index_audit.txt

echo "OK: planes en bench/plans/explain.txt y bench/plans/index_audit.txt"
