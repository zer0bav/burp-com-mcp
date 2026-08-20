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

import json
import os
import sys
import anyio
from contextlib import asynccontextmanager
from pathlib import Path
from urllib.parse import urlparse, urlsplit, urlunsplit

import mcp.types as types
from mcp.server.lowlevel import Server
from mcp.server.lowlevel.server import NotificationOptions
from mcp.server.stdio import stdio_server
from mcp.client.sse import sse_client
from mcp.client.session import ClientSession

# --------------------------------------------------------------------------- #
# Yapilandirma
# --------------------------------------------------------------------------- #

BURP_MCP_URL = os.environ.get("BURP_MCP_URL", "http://127.0.0.1:9876/")
try:
    CONNECT_TIMEOUT = float(os.environ.get("BURP_MCP_CONNECT_TIMEOUT", "10"))
except ValueError:
    CONNECT_TIMEOUT = 10.0

# list_tools sirasinda opencode init'ini kilitlememek icin kisa bir ust sure.
# Burp acikken "/" ilk aday oldugu icin probe aninda basarili olur; yalnizca Burp
# kapaliyken bu sinir devreye girer ve hizlica onbellek/burp_status ile doneriz.
try:
    LIST_TOOLS_DEADLINE = float(os.environ.get("BURP_MCP_LIST_DEADLINE", "4"))
except ValueError:
    LIST_TOOLS_DEADLINE = 4.0

# Arka plan izleyicinin Burp'u ne siklikta yoklayacagi (sn).
try:
    WATCH_INTERVAL = float(os.environ.get("BURP_MCP_WATCH_INTERVAL", "5"))
except ValueError:
    WATCH_INTERVAL = 5.0

SERVER_NAME = "burp-mcp-bridge"

# Burp'un araclari en az bir kez basariyla alindiginda buraya diske yazilir; boylece
# Burp o an kapali olsa bile opencode'a tam arac seti sunabiliriz (kalici cache).
_CACHE_DIR = Path(
    os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache"))
) / "burp-mcp-bridge"
_TOOLS_CACHE_FILE = _CACHE_DIR / "tools.json"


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
#
# Path otomatik-fallback: Burp'un MCP SSE stream'i surumune gore kok "/" ya da
# "/sse" altinda durabilir. Yanlis yol yapilandirilsa bile kopru calismaya devam
# etsin diye aday yollari sirayla dener, ilk basarili olani onbellege alir.

# Ilk initialize'i basaran gercek URL burada onbelleklenir.
_WORKING_URL: str | None = None

# Arac listesi durumu (list_changed bildirimi + kalici cache icin).
_server_session = None          # aktif ServerSession (ilk istekte yakalanir)
_last_advertised_sig: tuple[str, ...] | None = None  # opencode'a en son sunulan arac imzasi
_cached_tools: list[types.Tool] = []  # son bilinen iyi Burp araclari (RAM kopyasi)


def _tool_sig(tools: list[types.Tool]) -> tuple[str, ...]:
    """Arac setinin degisip degismedigini anlamak icin kararli imza (adlar)."""
    return tuple(sorted(t.name for t in tools))


def _tool_to_dict(t: types.Tool) -> dict:
    return {
        "name": t.name,
        "description": t.description,
        "inputSchema": t.inputSchema,
    }


def _save_tools_cache(tools: list[types.Tool]) -> None:
    """Burp araclarini (burp_status haric) diske yaz. Hata olursa sessizce gec."""
    try:
        _CACHE_DIR.mkdir(parents=True, exist_ok=True)
        payload = [_tool_to_dict(t) for t in tools]
        tmp = _TOOLS_CACHE_FILE.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        tmp.replace(_TOOLS_CACHE_FILE)
    except Exception as exc:  # noqa: BLE001 - cache best-effort
        log(f"Arac cache yazilamadi: {exc}")


def _load_tools_cache() -> list[types.Tool]:
    """Diskteki Burp araclarini yukle. Yoksa/bozuksa bos liste dondur."""
    try:
        raw = json.loads(_TOOLS_CACHE_FILE.read_text(encoding="utf-8"))
    except Exception:
        return []
    tools: list[types.Tool] = []
    for d in raw or []:
        try:
            tools.append(
                types.Tool(
                    name=d["name"],
                    description=d.get("description"),
                    inputSchema=d.get("inputSchema") or {"type": "object"},
                )
            )
        except Exception:  # noqa: BLE001 - tek bozuk kayit tumunu dusurmesin
            continue
    return tools


