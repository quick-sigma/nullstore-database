# Jobs de métricas

Los procedimientos viven en `schemas/products.sql`:

- `public.run_metrics_rollup()`: rollup absoluto e idempotente desde los shards diarios + carryover.
- `public.run_metrics_retention()`: pliega días antiguos en carryover y los poda.

Ambos usan `pg_try_advisory_xact_lock`, así que pueden invocarse en paralelo sin
solaparse: la segunda ejecución retorna sin hacer trabajo.

## Opción A: pg_cron

Requisitos: extensión `pg_cron` instalada en el servidor y permitida por el
hosting. Aplicar una vez:

```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f jobs/pg_cron.sql
```

Deja programados:

- `metrics-rollup` cada 15 segundos.
- `metrics-retention` todos los días a las 03:00.

La sintaxis de intervalo (`'15 seconds'`) requiere una versión de pg_cron que
la soporte; el mínimo es 1 segundo y el máximo 59.

## Opción B: timer del sistema operativo

Si no hay `pg_cron`, ejecutar los archivos de fallback con `psql`:

```bash
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -1 -f jobs/rollup.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -1 -f jobs/retention.sql
```

Ejemplo de systemd para el rollup cada 15 segundos:

```ini
# /etc/systemd/system/nullstore-metrics-rollup.service
[Unit]
Description=NullStore metrics rollup

[Service]
Type=oneshot
EnvironmentFile=/etc/nullstore/metrics.env
ExecStart=/usr/bin/psql ${DATABASE_URL} -v ON_ERROR_STOP=1 -c "CALL public.run_metrics_rollup();"
```

```ini
# /etc/systemd/system/nullstore-metrics-rollup.timer
[Unit]
Description=Run NullStore metrics rollup every 15 seconds

[Timer]
OnBootSec=15s
OnUnitActiveSec=15s
AccuracySec=1s

[Install]
WantedBy=timers.target
```

Para la retención, usar `OnCalendar=*-*-* 03:00:00 UTC` y `Persistent=true`.

## Notas

- `metric_day()` usa UTC. Si el día de negocio cambia a otra zona, hay que
  actualizar la función y coordinar writer, rollup y retención; no cambiar
  retroactivamente.
- `product_metrics` es 100 % derivado: se puede reconstruir desde
  `product_metric_daily` + `product_metric_carryover`. Nunca truncar
  `product_metric_carryover`.
- La retención conserva 35 días de shards; la ventana de 30 días queda cubierta.
- El rollup no toca `products.updated_at`; las métricas solo actualizan
  `product_metrics.computed_at`.
