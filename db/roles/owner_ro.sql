-- =====================================================================
-- owner_ro.sql — пользователь базы для хозяйки магазина (сервер owner_mcp, её Claude).
-- ТЗ v1.20, п. 6. Только чтение: видит все данные и отчёты, сама делает
-- файл платёжек и аналитику, но ничего не может добавить, изменить, удалить.
--
-- Права на чтение берутся у роли viewer_ro (членство с наследованием):
-- всё, что миграции выдают viewer_ro, owner_ro получает автоматически,
-- писать не может ни та, ни другая. Отдельный пользователь нужен, чтобы
-- у хозяйки был свой пароль, свои ограничения и его можно было отключить,
-- не трогая viewer_ro (pgAdmin заказчика).
--
-- Запускать под postgres (создавать роли может только суперпользователь):
--   psql -U postgres -d settlements -f db/roles/owner_ro.sql
-- Пароль задаётся отдельно: psql -U postgres -c "\password owner_ro"
-- Обычно всё делает db/apply_owner.ps1. Повторный запуск безопасен.
-- Отключить доступ: ALTER ROLE owner_ro NOLOGIN;  (под postgres)
-- =====================================================================

\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'viewer_ro') THEN
    RAISE EXCEPTION 'Нет роли viewer_ro: сначала db/apply_003.ps1';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '003_viewer') THEN
    RAISE EXCEPTION 'Миграция 003_viewer не применена: сначала db/apply_003.ps1';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'owner_ro') THEN
    CREATE ROLE owner_ro LOGIN;
  END IF;
END $$;

-- Никаких особых прав. Не больше 3 подключений (owner_mcp держит до 2).
ALTER ROLE owner_ro LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE INHERIT
                    NOREPLICATION NOBYPASSRLS CONNECTION LIMIT 3;

-- Вторая защита: каждая транзакция только на чтение; долгий запрос
-- обрывается через 60 секунд (ноутбук слабый), брошенное соединение — через 10 минут.
ALTER ROLE owner_ro SET default_transaction_read_only = on;
ALTER ROLE owner_ro SET statement_timeout = '60s';
ALTER ROLE owner_ro SET idle_in_transaction_session_timeout = '10min';
ALTER ROLE owner_ro SET work_mem = '16MB';

-- Права только на чтение — от viewer_ro. SET FALSE: стать viewer_ro
-- командой SET ROLE нельзя (и не нужно), ADMIN FALSE: раздавать роль нельзя.
GRANT viewer_ro TO owner_ro WITH INHERIT TRUE, SET FALSE, ADMIN FALSE;

DO $$
BEGIN
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO owner_ro', current_database());
END $$;

-- owner_ro не должна состоять ни в каких ролях, кроме viewer_ro
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_auth_members m
               JOIN pg_roles r ON r.oid = m.member
               JOIN pg_roles g ON g.oid = m.roleid
              WHERE r.rolname = 'owner_ro' AND g.rolname <> 'viewer_ro') THEN
    RAISE EXCEPTION 'owner_ro состоит в лишних ролях; так быть не должно';
  END IF;
END $$;

COMMIT;
