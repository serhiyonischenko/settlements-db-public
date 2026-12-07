"""
owner_mcp/server.py — MCP-сервер «только просмотр» для хозяйки магазина.

ТЗ v1.20, п. 6.2; шаги для людей — docs/OWNER_MCP.md.

Схема: Claude хозяйки (облако Anthropic) → Tailscale Funnel (https://<ноутбук>.ts.net)
→ этот сервер на 127.0.0.1 → PostgreSQL под пользователем owner_ro (только чтение).

Защита (каждый слой работает сам по себе):
  1. /mcp отвечает только адресам Anthropic (X-Forwarded-For от Funnel);
  2. вход через Google (OAuth) и белый список почт OWNER_MCP_USERS;
     чужая почта получает 401 на каждом запросе;
  3. ни одного инструмента записи; все запросы в транзакции READ ONLY;
  4. в базе owner_ro: SELECT без права записи, default_transaction_read_only;
  5. лимиты: 30 с на запрос, 500 строк, 2 запроса к базе одновременно,
     ограничение частоты вызовов на пользователя;
  6. журнал: кто, когда, какой инструмент и запрос (без паролей и токенов).

Настройки — в .env в корне репозитория (C:\\settlements-db-main\\.env), см. .env.example.
Секреты в журнал и в ответы не выводятся.
"""

from __future__ import annotations

import asyncio
import datetime as dt
import decimal
import ipaddress
import json
import logging
import os
import re
import sys
import threading
import time
import uuid
from pathlib import Path
from typing import Any

import psycopg
from fastmcp import FastMCP
from fastmcp.exceptions import ToolError
from fastmcp.server.auth.providers.google import GoogleProvider
from fastmcp.server.dependencies import get_access_token
from fastmcp.server.middleware.rate_limiting import RateLimitingMiddleware

# ---------------------------------------------------------------------------
# Настройки
# ---------------------------------------------------------------------------

REPO_ROOT = Path(__file__).resolve().parent.parent

# Адреса, с которых Claude ходит к MCP-серверам (docs: platform.claude.com/docs/en/api/ip-addresses)
ANTHROPIC_NETS = ("160.79.104.0/21", "153.61.208.0/20")

# Куда Claude возвращается после входа (OAuth redirect_uri клиента)
CLAUDE_CALLBACKS = (
    "https://claude.ai/api/mcp/auth_callback",
    "https://claude.com/api/mcp/auth_callback",
)

MAX_ROWS = 500
STATEMENT_TIMEOUT_MS = 30_000
MAX_SQL_LEN = 20_000
DB_CONCURRENCY = 2

# Роли: viewer — все инструменты (свободные запросы на чтение и отчёты);
# reports — только готовые отчёты, без sql_query. Записи нет ни у одной роли.
ROLES = {"viewer", "reports"}


def load_env(path: Path) -> dict[str, str]:
    """Простой разбор .env (как в .ps1-скриптах): KEY=VALUE, # — комментарий."""
    cfg: dict[str, str] = {}
    if not path.exists():
        return cfg
    for raw in path.read_text(encoding="utf-8-sig").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, val = line.partition("=")
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in "\"'":
            val = val[1:-1]
        cfg[key.strip()] = val
    return cfg


ENV = {**load_env(Path(os.environ.get("SETTLEMENTS_ENV", REPO_ROOT / ".env"))), **{
    k: v for k, v in os.environ.items() if k.startswith(("OWNER_", "PG"))
}}


def cfg(name: str, default: str | None = None, *, required: bool = False) -> str:
    val = ENV.get(name, "")
    if val == "":
        if required:
            sys.exit(f"ERROR: {name} is empty in .env (see docs/OWNER_MCP.md)")
        return default or ""
    return val


def parse_users(text: str) -> dict[str, str]:
    """OWNER_MCP_USERS=почта:роль,почта2:роль → {почта: роль}."""
    users: dict[str, str] = {}
    for part in re.split(r"[,;\s]+", text.strip()):
        if not part:
            continue
        email, _, role = part.partition(":")
        email, role = email.strip().lower(), (role.strip().lower() or "viewer")
        if "@" not in email or role not in ROLES:
            sys.exit(f"ERROR: bad OWNER_MCP_USERS entry (email:role, role one of {sorted(ROLES)})")
        users[email] = role
    if not users:
        sys.exit("ERROR: OWNER_MCP_USERS is empty")
    return users


