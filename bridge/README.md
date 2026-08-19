# burp-mcp-bridge

opencode ile Burp Suite (PortSwigger resmi MCP eklentisi) arasında **stdio ↔ SSE**
şeffaf köprü. opencode bu köprüyü `local` bir MCP sunucusu olarak `stdio` üzerinden
çalıştırır; köprü de Burp'ün `http://127.0.0.1:9876/sse` adresindeki MCP sunucusuna
`SSE` ile bağlanıp Burp'ün **tüm** araçlarını opencode'a birebir yansıtır.

Kurulum ve kullanım için üst dizindeki `install.sh` ve `README.md` dosyasına bakın.

## Ortam değişkenleri

- `BURP_MCP_URL` — Burp MCP SSE endpoint'i. Varsayılan: `http://127.0.0.1:9876/sse`
- `BURP_MCP_CONNECT_TIMEOUT` — bağlantı zaman aşımı (sn). Varsayılan: `10`
