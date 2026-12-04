-- Fallback de pg_cron: ejecutar una vez al día (03:00 UTC).
-- El advisory lock dentro del procedimiento evita solapamientos.
CALL public.run_metrics_retention();