# ---------------------------------------------------------------------------
# Журнал
# ---------------------------------------------------------------------------

LOG_DIR = Path(cfg("OWNER_MCP_LOG_DIR", str(Path(cfg("BACKUP_DIR", r"C:\settlements-backup")) / "owner_mcp")))
LOG_DIR.mkdir(parents=True, exist_ok=True)
_audit_lock = threading.Lock()

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    handlers=[logging.FileHandler(LOG_DIR / "server.log", encoding="utf-8")]
    + ([logging.StreamHandler()] if sys.stderr else []),
)
log = logging.getLogger("owner_mcp")


def audit(**fields: Any) -> None:
    rec = {"ts": dt.datetime.now().isoformat(timespec="seconds"), **fields}
    line = json.dumps(rec, ensure_ascii=False, default=str)
    with _audit_lock, open(LOG_DIR / "audit.log", "a", encoding="utf-8") as f:
        f.write(line + "\n")


# ---------------------------------------------------------------------------
# Вход: Google + белый список
# ---------------------------------------------------------------------------


class AllowlistGoogleProvider(GoogleProvider):
    """Google OAuth, но токен действует только для почт из белого списка."""

    def __init__(self, *, users: dict[str, str], **kwargs: Any):
        super().__init__(**kwargs)
        self._users = users

    async def load_access_token(self, token: str):  # type: ignore[override]
        access = await super().load_access_token(token)
        if access is None:
            return None
        claims = access.claims or {}
        email = str(claims.get("email") or "").lower()
        verified = claims.get("email_verified") in (True, "true", "True")
        if not verified or email not in self._users:
            log.warning("rejected token: email not allowed (%s)", email or "-")
            audit(event="rejected", email=email or None, reason="not in allowlist or unverified")
            return None
        return access


def current_user(users: dict[str, str]) -> tuple[str, str]:
    access = get_access_token()
    email = str(((access.claims if access else None) or {}).get("email") or "").lower()
    role = users.get(email)
    if not role:  # не должно случиться: load_access_token уже отказал бы
        raise ToolError("Доступ запрещён")
    return email, role


# ---------------------------------------------------------------------------
# Фильтр адресов для /mcp (чистое ASGI-middleware)
# ---------------------------------------------------------------------------


class AnthropicOnlyMiddleware:
    """Пропускает к /mcp только запросы с адресов Anthropic.

    Funnel проксирует запрос на 127.0.0.1 и дописывает адрес клиента последним
    в X-Forwarded-For; берём именно последний (клиент может прислать свой заголовок,
    но Funnel добавит настоящий адрес после него). Страницы входа (/authorize,
    /auth/callback, /consent, /token, /register, /.well-known) не фильтруются:
    их открывает браузер хозяйки и сервер Claude.
    """

    def __init__(self, app, *, enabled: bool, mcp_path: str = "/mcp"):
        self.app = app
        self.enabled = enabled
        self.mcp_path = mcp_path.rstrip("/")
        self.nets = [ipaddress.ip_network(n) for n in ANTHROPIC_NETS]

    def _allowed(self, ip_text: str) -> bool:
        try:
            ip = ipaddress.ip_address(ip_text.strip())
        except ValueError:
            return False
        if ip.version == 6 and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        return any(ip in n for n in self.nets)

    async def __call__(self, scope, receive, send):
        if scope["type"] == "http" and self.enabled:
            path = scope.get("path", "")
            if path == self.mcp_path or path.startswith(self.mcp_path + "/"):
                headers = {k.decode("latin-1").lower(): v.decode("latin-1") for k, v in scope.get("headers", [])}
                xff = headers.get("x-forwarded-for", "")
                client_ip = xff.split(",")[-1].strip() if xff else ""
                if not client_ip or not self._allowed(client_ip):
                    log.warning("blocked /mcp from %s", client_ip or "(no X-Forwarded-For)")
                    audit(event="blocked_ip", ip=client_ip or None)
                    body = b'{"error":"forbidden"}'
                    await send({"type": "http.response.start", "status": 403,
                                "headers": [(b"content-type", b"application/json"),
                                            (b"content-length", str(len(body)).encode())]})
                    await send({"type": "http.response.body", "body": body})
                    return
        await self.app(scope, receive, send)


# ---------------------------------------------------------------------------
# База
# ---------------------------------------------------------------------------

