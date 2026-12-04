-- ============================================================================
-- Programación con pg_cron (spec v2, C4)
--
-- Requisitos:
--   * Extensión pg_cron instalada y permitida por el hosting.
--   * Haber aplicado schemas/products.sql.
--   * Ejecutar como un rol con permiso para crear la extensión y jobs.
--
-- Si pg_cron no está disponible, usar jobs/rollup.sql y jobs/retention.sql
-- con un timer del sistema operativo (ver jobs/README.md).
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS pg_cron;

SELECT cron.schedule(
    'metrics-rollup',
    '15 seconds',
    $$CALL public.run_metrics_rollup()$$
);

SELECT cron.schedule(
    'metrics-retention',
    '0 3 * * *',
    $$CALL public.run_metrics_retention()$$
);
