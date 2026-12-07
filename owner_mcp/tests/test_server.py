"""Проверка owner_mcp без Google: на тестовой базе, вход подменён.

Запуск (тестовая база, НЕ рабочая):
  OWNER_RO_PASSWORD=... PGPORT=... python owner_mcp/tests/test_server.py
"""
import asyncio
import os
import sys
from pathlib import Path

os.environ.setdefault("OWNER_MCP_USERS", "owner@example.com:viewer,rep@example.com:reports")
os.environ.setdefault("OWNER_MCP_BASE_URL", "https://test.example.ts.net")
os.environ.setdefault("OWNER_MCP_GOOGLE_CLIENT_ID", "test.apps.googleusercontent.com")
os.environ.setdefault("OWNER_MCP_GOOGLE_CLIENT_SECRET", "test-secret")
os.environ.setdefault("OWNER_MCP_JWT_KEY", "test-jwt-key-0123456789abcdef")
os.environ.setdefault("OWNER_MCP_LOG_DIR", str(Path(os.environ.get("TMPDIR", "/tmp")) / "owner_mcp_test_logs"))
os.environ["SETTLEMENTS_ENV"] = "/nonexistent/.env"

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import server  # noqa: E402
from fastmcp import Client  # noqa: E402
from fastmcp.exceptions import ToolError  # noqa: E402

failures = 0


def check(name, cond, detail=""):
    global failures
    print(("OK   " if cond else "FAIL ") + name + (f" — {detail}" if detail and not cond else ""))
    if not cond:
        failures += 1


async def call(client, tool, **args):
    try:
        r = await client.call_tool(tool, args)
        return r.data if r.data is not None else r.structured_content, None
    except ToolError as e:
        return None, str(e)
    except Exception as e:  # noqa: BLE001
        return None, f"{type(e).__name__}: {e}"


async def main():
    mcp, users = server.build_server()
    role_holder = {"email": "owner@example.com"}
    server.current_user = lambda u: (role_holder["email"], u[role_holder["email"]])

    async with Client(mcp) as c:
        tools = {t.name for t in await c.list_tools()}
        check("tools list", tools == {"describe_database", "sql_query", "debts", "to_pay", "supplier_reconciliation"}, str(tools))

        d, err = await call(c, "describe_database")
        check("describe_database", err is None and len(d["objects"]) >= 10, err or "")

        d, err = await call(c, "debts")
        check("debts", err is None and d["row_count"] >= 1 and "debt" in d["columns"], err or "")

        d, err = await call(c, "sql_query", sql="SELECT count(*) AS n, sum(total_signed) AS s FROM v_invoices")
        check("sql_query select", err is None and d["rows"][0][0] >= 1, err or "")

        d, err = await call(c, "sql_query", sql="-- comment\nWITH x AS (SELECT 1) SELECT * FROM x")
        check("sql_query with+comment", err is None, err or "")

        for bad in ["UPDATE settings SET value = value",
                    "DELETE FROM invoices",
                    "INSERT INTO payments(supplier_id) VALUES (1)",
                    "DROP TABLE invoices",
                    "SELECT 1; DELETE FROM invoices",
                    "WITH d AS (DELETE FROM invoices RETURNING *) SELECT * FROM d",
                    "SELECT set_config('default_transaction_read_only','off',false); ",
                    "/* x */ update rules set body = body"]:
            d, err = await call(c, "sql_query", sql=bad)
            if bad.startswith("SELECT set_config"):
                continue  # безвредно, проверяем ниже, что запись всё равно нельзя
            check(f"blocked: {bad[:45]}", err is not None, "write was not refused")

        d, err = await call(c, "sql_query", sql="SELECT * FROM generate_series(1, 2000)")
        check("row limit 500", err is None and d["row_count"] == 500 and d["truncated"], err or "")

        d, err = await call(c, "to_pay")
        check("to_pay", err is None and "total" in d and "invoices" in d, err or "")

        d, err = await call(c, "supplier_reconciliation", supplier="Тест", date_from="2026-01-01", date_to="2026-12-31")
        check("supplier_reconciliation", err is None and "reconciliation" in d, err or str(d))

        d, err = await call(c, "supplier_reconciliation", supplier="Тест", date_from="xx", date_to="2026-12-31")
        check("bad date refused", err is not None)

        role_holder["email"] = "rep@example.com"
        d, err = await call(c, "sql_query", sql="SELECT 1")
        check("reports role: sql_query denied", err is not None)
        d, err = await call(c, "debts")
        check("reports role: debts allowed", err is None, err or "")

    # Белый список в load_access_token (подменяем проверку Google)
    from fastmcp.server.auth.auth import AccessToken
    from fastmcp.server.auth.oauth_proxy.proxy import OAuthProxy
    prov = mcp.auth
    for claims, ok in [({"email": "OWNER@example.com", "email_verified": True}, True),
                       ({"email": "stranger@gmail.com", "email_verified": True}, False),
                       ({"email": "owner@example.com", "email_verified": False}, False),
                       ({}, False)]:
        async def fake(self, token, _c=claims):
            return AccessToken(token=token, client_id="c", scopes=[], claims=_c)
        orig = OAuthProxy.load_access_token
        OAuthProxy.load_access_token = fake
        try:
            got = await prov.verify_token("t")
        finally:
            OAuthProxy.load_access_token = orig
        check(f"allowlist {claims.get('email')} verified={claims.get('email_verified')}", (got is not None) == ok)

    # Фильтр адресов
    sent = []

    async def app(scope, receive, send):
        sent.append("app")

    async def fake_send(msg):
        sent.append(msg.get("status"))

    mw = server.AnthropicOnlyMiddleware(app, enabled=True)
    for xff, path, expect_pass in [
        ("160.79.104.10", "/mcp", True),
        ("153.61.208.5", "/mcp/", True),
        ("1.2.3.4", "/mcp", False),
        ("160.79.104.10, 1.2.3.4", "/mcp", False),   # подделка: настоящий адрес последний
        ("1.2.3.4, 160.79.105.1", "/mcp", True),
        (None, "/mcp", False),
        ("1.2.3.4", "/authorize", True),
        ("1.2.3.4", "/mcpx", True),
    ]:
        sent.clear()
        headers = [(b"x-forwarded-for", xff.encode())] if xff else []
        await mw({"type": "http", "path": path, "headers": headers}, None, fake_send)
        check(f"ip filter {path} {xff}", (sent == ["app"]) == expect_pass, str(sent))


asyncio.run(main())
print("FAILED:", failures) if failures else print("ALL OK")
sys.exit(1 if failures else 0)
