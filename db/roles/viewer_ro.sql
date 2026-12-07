-- =====================================================================
-- viewer_ro.sql — пользователь базы для просмотра людьми (pgAdmin, DBeaver).
-- ТЗ v1.4, п. 6. Только чтение: ничего не может добавить, изменить, удалить.
--
-- Создавать роли может только суперпользователь, поэтому файл запускается
-- под postgres (у admin нет права CREATE ROLE). Права на таблицы выдаёт
-- миграция 003_viewer.sql под admin. Обычно оба шага делает db/apply_003.ps1.
--   psql -U postgres -d settlements -f db/roles/viewer_ro.sql
-- Пароль задаётся отдельно: psql -U postgres -c "\password viewer_ro"
-- Повторный запуск безопасен: роль не пересоздаётся, настройки ставятся заново.
-- =====================================================================

\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'viewer_ro') THEN
    CREATE ROLE viewer_ro LOGIN;
  END IF;
END $$;

-- Никаких особых прав: не суперпользователь, не создаёт базы и роли,
-- не наследует чужих ролей. Не больше 10 подключений одновременно (pgAdmin открывает несколько).
ALTER ROLE viewer_ro LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT
                     NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 10;

-- Вторая защита: каждая транзакция только на чтение, долгие запросы
-- обрываются через 60 секунд, брошенное соединение — через 10 минут.
ALTER ROLE viewer_ro SET default_transaction_read_only = on;
ALTER ROLE viewer_ro SET statement_timeout = '60s';
ALTER ROLE viewer_ro SET idle_in_transaction_session_timeout = '10min';

COMMIT;