_db_sem = asyncio.Semaphore(DB_CONCURRENCY)


def _conninfo() -> dict[str, Any]:
    return dict(
        host=cfg("PGHOST", "localhost"),
        port=int(cfg("PGPORT", "5432")),
        dbname=cfg("PGDATABASE", "settlements"),
        user="owner_ro",  # всегда только этот пользователь, не из настроек
        password=cfg("OWNER_RO_PASSWORD", required=True),
        connect_timeout=5,
        application_name="owner_mcp",
        options=f"-c statement_timeout={STATEMENT_TIMEOUT_MS} -c default_transaction_read_only=on",
    )


def _jsonable(v: Any) -> Any:
    if v is None or isinstance(v, (bool, int, str)):
        return v
    if isinstance(v, float):
        return v
    if isinstance(v, decimal.Decimal):
        return str(v)  # точно, без потерь копеек
    if isinstance(v, (dt.date, dt.datetime, dt.time)):
        return v.isoformat()
    if isinstance(v, (list, tuple)):
        return [_jsonable(x) for x in v]
    if isinstance(v, dict):
        return {str(k): _jsonable(x) for k, x in v.items()}
    return str(v)


def _run_sync(sql: str, params: tuple | dict | None) -> dict[str, Any]:
    with psycopg.connect(**_conninfo()) as conn:
        conn.read_only = True  # BEGIN READ ONLY
        with conn.cursor() as cur:
            cur.execute(sql, params, prepare=False)
            if cur.description is None:
                return {"columns": [], "rows": [], "row_count": 0, "truncated": False}
            cols = [d.name for d in cur.description]
            rows = cur.fetchmany(MAX_ROWS + 1)
        conn.rollback()  # ничего не фиксируем, даже если бы могли
    truncated = len(rows) > MAX_ROWS
    rows = rows[:MAX_ROWS]
    return {
        "columns": cols,
        "rows": [[_jsonable(v) for v in r] for r in rows],
        "row_count": len(rows),
        "truncated": truncated,
    }


async def run_query(sql: str, params: tuple | dict | None = None) -> dict[str, Any]:
    async with _db_sem:
        try:
            return await asyncio.to_thread(_run_sync, sql, params)
        except psycopg.errors.QueryCanceled:
            raise ToolError("Запрос выполнялся дольше 30 секунд и был остановлен. Упростите запрос (меньше период, фильтр по поставщику).")
        except psycopg.errors.InsufficientPrivilege as e:
            raise ToolError(f"Нет права: доступ только на чтение. ({e.diag.message_primary})")
        except psycopg.errors.ReadOnlySqlTransaction:
            raise ToolError("Изменять данные нельзя: доступ только на чтение.")
        except psycopg.Error as e:
            msg = (e.diag.message_primary if getattr(e, "diag", None) else None) or type(e).__name__
            raise ToolError(f"Ошибка базы: {msg}")


_FIRST_WORD = re.compile(r"^\s*(?:(?:--[^\n]*\n)|(?:/\*.*?\*/)|\s)*([A-Za-z]+)", re.S)


def check_sql(sql: str) -> None:
    if len(sql) > MAX_SQL_LEN:
        raise ToolError("Слишком длинный запрос")
    m = _FIRST_WORD.match(sql)
    word = (m.group(1).lower() if m else "")
    if word not in {"select", "with", "values", "table", "explain", "show"}:
        raise ToolError("Разрешены только запросы на чтение (SELECT / WITH). Изменять данные нельзя.")


# ---------------------------------------------------------------------------
# Сервер и инструменты
# ---------------------------------------------------------------------------

INSTRUCTIONS = """\
База взаиморасчётов с поставщиками двух продуктовых магазинов (two stores; ФОП, плательщик ПДВ).
Доступ ТОЛЬКО НА ЧТЕНИЕ: ничего не вносить и не менять, запись отклоняется базой.
Начни с describe_database (описание таблиц и колонок). Готовые отчёты: debts, to_pay, supplier_reconciliation.
Для остального — sql_query (только SELECT, до 500 строк, до 30 секунд).
Каждая цифра — только из ответа инструмента; не оценивай «примерно». Суммы в гривнях с ПДВ.
Долг поставщика бери из v_supplier_balance.debt, не пересчитывай.
Платёжки и внесение данных делает Owner; если нашлась ошибка в данных — сформулируй, что передать Сергію.
"""

