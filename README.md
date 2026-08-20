# Burp MCP Bridge (opencode için)

Burp Suite Community'yi **opencode** ile konuşturan, **tek script** ile kurulan bir MCP
köprüsü. macOS ve Linux'ta çalışır.

```
opencode  ──stdio──►  burp-mcp-bridge (Python)  ──SSE──►  Burp MCP eklentisi  ──►  Burp Community
 (local MCP)          (bu repo)                  :9876     (PortSwigger, resmi)
```

- **Burp tarafı:** PortSwigger'ın resmi MCP eklentisi (script otomatik derler ve Burp'e
  otomatik yükler). `http://127.0.0.1:9876` üzerinde SSE sunar.
- **Köprü:** Python ile yazılmış **şeffaf proxy**. opencode'a stdio MCP sunucusu sunar,
  Burp'ün **tüm** araçlarını (proxy geçmişi, gönderim/repeater, site haritası, scope,
  decoder, intruder vb.) opencode'a birebir yansıtır. Yeni Burp araçları kod değişmeden
  otomatik görünür.

## Kurulum (tek komut)

```bash
bash install.sh
```

Script şunları otomatik yapar:

1. OS / paket yöneticisini tespit eder (brew · apt · dnf · pacman · zypper)
2. Ön koşulları kurar (git, curl, unzip)
3. **JDK 17+** kurar (eklentiyi derlemek için)
4. **uv** kurar (Python + uvx)
5. Resmi Burp MCP eklentisini klonlar ve jar'ını derler
6. Python köprüsünü (`burp-mcp-bridge`) global komut olarak kurar
7. `~/.config/opencode/opencode.json` içine `burp` MCP sunucusunu ekler (mevcut ayarları
   bozmadan; okunamayan config'i `.bak` olarak yedekler)
8. Burp'e eklentiyi **otomatik yükleyen** kullanıcı config'ini yazar (best-effort)

Kurulumdan sonra tek doğal adım kalır: **Burp'ü bir kez açmak** (proxy'nin çalışması için
Burp zaten açık olmalı).

## Kullanım

> **macOS için ÖNEMLİ:** Burp'ü normal ikonuyla açarsan eklenti **görünmez** — çünkü
> macOS'taki Burp `.app`, `~/.BurpSuite` altındaki default config'i otomatik okumaz.
> Bu yüzden Burp'ü **launcher ile** aç (kurulum bunu üretir):
> ```bash
> ~/.burp-mcp-bridge/start-burp.sh
> ```
> Launcher, Burp'ü PortSwigger'ın dokümante ettiği `--user-config-file` bayrağıyla başlatır
> ve eklentiyi garantili olarak yükler. (Linux'ta normal açılış da çalışır ama launcher
> her iki platformda da güvenlidir.)

1. Burp'ü `~/.burp-mcp-bridge/start-burp.sh` ile aç. "MCP Server" eklentisi otomatik yüklenir.
   MCP sekmesinde **Enabled** işaretli değilse işaretle (ilk seferde tek tık gerekebilir).
2. Bağlantıyı doğrula:
   ```bash
   curl -N http://127.0.0.1:9876/    # SSE olay akışı gelmeli
   ```
3. opencode'u başlat. Burp araçları hazır. İlk kontrol için `burp_status` aracını çağır.

> **Başlatma sırası önemli değil.** Burp'ü opencode'dan **sonra** açsan bile köprü Burp'ü
> arka planda yoklar; hazır olur olmaz araçları alıp opencode'a `tools/list_changed`
> bildirimi gönderir ve tam araç listesi otomatik görünür (yeniden başlatma gerekmez).
> Ayrıca köprü Burp'ün araçlarını bir kez gördükten sonra `~/.cache/burp-mcp-bridge/tools.json`
> içine yazar; böylece Burp o an kapalı olsa bile opencode araçları önbellekten görür
> (çağrılar Burp açılınca çalışır).

## Yapılandırma

opencode `~/.config/opencode/opencode.json`:

```json
{
  "mcp": {
    "burp": {
      "type": "local",
      "command": ["burp-mcp-bridge"],
      "enabled": true,
      "environment": { "BURP_MCP_URL": "http://127.0.0.1:9876/" }
    }
  }
}
```

Köprü ortam değişkenleri:

| Değişken | Varsayılan | Açıklama |
|---|---|---|
| `BURP_MCP_URL` | `http://127.0.0.1:9876/` | Burp MCP SSE endpoint'i (Burp'te portu değiştirdiysen güncelle) |
| `BURP_MCP_CONNECT_TIMEOUT` | `10` | Bağlantı zaman aşımı (sn) |
| `BURP_MCP_WATCH_INTERVAL` | `5` | Burp hazır mı diye arka plan yoklama aralığı (sn) |
| `BURP_MCP_LIST_DEADLINE` | `4` | İlk araç listesi çekiminde üst süre (opencode init'ini kilitlememek için, sn) |

## Sorun giderme

- **opencode'da sadece `burp_status` görünüyor, diğer araçlar (repeater vb.) yok** → En sık
  neden: opencode Burp'ten **önce** başlamış ve araç listesini o an (Burp kapalıyken) önbelleğe
  almış. Bu köprü bunu kendiliğinden düzeltir: Burp'ü aç, birkaç saniye bekle — köprü
  `tools/list_changed` gönderip listeyi yeniler. Gelmezse opencode'da burp MCP'yi reconnect et
  (veya opencode'u yeniden başlat).
- **opencode'da Burp araçları görünmüyor** → Burp açık mı? MCP sekmesi → Enabled mı?
  `burp-mcp-bridge` aracı `burp_status`'u çağır; TCP, handshake ve önbellek durumunu söyler.
- **`curl -N .../  (kök)` bağlanmıyor** → Burp kapalı ya da MCP sunucusu enable değil.
- **`burp-mcp-bridge` komut bulunamıyor** → `~/.local/bin` PATH'te olmalı. Yeni terminal aç
  veya `export PATH="$HOME/.local/bin:$PATH"`.
- **Eklenti Burp'te görünmüyor (özellikle macOS)** → Burp'ü ikonla değil launcher ile aç:
  `~/.burp-mcp-bridge/start-burp.sh`. Yine olmazsa elle yükle: Burp → Extensions → Add →
  Java → `~/.burp-mcp-bridge/burp-mcp-all.jar` (bu yöntem %100 çalışır).
- **`open --args` Burp'e ulaşmıyor** → Nadiren install4j argümanı geçmez; o durumda yukarıdaki
  elle yükleme yöntemini kullan.
- **Port çakışması** → Burp MCP sekmesinden portu değiştir, ardından opencode config'inde
  `BURP_MCP_URL`'i eşitle.

## Dizin yapısı

```
burpmcp/
├── install.sh              # tek kurulum scripti (macOS + Linux)
├── bridge/                 # Python MCP köprüsü (uv paketi)
│   └── src/burp_mcp_bridge/server.py
├── assets/
│   ├── opencode.mcp.json   # opencode config şablonu
│   └── burp-user-config.json
└── README.md
```

Kurulum çıktıları `~/.burp-mcp-bridge/` altına yazılır (jar + kaynak).