def _candidate_urls(url: str) -> list[str]:
    """Yapilandirilan URL + kok "/" + "/sse" adaylari (tekrarlar elenir)."""
    parts = urlsplit(url)
    base = urlunsplit((parts.scheme, parts.netloc, "", "", ""))
    ordered = [url, base + "/", base + "/sse"]
    seen: set[str] = set()
    out: list[str] = []
    for u in ordered:
        if u and u not in seen:
            seen.add(u)
            out.append(u)
    return out


async def _try_init(url: str) -> bool:
    """Kisa probe: bu URL'de SSE handshake + initialize basariyla tamamlaniyor mu?"""
    try:
        async with sse_client(url, timeout=CONNECT_TIMEOUT) as (r, w):
            async with ClientSession(r, w) as s:
                with anyio.fail_after(CONNECT_TIMEOUT):
                    await s.initialize()
        return True
    except Exception:
        return False


async def _pick_url() -> str:
    """Calisan bir aday URL sec (onbellekli). Hicbiri olmazsa ilk adayi dondur."""
    global _WORKING_URL
    if _WORKING_URL:
        return _WORKING_URL
    candidates = _candidate_urls(BURP_MCP_URL)
    for cand in candidates:
        if await _try_init(cand):
            _WORKING_URL = cand
            if cand != BURP_MCP_URL:
                log(f"MCP endpoint otomatik secildi: {cand} (config: {BURP_MCP_URL})")
            return cand
    # Hicbiri calismadi: onbellegi bos birak; en makul adayi dondur ki gercek
    # acilis anlasilir bir baglanti hatasi uretsin.
    return candidates[0]


@asynccontextmanager
async def upstream_session():
    """
    Burp MCP SSE sunucusuna baglanip initialize edilmis bir ClientSession dondurur.
    Once calisan bir aday URL secilir (_pick_url), sonra gercek oturum acilir.
    sse_client + ClientSession ayni task icinde acilip kapandigi icin anyio
    cancel-scope kurallari ile sorun yasanmaz.
    """
    global _WORKING_URL
    url = await _pick_url()
    connected = False
    try:
        async with sse_client(
            url,
            timeout=CONNECT_TIMEOUT,
            sse_read_timeout=60 * 60,  # uzun suren arac cagrilari icin comert okuma suresi
        ) as (read_stream, write_stream):
            async with ClientSession(read_stream, write_stream) as session:
                with anyio.fail_after(CONNECT_TIMEOUT):
                    await session.initialize()
                connected = True
                yield session
    except Exception:
        # Yalnizca yield'den ONCE (baglanti/initialize) basarisiz olduysa onbellegi
        # sifirla ki bir sonraki cagri adaylari yeniden probe etsin (Burp yeniden
        # baslar / yol degisirse kendini iyilestirir). yield sonrasi (arac cagrisi)
        # hatalarinda onbellek korunur.
        if not connected:
            _WORKING_URL = None
        raise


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


def _capture_session() -> None:
    """Aktif ServerSession'i arka plan izleyicinin kullanmasi icin yakala."""
    global _server_session
    try:
        _server_session = server.request_context.session
    except Exception:  # noqa: BLE001 - istek disi cagrilirsa context olmayabilir
        pass


@server.list_tools()
async def handle_list_tools() -> list[types.Tool]:
    """Burp'un araclarini + yerlesik burp_status aracini dondurur.

    Dayaniklilik: Burp o an kapaliysa (veya opencode'dan sonra aciliyorsa) canli
    cekim basarisiz olur; bu durumda diske kayitli son iyi arac setini kullaniriz.
    Boylece opencode her zaman tam arac setini gorur, sadece burp_status'u degil.
    Cekim asla opencode init'ini uzun sure kilitlemesin diye kisa bir ust sure var.
    """
    global _cached_tools, _last_advertised_sig
    _capture_session()

    real: list[types.Tool] = []
    try:
        with anyio.fail_after(LIST_TOOLS_DEADLINE):
            async with upstream_session() as session:
                result = await session.list_tools()
                real = list(result.tools)
        if real:
            _cached_tools = real
            _save_tools_cache(real)
            log(f"Burp'ten {len(real)} arac alindi.")
    except Exception as exc:  # noqa: BLE001 - Burp kapali olabilir; cokmemeliyiz
        # Once RAM, sonra disk cache'e dus; hicbiri yoksa sadece burp_status kalir.
        if not real:
            real = _cached_tools or _load_tools_cache()
            if real:
                _cached_tools = real
                log(f"Burp'e ulasilamadi; cache'ten {len(real)} arac sunuluyor ({exc}).")
            else:
                log(f"Arac listesi alinamadi ve cache yok: {exc}")

    tools = list(real)
    tools.append(BURP_STATUS_TOOL)  # teshis araci her zaman mevcut olsun
    _last_advertised_sig = _tool_sig(tools)
    return tools