DESCRIBE_TEXT = """\
# База взаиморасчётов — что где лежит (только чтение)

Главное:
- v_supplier_balance — долг по поставщикам: purchased, returned, paid, **debt** (текущий долг), overdue (просрочено),
  delay_days (отсрочка). Строка «ОБЩИЙ ДОЛГ» (supplier_id пустой) — итог, при суммировании не складывать.
- v_invoices — накладные (приходы и возвраты, отменённые исключены): supplier, number, shop (м1/м2),
  doc_type ('приход'/'возврат'), total/vat/retail положительные, знак в sign; total_signed — с учётом знака;
  invoice_date — дата с шапки, received_date — дата прихода (пусто → invoice_date);
  paid, balance, due_date, status ('оплачена','ПРОСРОЧЕНА','частично','к оплате','нет суммы','возврат','возврат вычтен');
  pay_type 'опл' — оплачено наличными при получении; is_opening = true — начальный долг, не поставка;
  markup_pct — наценка %.
- payments — платежи поставщикам: payment_date, supplier_id, invoice_id (пусто — на общий долг), amount,
  status (в долг идут только 'проведён'; 'черновик' — ещё не проведён банком), nd, purpose, note.
- suppliers — поставщики: name, name_1c, edrpou, iban, delay_days, vat_payer, goods_group, active, pay_fixed_amount.
- tax_payments, v_tax_payments, v_tax_summary — налоги (отдельно от поставщиков).
- rules / v_rules — правила работы (текст); counterparties_1c — названия контрагентов в 1С;
  change_log — журнал изменений.

Функции-отчёты (вызывать в SELECT * FROM …):
- v_to_pay(дата) — что оплатить к дню оплаты (вт/пт); fn_next_pay_day(дата) — ближайший день оплаты;
- fn_payment_audit(дата) — проверка списка оплаты, строка row_type='ИТОГО' — итоги;
- fn_payment_split(дата) — разбивка на платёжки (только посмотреть);
- v_supplier_card(supplier_id) — карточка поставщика; fn_reconciliation(supplier_id, с, по) — акт сверки;
- v_day_data(дата) — данные за день.

Закупки за период: SUM(total_signed) из v_invoices по COALESCE(received_date, invoice_date), без is_opening.
"""


