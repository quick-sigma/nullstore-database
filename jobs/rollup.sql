-- Fallback de pg_cron: ejecutar cada 15 s desde systemd/cron del SO.
-- El advisory lock dentro del procedimiento evita solapamientos.
CALL public.run_metrics_rollup();
