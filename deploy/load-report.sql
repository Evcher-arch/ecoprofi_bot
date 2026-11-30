-- Нагрузка на поиск и время ответа по operation_log: нужна ли параллельная обработка.
-- Запуск на сервере (период в днях, по умолчанию 30):
--   docker compose exec -T db psql -U ecoprofi_owner -d ecoprofi -v days=30 -f - < deploy/load-report.sql
--
-- Источники:
--   VK      — component='bot' без details.channel (ecoprofi/bot/api.py: answer);
--   Mini App — details.channel='miniapp', event='attempt' (worker.py: _complete/_record).
-- created_at = now() транзакции. В VK весь запрос идёт одной неявной транзакцией, поэтому
-- created_at ≈ начало обработки; в Mini App запись делается отдельной транзакцией в конце
-- попытки, поэтому created_at ≈ её конец. Ниже начало и конец восстанавливаются через duration_ms.
-- Отказы not_subscribed (без поиска) и ответы 503 (в operation_log не пишутся) не учитываются.

\if :{?days}
\else
  \set days 30
\endif
\pset footer off

CREATE TEMP VIEW search_op AS
SELECT channel, outcome, duration_ms, search_ms, generation_ms, tokens, repeat,
       CASE channel WHEN 'vk' THEN ts ELSE ts - make_interval(secs => duration_ms / 1000.0) END AS started,
       CASE channel WHEN 'vk' THEN ts + make_interval(secs => duration_ms / 1000.0) ELSE ts END AS finished
FROM (
    SELECT created_at AT TIME ZONE 'Europe/Moscow' AS ts,
           CASE WHEN details->>'channel' = 'miniapp' THEN 'miniapp' ELSE 'vk' END AS channel,
           outcome,
           (details->>'duration_ms')::int AS duration_ms,
           (details->>'search_ms')::int AS search_ms,
           (details->>'generation_ms')::int AS generation_ms,
           (details->>'tokens')::int AS tokens,
           coalesce((details->>'repeat')::boolean, false) AS repeat
    FROM operation_log
    WHERE component = 'bot'
      AND created_at >= now() - interval '1 day' * :days
      AND details ? 'duration_ms'
      AND (details->>'channel' IS NULL OR details->>'event' = 'attempt')
) raw;

\echo
\echo '== 1. Время обработки одного запроса (мс) и потолок последовательной обработки'
SELECT channel,
       count(*)                                                     AS n,
       percentile_disc(0.5)  WITHIN GROUP (ORDER BY duration_ms)    AS p50_ms,
       percentile_disc(0.95) WITHIN GROUP (ORDER BY duration_ms)    AS p95_ms,
       max(duration_ms)                                             AS max_ms,
       round(avg(search_ms))                                        AS avg_search_ms,
       round(avg(generation_ms))                                    AS avg_llm_ms,
       round(60000.0 / nullif(avg(duration_ms), 0), 1)              AS ceiling_per_min
FROM search_op
GROUP BY channel
ORDER BY channel;

\echo
\echo '== 2. Исходы'
SELECT channel, outcome, count(*) AS n, count(*) FILTER (WHERE repeat) AS repeats
FROM search_op
GROUP BY channel, outcome
ORDER BY channel, n DESC;

\echo
\echo '== 3. Профиль по часам (МСК): всего запросов и максимум за один час'
WITH h AS (
    SELECT date_trunc('hour', started) AS hour, channel, count(*) AS n
    FROM search_op GROUP BY 1, 2
)
SELECT extract(hour FROM hour)::int AS hour_msk, channel, sum(n) AS total, max(n) AS busiest_hour
FROM h
GROUP BY 1, 2
ORDER BY 1, 2;

\echo
\echo '== 4. Самые загруженные 5-минутные окна (busy_share >= 1 — очередь точно копилась)'
SELECT date_bin('5 minutes', started, timestamp '2000-01-01') AS window_msk,
       channel,
       count(*)                                  AS n,
       round(sum(duration_ms) / 300000.0, 2)     AS busy_share,
       max(duration_ms)                          AS max_ms
FROM search_op
GROUP BY 1, 2
ORDER BY busy_share DESC, n DESC
LIMIT 15;

\echo
\echo '== 5. Непрерывные серии: следующий запрос начат < 2 с после конца предыдущего'
\echo '   (обработка идёт по одному, так что серия = время, пока в очереди кто-то ждал)'
WITH ordered AS (
    SELECT channel, started, finished, duration_ms,
           CASE WHEN started - lag(finished) OVER w < interval '2 seconds' THEN 0 ELSE 1 END AS new_burst
    FROM search_op
    WINDOW w AS (PARTITION BY channel ORDER BY started)
), bursts AS (
    SELECT *, sum(new_burst) OVER (PARTITION BY channel ORDER BY started) AS burst_no
    FROM ordered
)
SELECT channel,
       min(started)::timestamp(0)                                        AS burst_start_msk,
       count(*)                                                          AS requests,
       round(extract(epoch FROM max(finished) - min(started)))::int      AS busy_seconds,
       round(extract(epoch FROM max(finished) - min(started))
             - (array_agg(duration_ms ORDER BY started DESC))[1] / 1000.0)::int AS last_waited_up_to_s
FROM bursts
GROUP BY channel, burst_no
HAVING count(*) > 1
ORDER BY busy_seconds DESC
LIMIT 15;

\echo
\echo '== 6. Mini App: ожидание в очереди (только живые сессии, старые удаляет очистка)'
SELECT count(*)                                                                         AS n,
       percentile_disc(0.5)  WITHIN GROUP (ORDER BY started_at - queued_at)             AS p50_wait,
       percentile_disc(0.95) WITHIN GROUP (ORDER BY started_at - queued_at)             AS p95_wait,
       max(started_at - queued_at)                                                      AS max_wait
FROM miniapp_request
WHERE started_at IS NOT NULL AND queued_at IS NOT NULL;

\echo
\echo '== 7. Mini App: отказы из-за очереди и бюджета'
SELECT coalesce(details->>'error_code', outcome) AS code, count(*) AS n
FROM operation_log
WHERE component = 'bot'
  AND created_at >= now() - interval '1 day' * :days
  AND details->>'channel' = 'miniapp'
  AND (details->>'error_code' IN ('429:queue_full', 'attempt_timeout', 'service_unavailable', 'temporary_error'))
GROUP BY 1
ORDER BY n DESC;
SELECT 'queue_timeout (живые сессии)' AS code, count(*) AS n
FROM miniapp_request WHERE error_code = 'queue_timeout';