async def _run_status() -> list[types.ContentBlock]:
    host, port = _split_host_port(BURP_MCP_URL)
    lines: list[str] = [f"Burp MCP kopru durumu", f"  Endpoint : {BURP_MCP_URL}"]

    reachable = await _tcp_reachable(host, port, CONNECT_TIMEOUT)
    lines.append(f"  TCP {host}:{port} : {'ACIK' if reachable else 'KAPALI / erisilemiyor'}")

    cached = _cached_tools or _load_tools_cache()
    if cached:
        lines.append(f"  Onbellek      : {len(cached)} arac kayitli ({_TOOLS_CACHE_FILE})")

    if not reachable:
        lines.append("")
        lines.append("SONUC: Burp'e su an ulasilamiyor. Burp Suite'i acin ve MCP eklentisini")
        lines.append("etkinlestirin (MCP sekmesi -> Enabled).")
        if cached:
            lines.append("")
            lines.append("Not: Araclar onbellekten sunulmaya devam ediyor; Burp acilir acilmaz")
            lines.append("kopru otomatik olarak guncel listeyi opencode'a bildirir (yeniden")
            lines.append("baslatma gerekmez).")
        return [types.TextContent(type="text", text="\n".join(lines))]

    try:
        async with upstream_session() as session:
            result = await session.list_tools()
            names = [t.name for t in result.tools]
            lines.append(f"  MCP handshake : BASARILI")
            if _WORKING_URL and _WORKING_URL != BURP_MCP_URL:
                lines.append(f"  Secilen URL   : {_WORKING_URL}  (config'den otomatik duzeltildi)")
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
    _capture_session()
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

async def _readiness_watcher() -> None:
    """Burp hazir olunca opencode'a arac listesini yenilettirir.

    opencode arac listesini yalnizca baglanti aninda alir ve onbelleğe alir. Burp
    opencode'dan SONRA acilirsa (tipik senaryo), koprü ilk listede sadece burp_status
    sunmus olur. Bu izleyici Burp'u periyodik yoklar; arac imzasi opencode'a en son
    sunulandan farkli hale gelince tools/list_changed bildirimi gonderir, opencode da
    list_tools'u yeniden cagirir ve tam arac setini alir.
    """
    global _last_advertised_sig
    while True:
        # Tam Burp seti opencode'a zaten sunulduysa yalnizca nadir bir Burp-yeniden-
        # baslatmasini yakalamak icin daha seyrek yokla (Burp'te oturum birikmesini
        # onlemek icin). Henuz sadece burp_status sunuluyorsa hizli yokla.
        advertised_real = bool(_last_advertised_sig) and len(_last_advertised_sig) > 1
        await anyio.sleep(WATCH_INTERVAL * 6 if advertised_real else WATCH_INTERVAL)
        if _server_session is None:
            continue  # opencode henuz list_tools/call_tool cagirmadi; oturum yok
        try:
            with anyio.fail_after(CONNECT_TIMEOUT):
                async with upstream_session() as session:
                    result = await session.list_tools()
                    real = list(result.tools)
        except Exception:  # noqa: BLE001 - Burp hala kapali olabilir; sessizce bekle
            continue
        if not real:
            continue
        new_sig = _tool_sig(real + [BURP_STATUS_TOOL])
        if new_sig != _last_advertised_sig:
            # Tam seti simdiden diske/RAM'e al; opencode'un yeniden-listeleme cagrisi
            # bunu zaten kullanacak. _last_advertised_sig o cagrida guncellenir.
            _cached_tools[:] = real
            _save_tools_cache(real)
            try:
                await _server_session.send_tool_list_changed()
                log(f"Burp hazir; arac listesi yenilendi ({len(real)} arac) -> opencode bilgilendirildi.")
            except Exception as exc:  # noqa: BLE001
                log(f"list_changed bildirimi gonderilemedi: {exc}")


async def _amain() -> None:
    log(f"baslatiliyor -> Burp MCP endpoint: {BURP_MCP_URL}")
    init_opts = server.create_initialization_options(
        notification_options=NotificationOptions(tools_changed=True),
    )
    async with anyio.create_task_group() as tg:
        tg.start_soon(_readiness_watcher)
        async with stdio_server() as (read_stream, write_stream):
            await server.run(read_stream, write_stream, init_opts)
        # server.run bitti (opencode kapatti): izleyiciyi de durdur.
        tg.cancel_scope.cancel()


def main() -> None:
    try:
        anyio.run(_amain)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