def build_server() -> tuple[FastMCP, dict[str, str]]:
    users = parse_users(cfg("OWNER_MCP_USERS", required=True))
    base_url = cfg("OWNER_MCP_BASE_URL", required=True).rstrip("/")
    if not base_url.startswith("https://"):
        sys.exit("ERROR: OWNER_MCP_BASE_URL must start with https://")

    auth = AllowlistGoogleProvider(
        users=users,
        client_id=cfg("OWNER_MCP_GOOGLE_CLIENT_ID", required=True),
        client_secret=cfg("OWNER_MCP_GOOGLE_CLIENT_SECRET", required=True),
        base_url=base_url,
        required_scopes=["openid", "https://www.googleapis.com/auth/userinfo.email"],
        jwt_signing_key=cfg("OWNER_MCP_JWT_KEY", required=True),
        allowed_client_redirect_uris=list(CLAUDE_CALLBACKS),
        cache_ttl_seconds=300,
        extra_authorize_params={"prompt": "consent select_account"},
    )

    mcp = FastMCP(name="Взаиморасчёты (просмотр)", instructions=INSTRUCTIONS, auth=auth)

    def _rate_key(ctx) -> str:
        access = get_access_token()
        return str(((access.claims if access else None) or {}).get("email") or "anon")

    mcp.add_middleware(RateLimitingMiddleware(max_requests_per_second=1.0, burst_capacity=20, get_client_id=_rate_key))

    async def _tool(name: str, role_needed: set[str], args: dict[str, Any], sql: str, params=None) -> dict[str, Any]:
        email, role = current_user(users)
        if role not in role_needed:
            audit(event="denied", email=email, tool=name)
            raise ToolError("Этот инструмент вам недоступен")
        t0 = time.monotonic()
        qid = uuid.uuid4().hex[:8]
        try:
            res = await run_query(sql, params)
            audit(event="tool", id=qid, email=email, tool=name, args=args,
                  rows=res["row_count"], truncated=res["truncated"], ms=int((time.monotonic() - t0) * 1000))
            return res
        except ToolError as e:
            audit(event="tool_error", id=qid, email=email, tool=name, args=args, error=str(e))
            raise

    def _date(text: str | None, field: str) -> dt.date | None:
        if not text:
            return None
        try:
            return dt.date.fromisoformat(text.strip())
        except ValueError:
            raise ToolError(f"{field}: дата в формате ГГГГ-ММ-ДД")

    @mcp.tool(annotations={"readOnlyHint": True, "openWorldHint": False})
    async def describe_database() -> dict[str, Any]:
        """Описание базы: какие таблицы, представления и отчёты есть и что значат колонки. Вызывать первым."""
        res = await _tool("describe_database", {"viewer", "reports"}, {}, """
            SELECT c.relname AS name,
                   CASE c.relkind WHEN 'v' THEN 'представление' ELSE 'таблица' END AS kind,
                   string_agg(a.attname || ' ' || format_type(a.atttypid, a.atttypmod), ', ' ORDER BY a.attnum) AS columns
              FROM pg_class c
              JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'public'
              JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
             WHERE c.relkind IN ('r','v') AND has_table_privilege(c.oid, 'SELECT')
             GROUP BY c.relname, c.relkind
             ORDER BY c.relkind DESC, c.relname""")
        info = await run_query("SELECT now()::timestamp(0) AS now, current_date AS today, fn_next_pay_day(current_date) AS next_pay_day")
        return {"guide": DESCRIBE_TEXT, "now": dict(zip(info["columns"], info["rows"][0])),
                "objects": [dict(zip(res["columns"], r)) for r in res["rows"]]}

    @mcp.tool(annotations={"readOnlyHint": True, "openWorldHint": False})
    async def sql_query(sql: str) -> dict[str, Any]:
        """Выполнить ОДИН запрос на чтение (SELECT или WITH) к базе PostgreSQL взаиморасчётов.
        До 500 строк (truncated=true — строк больше, уточните запрос) и до 30 секунд.
        Изменять данные нельзя. Для итогов используйте SUM/COUNT в самом запросе, а не считайте вручную."""
        check_sql(sql)
        return await _tool("sql_query", {"viewer"}, {"sql": sql[:2000]}, sql)

    @mcp.tool(annotations={"readOnlyHint": True, "openWorldHint": False})
    async def debts() -> dict[str, Any]:
        """Долг по каждому поставщику сейчас (v_supplier_balance): закуплено, возвраты, оплачено, долг, просрочено.
        Первая строка «ОБЩИЙ ДОЛГ» — итог по всем."""
        return await _tool("debts", {"viewer", "reports"}, {},
                           "SELECT * FROM v_supplier_balance ORDER BY sort_order DESC, debt DESC NULLS LAST, supplier")

    @mcp.tool(annotations={"readOnlyHint": True, "openWorldHint": False})
    async def to_pay(pay_date: str | None = None) -> dict[str, Any]:
        """Что нужно оплатить к дню оплаты (вторник или пятница). pay_date — ГГГГ-ММ-ДД; пусто — ближайший день оплаты.
        Возвращает итог (строка ИТОГО проверки) и список накладных к оплате. Только просмотр: платёжки делает Owner."""
        d = _date(pay_date, "pay_date")
        args = {"pay_date": pay_date}
        day = "COALESCE(%(d)s::date, fn_next_pay_day(current_date))"
        total = await _tool("to_pay", {"viewer", "reports"}, args,
                            f"SELECT {day} AS pay_date, * FROM fn_payment_audit({day}) WHERE row_type = 'ИТОГО'", {"d": d})
        lines = await run_query(
            f"SELECT supplier, number, invoice_date, due_date, balance, status, reason, to_pay_supplier "
            f"FROM v_to_pay({day}) ORDER BY supplier, invoice_date", {"d": d})
        return {"total": total, "invoices": lines}

    @mcp.tool(annotations={"readOnlyHint": True, "openWorldHint": False})
    async def supplier_reconciliation(supplier: str, date_from: str, date_to: str) -> dict[str, Any]:
        """Акт сверки с поставщиком за период (fn_reconciliation). supplier — часть названия;
        date_from, date_to — ГГГГ-ММ-ДД. Если под название подходят несколько поставщиков — вернёт их список."""
        d1, d2 = _date(date_from, "date_from"), _date(date_to, "date_to")
        if not d1 or not d2 or d1 > d2:
            raise ToolError("Нужен период: date_from ≤ date_to (ГГГГ-ММ-ДД)")
        args = {"supplier": supplier, "date_from": date_from, "date_to": date_to}
        found = await _tool("supplier_reconciliation", {"viewer", "reports"}, args,
                            "SELECT id, name, short_name FROM suppliers "
                            "WHERE name ILIKE %(q)s OR short_name ILIKE %(q)s OR name_1c ILIKE %(q)s ORDER BY name",
                            {"q": f"%{supplier.strip()}%"})
        if found["row_count"] != 1:
            return {"note": "Найдено не ровно одного поставщика — уточните название", "suppliers": found}
        sid = found["rows"][0][0]
        rec = await run_query("SELECT * FROM fn_reconciliation(%s, %s, %s)", (sid, d1, d2))
        return {"supplier": found["rows"][0][1], "reconciliation": rec}

    # Простые страницы для Google (Branding: home page, privacy, terms).
    # Без данных базы и без входа; IP-фильтр их не касается (он только на /mcp).
    for path, (title, body) in PUBLIC_PAGES.items():
        mcp.custom_route(path, methods=["GET"])(_page_handler(title, body))

    return mcp, users


