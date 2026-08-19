"""
burp-mcp-bridge
===============

opencode (stdio MCP istemcisi)  <->  bu kopru  <->  Burp Suite MCP eklentisi (SSE, :9876)

Kopru "seffaf proxy" olarak calisir:
  * opencode'a stdio uzerinden bir MCP *sunucusu* sunar,
  * her istekte Burp'un SSE MCP *sunucusuna* baglanir,
  * Burp'un ARAC listesini ve arac cagrilarini opencode'a birebir yansitir.

Tasarim notlari
---------------
* Her cagri icin Burp'e YENIDEN baglaniyoruz (localhost'ta ucuz). Bu, uzun omurlu
  bir SSE oturumunu farkli asyncio task'lari arasinda tasimaktan dogan
  "cancel scope in a different task" hatalarini tamamen ortadan kaldirir ve
  Burp kapanip acildiginda otomatik yeniden baglanmayi bedava getirir.
* Burp erisilemez olsa bile kopru COKMEZ: her zaman bir `burp_status` teshis araci
  sunar ve gercek cagrilarda anlasilir bir hata dondurur.
* stdout yalnizca MCP protokolune ait; tum loglar stderr'e gider.
"""

from __future__ import annotations

import os
import sys
import anyio
from contextlib import asynccontextmanager
from urllib.parse import urlparse

import mcp.types as types
from mcp.server.lowlevel import Server
from mcp.server.stdio import stdio_server
from mcp.client.sse import sse_client
from mcp.client.session import ClientSession

# --------------------------------------------------------------------------- #
# Yapilandirma
# --------------------------------------------------------------------------- #

BURP_MCP_URL = os.environ.get("BURP_MCP_URL", "http://127.0.0.1:9876/sse")
try:
    CONNECT_TIMEOUT = float(os.environ.get("BURP_MCP_CONNECT_TIMEOUT", "10"))
except ValueError:
    CONNECT_TIMEOUT = 10.0

SERVER_NAME = "burp-mcp-bridge"


def log(msg: str) -> None:
    """stderr'e log (stdout MCP protokolune ayrilmistir)."""
    print(f"[{SERVER_NAME}] {msg}", file=sys.stderr, flush=True)


# --------------------------------------------------------------------------- #
# Yerlesik teshis araci
# --------------------------------------------------------------------------- #

BURP_STATUS_TOOL = types.Tool(
    name="burp_status",
    description=(
        "Burp MCP kopru saglik kontrolu. Burp calisiyor mu, MCP eklentisi "
        f"{BURP_MCP_URL} adresinde dinliyor mu ve kac arac sunuyor gosterir. "
        "Burp araclari gorunmuyorsa once bunu calistirin."
    ),
    inputSchema={"type": "object", "properties": {}, "additionalProperties": False},
)


