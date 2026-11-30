-- Disable Luna background jobs while keeping all Luna tables and progress intact.
-- Reversible: set active=true for these job names to re-enable.
UPDATE cron.job
SET active = false
WHERE jobname IN ('luna-daily-status-tick', 'luna-rewards-every-10-seconds');
