# burp-mcp-bridge

opencode ile Burp Suite (PortSwigger resmi MCP eklentisi) arasında **stdio ↔ SSE**
şeffaf köprü. opencode bu köprüyü `local` bir MCP sunucusu olarak `stdio` üzerinden
çalıştırır; köprü de Burp'ün `http://127.0.0.1:9876/` adresindeki MCP sunucusuna
`SSE` ile bağlanıp Burp'ün **tüm** araçlarını opencode'a birebir yansıtır.

Kurulum ve kullanım için üst dizindeki `install.sh` ve `README.md` dosyasına bakın.

## Dayanıklılık (başlatma sırası önemli değil)

opencode bir MCP sunucusunun araç listesini **yalnızca bağlantı anında bir kez** alıp
önbelleğe alır. Burp opencode'dan sonra açılırsa, ilk listede sadece `burp_status` görünür
ve normalde bir daha yenilenmez. Köprü bunu iki mekanizmayla çözer:

1. **`tools/list_changed` bildirimi** — arka planda Burp'ü periyodik yoklar; hazır olur olmaz
   araçları alır ve opencode'a listeyi yenilettiren bir bildirim gönderir.
2. **Disk önbelleği** — Burp'ün araçları bir kez başarıyla alınınca
   `~/.cache/burp-mcp-bridge/tools.json` dosyasına yazılır; Burp o an kapalı olsa da köprü
   opencode'a tam araç setini sunmaya devam eder (çağrılar Burp açılınca çalışır).

## Ortam değişkenleri

- `BURP_MCP_URL` — Burp MCP SSE endpoint'i. Varsayılan: `http://127.0.0.1:9876/`
- `BURP_MCP_CONNECT_TIMEOUT` — bağlantı zaman aşımı (sn). Varsayılan: `10`
- `BURP_MCP_WATCH_INTERVAL` — Burp hazır mı diye arka plan yoklama aralığı (sn). Varsayılan: `5`
- `BURP_MCP_LIST_DEADLINE` — ilk araç listesi çekiminde üst süre (sn). Varsayılan: `4`