PUBLIC_PAGES: dict[str, tuple[str, str]] = {
    "/": ("Settlements viewer", (
        "<p>Private read-only access to the accounting database of two family shops. "
        "Used only through a Claude connector by people invited by the owner. "
        "There is no public sign-up.</p>"
        "<p>Закрытый доступ только для просмотра к базе взаиморасчётов двух магазинов. "
        "Работает только через коннектор Claude у приглашённых людей.</p>"
        '<p><a href="/privacy">Privacy policy</a> · <a href="/terms">Terms of service</a></p>')),
    "/privacy": ("Privacy policy", (
        "<p>Google sign-in is used only to check your e-mail address against the list of "
        "invited users. We store only that e-mail address, the time and the text of your "
        "requests in a local log on the owner's computer, to keep a record of access. "
        "Nothing is sold, shared with third parties or used for advertising. "
        "Google data is used only for sign-in.</p>"
        "<p>To have your record removed, contact the owner who invited you.</p>"
        "<p>Вход через Google нужен только чтобы сверить почту со списком приглашённых. "
        "Хранится только почта, время и текст запросов в журнале на компьютере владельца. "
        "Никому не передаётся.</p>")),
    "/terms": ("Terms of service", (
        "<p>Access is private and read-only, for invited users only. The owner can "
        "revoke access at any time. The data is provided as is, for internal use "
        "of the shops; do not share it outside.</p>"
        "<p>Доступ закрытый, только для просмотра и только для приглашённых. "
        "Владелец может отключить его в любой момент.</p>")),
}


def _page_handler(title: str, body: str):
    from starlette.responses import HTMLResponse

    html = ("<!doctype html><html><head><meta charset=\"utf-8\">"
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
            f"<title>{title}</title></head>"
            "<body style=\"font-family:system-ui,sans-serif;max-width:40rem;margin:2rem auto;padding:0 1rem\">"
            f"<h1>{title}</h1>{body}</body></html>")

    async def handler(request):
        return HTMLResponse(html)

    return handler


def main() -> None:
    import uvicorn

    mcp, users = build_server()
    base_url = cfg("OWNER_MCP_BASE_URL").rstrip("/")
    host = base_url.split("://", 1)[1].split("/", 1)[0]
    port = int(cfg("OWNER_MCP_PORT", "8765"))
    ip_filter = cfg("OWNER_MCP_IP_FILTER", "on").lower() != "off"

    app = mcp.http_app(path="/mcp", allowed_hosts=[host])
    app = AnthropicOnlyMiddleware(app, enabled=ip_filter)

    log.info("owner_mcp start: %s/mcp, users=%d, ip_filter=%s, log=%s", base_url, len(users), ip_filter, LOG_DIR)
    audit(event="start", users=len(users), ip_filter=ip_filter)
    # Только 127.0.0.1: снаружи сервер доступен лишь через Tailscale Funnel.
    uvicorn.run(app, host="127.0.0.1", port=port, proxy_headers=False, server_header=False,
                log_level="warning", access_log=False, lifespan="on")


if __name__ == "__main__":
    main()