def _split_host_port(url: str) -> tuple[str, int]:
    parsed = urlparse(url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    return host, port


async def _tcp_reachable(host: str, port: int, timeout: float) -> bool:
    try:
        with anyio.fail_after(timeout):
            stream = await anyio.connect_tcp(host, port)
            await stream.aclose()
        return True
    except Exception:
        return False


# --------------------------------------------------------------------------- #
# Yukari akis (Burp SSE) oturumu — her cagri icin taze acilir
# --------------------------------------------------------------------------- #

@asynccontextmanager
async def upstream_session():
    """
    Burp MCP SSE sunucusuna baglanip initialize edilmis bir ClientSession dondurur.
    sse_client + ClientSession ayni task icinde acilip kapandigi icin anyio
    cancel-scope kurallari ile sorun yasanmaz.
    """
    async with sse_client(
        BURP_MCP_URL,
        timeout=CONNECT_TIMEOUT,
        sse_read_timeout=60 * 60,  # uzun suren arac cagrilari icin comert okuma suresi
    ) as (read_stream, write_stream):
        async with ClientSession(read_stream, write_stream) as session:
            with anyio.fail_after(CONNECT_TIMEOUT):
                await session.initialize()
            yield session


def _connect_hint(exc: Exception) -> str:
    return (
        f"Burp MCP sunucusuna baglanilamadi ({BURP_MCP_URL}).\n"
        f"Kontrol listesi:\n"
        f"  1) Burp Suite acik mi?\n"
        f"  2) Burp'te MCP sekmesinde 'Enabled' isaretli mi?\n"
        f"  3) MCP sunucusu {_split_host_port(BURP_MCP_URL)[0]}:"
        f"{_split_host_port(BURP_MCP_URL)[1]} adresinde mi dinliyor?\n"
        f"Hata detayi: {type(exc).__name__}: {exc}"
    )


# --------------------------------------------------------------------------- #
# MCP sunucusu (opencode'a bakan taraf)
# --------------------------------------------------------------------------- #

server = Server(SERVER_NAME)


@server.list_tools()
async def handle_list_tools() -> list[types.Tool]:
    """Burp'un araclarini + yerlesik burp_status aracini dondurur."""
    tools: list[types.Tool] = []
    try:
        async with upstream_session() as session:
            result = await session.list_tools()
            tools = list(result.tools)
            log(f"Burp'ten {len(tools)} arac alindi.")
    except Exception as exc:  # noqa: BLE001 - Burp kapali olabilir; cokmemeliyiz
        log(f"Arac listesi alinamadi: {exc}")
    # Teshis araci her zaman mevcut olsun.
    tools.append(BURP_STATUS_TOOL)
    return tools


async def _run_status() -> list[types.ContentBlock]:
    host, port = _split_host_port(BURP_MCP_URL)
    lines: list[str] = [f"Burp MCP kopru durumu", f"  Endpoint : {BURP_MCP_URL}"]

    reachable = await _tcp_reachable(host, port, CONNECT_TIMEOUT)
    lines.append(f"  TCP {host}:{port} : {'ACIK' if reachable else 'KAPALI / erisilemiyor'}")

    if not reachable:
        lines.append("")
        lines.append("SONUC: Burp'e ulasilamiyor. Burp Suite'i acin ve MCP eklentisini")
        lines.append("etkinlestirin (MCP sekmesi -> Enabled).")
        return [types.TextContent(type="text", text="\n".join(lines))]

    try:
        async with upstream_session() as session:
            result = await session.list_tools()
            names = [t.name for t in result.tools]
            lines.append(f"  MCP handshake : BASARILI")
            lines.append(f"  Arac sayisi   : {len(names)}")
            if names:
                preview = ", ".join(names[:12])
                if len(names) > 12:
                    preview += ", ..."
                lines.append(f"  Araclar       : {preview}")
            lines.append("")
            lines.append("SONUC: Her sey yolunda. Burp araclari opencode'da kullanilabilir.")
    except Exception as exc:  # noqa: BLE001
        lines.append("  MCP handshake : BASARISIZ")
        lines.append("")
        lines.append(_connect_hint(exc))

    return [types.TextContent(type="text", text="\n".join(lines))]


@server.call_tool()
async def handle_call_tool(name: str, arguments: dict | None) -> list[types.ContentBlock]:
    """burp_status yerel calistirilir; digerleri Burp'e forward edilir."""
    if name == "burp_status":
        return await _run_status()

    try:
        async with upstream_session() as session:
            result = await session.call_tool(name, arguments or {})
    except Exception as exc:  # noqa: BLE001
        # opencode'un isError gormesi icin raise ediyoruz.
        raise RuntimeError(_connect_hint(exc)) from exc

    if getattr(result, "isError", False):
        text = _first_text(result.content) or f"Burp araci '{name}' hata dondurdu."
        raise RuntimeError(text)

    return list(result.content)


def _first_text(content) -> str | None:
    for block in content or []:
        text = getattr(block, "text", None)
        if text:
            return text
    return None


# --------------------------------------------------------------------------- #
# Calistirma
# --------------------------------------------------------------------------- #

async def _amain() -> None:
    log(f"baslatiliyor -> Burp MCP endpoint: {BURP_MCP_URL}")
    async with stdio_server() as (read_stream, write_stream):
        await server.run(
            read_stream,
            write_stream,
            server.create_initialization_options(),
        )


def main() -> None:
    try:
        anyio.run(_amain)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
