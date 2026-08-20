#!/usr/bin/env bash
#
# Burp MCP Bridge — tek komut kurulum (macOS + Linux)
# ===================================================
# Bu script su adimlari otomatik yapar:
#   1) OS / paket yoneticisi tespiti
#   2) Onkosullar (git, curl, unzip)
#   3) JDK 17+ (Burp MCP eklentisini derlemek icin)
#   4) uv (Python + uvx)
#   5) PortSwigger resmi Burp MCP eklentisini klonlayip jar'i derler
#   6) Python koprusunu (burp-mcp-bridge) kurar
#   7) opencode.json'a 'burp' MCP sunucusunu ekler (mevcut ayarlari bozmadan)
#   8) Burp'e eklentiyi otomatik yukleyen kullanici config'ini yazar (best-effort)
#
# Kullanim:  bash install.sh
#
set -euo pipefail

# --------------------------------------------------------------------------- #
# Yardimcilar
# --------------------------------------------------------------------------- #
if [ -t 1 ]; then
  C_RESET="$(printf '\033[0m')"; C_B="$(printf '\033[1m')"
  C_GREEN="$(printf '\033[32m')"; C_YELLOW="$(printf '\033[33m')"
  C_RED="$(printf '\033[31m')"; C_CYAN="$(printf '\033[36m')"
else
  C_RESET=""; C_B=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_CYAN=""
fi

info()  { printf '%s==>%s %s\n' "$C_CYAN$C_B" "$C_RESET" "$*"; }
ok()    { printf '%s  ok%s  %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '%s  !!%s  %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err()   { printf '%s  xx%s  %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
have()  { command -v "$1" >/dev/null 2>&1; }

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
INSTALL_DIR="${BURP_MCP_HOME:-$HOME/.burp-mcp-bridge}"
SRC_DIR="$INSTALL_DIR/mcp-server-src"
JAR_DEST="$INSTALL_DIR/burp-mcp-all.jar"
BRIDGE_SRC="$SCRIPT_DIR/bridge"
BURP_MCP_URL_DEFAULT="http://127.0.0.1:9876/"

OPENCODE_CONFIG="$HOME/.config/opencode/opencode.json"
BURP_USER_CONFIG="$HOME/.BurpSuite/UserConfigCommunity.json"
# Garantili yol: Burp'u --user-config-file ile baslatan bagimsiz config + launcher.
BURP_STANDALONE_CFG="$INSTALL_DIR/burp-user-config.json"
BURP_LAUNCHER="$INSTALL_DIR/start-burp.sh"

mkdir -p "$INSTALL_DIR"

# Python komutu: sistemdeki python3 varsa onu, yoksa uv'un python'unu kullan.
py() {
  if have python3; then
    python3 "$@"
  else
    uv run --no-project python "$@"
  fi
}

# --------------------------------------------------------------------------- #
# 1) OS / paket yoneticisi
# --------------------------------------------------------------------------- #
OS="$(uname -s)"
PM=""
case "$OS" in
  Darwin) OS_NAME="macOS" ;;
  Linux)  OS_NAME="Linux" ;;
  *) err "Desteklenmeyen isletim sistemi: $OS (yalniz macOS ve Linux)"; exit 1 ;;
esac

detect_pm() {
  if have brew; then PM="brew"; return; fi
  if [ "$OS" = "Linux" ]; then
    if have apt-get; then PM="apt"; return; fi
    if have dnf;     then PM="dnf"; return; fi
    if have pacman;  then PM="pacman"; return; fi
    if have zypper;  then PM="zypper"; return; fi
  fi
  PM=""
}
detect_pm

SUDO=""
if [ "$(id -u)" -ne 0 ] && have sudo; then SUDO="sudo"; fi

info "Sistem: $OS_NAME | paket yoneticisi: ${PM:-yok} | kurulum dizini: $INSTALL_DIR"

# pkg_install <brew> <apt> <dnf> <pacman> <zypper>
pkg_install() {
  local b="$1" a="$2" d="$3" p="$4" z="$5"
  case "$PM" in
    brew)   brew install "$b" ;;
    apt)    $SUDO apt-get update -y && $SUDO apt-get install -y $a ;;
    dnf)    $SUDO dnf install -y $d ;;
    pacman) $SUDO pacman -Sy --needed --noconfirm $p ;;
    zypper) $SUDO zypper install -y $z ;;
    *)      return 1 ;;
  esac
}

# --------------------------------------------------------------------------- #
# 2) Onkosullar: git, curl, unzip
# --------------------------------------------------------------------------- #
info "Onkosullar kontrol ediliyor (git, curl, unzip)..."
for tool in git curl unzip; do
  if have "$tool"; then
    ok "$tool mevcut"
  else
    warn "$tool eksik, kuruluyor..."
    pkg_install "$tool" "$tool" "$tool" "$tool" "$tool" \
      || { err "$tool kurulamadi. Elle kurup tekrar deneyin."; exit 1; }
    ok "$tool kuruldu"
  fi
done

# --------------------------------------------------------------------------- #
# 3) JDK 17+ (Burp eklentisini derlemek icin)
# --------------------------------------------------------------------------- #
# JDK 17+ gerekli (Burp MCP eklentisi bununla derleniyor). Sadece javac varligina
# degil, SURUMUNE de bakariz; JDK <17 ise gradle derlemesi kriptik hata verir.
jdk_major() {
  have javac || return 1
  # ornek ciktilar: "javac 17.0.10" / "javac 21.0.12" / "javac 1.8.0_392"
  local v
  v="$(javac -version 2>&1 | awk '{print $2}')"
  case "$v" in
    1.*) echo "${v#1.}" | cut -d. -f1 ;;   # eski surum semasi: 1.8 -> 8
    *)   echo "$v" | cut -d. -f1 ;;         # yeni sema: 17.x -> 17
  esac
}

have_jdk() {
  local m
  m="$(jdk_major)" || return 1
  [ -n "$m" ] && [ "$m" -ge 17 ] 2>/dev/null
}

info "Java (JDK 17+) kontrol ediliyor..."
if have_jdk; then
  ok "JDK mevcut ($(javac -version 2>&1))"
else
  if have javac; then
    warn "Mevcut JDK cok eski (sürüm $(jdk_major); 17+ gerekli), JDK 17 kuruluyor..."
  else
    warn "JDK bulunamadi, kuruluyor..."
  fi
  case "$PM" in
    brew)   brew install --cask temurin || brew install openjdk@17 ;;
    apt)    $SUDO apt-get update -y && $SUDO apt-get install -y openjdk-17-jdk ;;
    dnf)    $SUDO dnf install -y java-17-openjdk-devel ;;
    pacman) $SUDO pacman -Sy --needed --noconfirm jdk17-openjdk || $SUDO pacman -Sy --needed --noconfirm jdk-openjdk ;;
    zypper) $SUDO zypper install -y java-17-openjdk-devel ;;
    *)      err "Paket yoneticisi bulunamadi; JDK'yi elle kurun (https://adoptium.net)"; exit 1 ;;
  esac
  # macOS openjdk@17 kegonly olabilir -> PATH'e ekle
  if [ "$PM" = "brew" ] && ! have_jdk; then
    for p in /opt/homebrew/opt/openjdk@17/bin /usr/local/opt/openjdk@17/bin \
             /opt/homebrew/opt/temurin/bin /usr/local/opt/temurin/bin; do
      [ -d "$p" ] && export PATH="$p:$PATH"
    done
  fi
  # Linux: eski bir javac PATH'te yeni kurulani golgeliyor olabilir; 17+ bir javac
  # bul, iceren bin'i PATH'in basina al (JAVA_HOME'u da ayarla).
  if [ "$OS" = "Linux" ] && ! have_jdk; then
    for base in /usr/lib/jvm /usr/java /opt/java; do
      [ -d "$base" ] || continue
      while IFS= read -r jc; do
        [ -x "$jc" ] || continue
        maj="$("$jc" -version 2>&1 | awk '{print $2}' | cut -d. -f1)"
        if [ -n "$maj" ] && [ "$maj" -ge 17 ] 2>/dev/null; then
          export JAVA_HOME="$(dirname "$(dirname "$jc")")"
          export PATH="$(dirname "$jc"):$PATH"
          break 2
        fi
      done <<EOF
$(find "$base" -maxdepth 3 -name javac -type f 2>/dev/null)
EOF
    done
  fi
  have_jdk && ok "JDK hazir ($(javac -version 2>&1))" || {
    err "JDK 17+ kurulamadi/bulunamadi. Elle kurun (https://adoptium.net) ve tekrar deneyin."
    exit 1
  }
fi

# --------------------------------------------------------------------------- #
# 4) uv (Python + uvx)
# --------------------------------------------------------------------------- #
export PATH="$HOME/.local/bin:$PATH"
info "uv (Python paket/arac yoneticisi) kontrol ediliyor..."
if have uv; then
  ok "uv mevcut ($(uv --version))"
else
  warn "uv bulunamadi, kuruluyor..."
  curl -LsSf https://astral.sh/uv/install.sh | sh
  export PATH="$HOME/.local/bin:$PATH"
  have uv && ok "uv kuruldu ($(uv --version))" || { err "uv kurulamadi."; exit 1; }
fi

# --------------------------------------------------------------------------- #
# 5) Burp MCP eklenti jar'i (PortSwigger/mcp-server)
# --------------------------------------------------------------------------- #
info "Burp MCP eklentisi (PortSwigger/mcp-server) hazirlaniyor..."
if [ -d "$SRC_DIR/.git" ]; then
  ok "Kaynak mevcut, guncelleniyor..."
  git -C "$SRC_DIR" pull --ff-only || warn "git pull basarisiz, mevcut kaynakla devam."
else
  git clone --depth 1 https://github.com/PortSwigger/mcp-server "$SRC_DIR"
fi

info "Jar derleniyor (./gradlew embedProxyJar) — ilk sefer birkac dakika surebilir..."
chmod +x "$SRC_DIR/gradlew" 2>/dev/null || true
( cd "$SRC_DIR" && ./gradlew --no-daemon --console=plain embedProxyJar )

BUILT_JAR="$(ls -1 "$SRC_DIR"/build/libs/*all*.jar 2>/dev/null | head -n1 || true)"
if [ -z "$BUILT_JAR" ]; then
  err "Derlenen jar bulunamadi ($SRC_DIR/build/libs/). Derleme ciktilarini kontrol edin."
  exit 1
fi
cp -f "$BUILT_JAR" "$JAR_DEST"
ok "Eklenti jar'i hazir: $JAR_DEST"

# --------------------------------------------------------------------------- #
# 6) Python koprusu (burp-mcp-bridge)
# --------------------------------------------------------------------------- #
info "Python koprusu kuruluyor (uv tool install)..."
uv tool install --force "$BRIDGE_SRC"
uv tool update-shell >/dev/null 2>&1 || true
export PATH="$HOME/.local/bin:$PATH"
if have burp-mcp-bridge; then
  ok "burp-mcp-bridge kuruldu -> $(command -v burp-mcp-bridge)"
  BRIDGE_CMD="$(command -v burp-mcp-bridge)"
else
  warn "burp-mcp-bridge PATH'te gorunmuyor; opencode config'inde tam yol kullanilacak."
  BRIDGE_CMD="$HOME/.local/bin/burp-mcp-bridge"
fi

# --------------------------------------------------------------------------- #
# 7) opencode config (mevcut ayarlari bozmadan burp MCP ekle)
# --------------------------------------------------------------------------- #
info "opencode yapilandirmasi guncelleniyor: $OPENCODE_CONFIG"
mkdir -p "$(dirname "$OPENCODE_CONFIG")"
BRIDGE_CMD="$BRIDGE_CMD" BURP_URL="$BURP_MCP_URL_DEFAULT" CFG="$OPENCODE_CONFIG" py - <<'PY'
import json, os
cfg  = os.environ["CFG"]
cmd  = os.environ["BRIDGE_CMD"]
url  = os.environ["BURP_URL"]

data = {}
if os.path.exists(cfg):
    try:
        with open(cfg, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        # Bozuk/JSONC ise ustune yazmayalim; yedekle.
        bak = cfg + ".bak"
        os.replace(cfg, bak)
        print(f"    (uyari) mevcut config okunamadi, yedeklendi: {bak}")
        data = {}

if not isinstance(data, dict):
    data = {}
data.setdefault("$schema", "https://opencode.ai/config.json")
mcp = data.setdefault("mcp", {})
mcp["burp"] = {
    "type": "local",
    "command": [cmd],
    "enabled": True,
    "environment": {"BURP_MCP_URL": url},
}
with open(cfg, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print("    opencode.json icine mcp.burp eklendi.")
PY
ok "opencode ayari yazildi."

# --------------------------------------------------------------------------- #
# 8) Burp otomatik-yukleme config'i (best-effort)
# --------------------------------------------------------------------------- #
info "Burp otomatik-yukleme ayari yaziliyor (best-effort): $BURP_USER_CONFIG"
mkdir -p "$(dirname "$BURP_USER_CONFIG")"
if JARP="$JAR_DEST" CFG="$BURP_USER_CONFIG" py - <<'PY'
import json, os
cfg = os.environ["CFG"]
jar = os.environ["JARP"]

data = {}
if os.path.exists(cfg):
    try:
        with open(cfg, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        data = {}
if not isinstance(data, dict):
    data = {}

uo  = data.setdefault("user_options", {})
ext = uo.setdefault("extender", {})
exts = ext.setdefault("extensions", [])
if not isinstance(exts, list):
    exts = []
    ext["extensions"] = exts

entry = {
    "errors": "ui",
    "extension_file": jar,
    "extension_type": "java",
    "loaded": True,
    "name": "MCP Server",
    "output": "ui",
}
# Ayni jar zaten varsa guncelle, yoksa ekle (dedupe).
found = False
for e in exts:
    if isinstance(e, dict) and e.get("extension_file") == jar:
        e.update(entry)
        found = True
        break
if not found:
    exts.append(entry)

with open(cfg, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
print("    Burp kullanici config'ine 'MCP Server' eklentisi eklendi.")
PY
then
  ok "Burp otomatik-yukleme ayari yazildi (default config)."
  BURP_AUTOLOAD=1
else
  warn "Default Burp config'i yazilamadi; launcher yontemi kullanilacak."
  BURP_AUTOLOAD=0
fi

# --------------------------------------------------------------------------- #
# 8b) GARANTILI yol: bagimsiz config + Burp'u --user-config-file ile acan launcher
#     (macOS'ta Burp default config'i otomatik okumadigi icin bu yontem sarttir)
# --------------------------------------------------------------------------- #
info "Bagimsiz Burp config'i yaziliyor: $BURP_STANDALONE_CFG"
JARP="$JAR_DEST" CFG="$BURP_STANDALONE_CFG" py - <<'PY'
import json, os
cfg = os.environ["CFG"]; jar = os.environ["JARP"]
data = {
    "user_options": {
        "extender": {
            "extensions": [{
                "errors": "ui",
                "extension_file": jar,
                "extension_type": "java",
                "loaded": True,
                "name": "MCP Server",
                "output": "ui",
            }]
        }
    }
}
with open(cfg, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2); f.write("\n")
print(f"    yazildi: {cfg}")
PY
ok "Bagimsiz config hazir."

info "Burp launcher yaziliyor: $BURP_LAUNCHER"
cat > "$BURP_LAUNCHER" <<LAUNCHER
#!/usr/bin/env bash
# Burp'u MCP eklentisi otomatik yuklu olacak sekilde baslatir.
set -euo pipefail
CFG="\${1:-$BURP_STANDALONE_CFG}"
OS="\$(uname -s)"
if [ "\$OS" = "Darwin" ]; then
  APP=""
  for a in "/Applications/Burp Suite Community Edition.app" \\
           "/Applications/Burp Suite Professional Edition.app" \\
           "\$HOME/Applications/Burp Suite Community Edition.app"; do
    [ -d "\$a" ] && APP="\$a" && break
  done
  if [ -z "\$APP" ]; then
    echo "Burp .app bulunamadi. Once kurun: brew install --cask burp-suite" >&2
    exit 1
  fi
  echo "Burp baslatiliyor: \$APP"
  echo "  (config: \$CFG)"
  open -na "\$APP" --args --user-config-file "\$CFG"
else
  BURP=""
  for b in BurpSuiteCommunity BurpSuiteProfessional \\
           "\$HOME/BurpSuiteCommunity/BurpSuiteCommunity"; do
    if command -v "\$b" >/dev/null 2>&1; then BURP="\$(command -v "\$b")"; break; fi
    [ -x "\$b" ] && BURP="\$b" && break
  done
  if [ -z "\$BURP" ]; then
    echo "BurpSuiteCommunity bulunamadi (PATH'te mi?)." >&2
    exit 1
  fi
  echo "Burp baslatiliyor: \$BURP"
  echo "  (config: \$CFG)"
  "\$BURP" --user-config-file "\$CFG" &
fi
LAUNCHER
chmod +x "$BURP_LAUNCHER"
ok "Launcher hazir: $BURP_LAUNCHER"

# --------------------------------------------------------------------------- #
# 9) Burp Community kurulu mu? (opsiyonel yardim)
# --------------------------------------------------------------------------- #
BURP_PRESENT=0
if [ "$OS" = "Darwin" ]; then
  [ -d "/Applications/Burp Suite Community Edition.app" ] && BURP_PRESENT=1
else
  have BurpSuiteCommunity && BURP_PRESENT=1
  [ -d "$HOME/BurpSuiteCommunity" ] && BURP_PRESENT=1
fi

# --------------------------------------------------------------------------- #
# 10) Doctor: uctan uca oz-test (olumcul degil)
#     Kopruyu stdio ile calistirip kac arac gorundugunu raporlar. Burp acikken
#     "24 Burp araci" gormeli; kapaliyken onbellek/burp_status davranisini gosterir.
# --------------------------------------------------------------------------- #
info "Oz-test (doctor) calistiriliyor..."
DOCTOR_PY="$INSTALL_DIR/doctor.py"
cat > "$DOCTOR_PY" <<'PY'
import os, sys, anyio
from mcp.client.stdio import stdio_client, StdioServerParameters
from mcp.client.session import ClientSession

async def main():
    cmd = sys.argv[1]
    url = os.environ.get("BURP_MCP_URL", "http://127.0.0.1:9876/")
    params = StdioServerParameters(command=cmd, args=[], env={**os.environ, "BURP_MCP_URL": url})
    try:
        async with stdio_client(params) as (r, w):
            async with ClientSession(r, w) as s:
                with anyio.fail_after(30):
                    await s.initialize()
                    res = await s.list_tools()
        names = [t.name for t in res.tools]
        burp = [n for n in names if n != "burp_status"]
        print(f"TOOLS={len(names)} BURP={len(burp)}")
        if any(n == "create_repeater_tab" for n in burp):
            print("REPEATER=ok")
    except Exception as e:
        print(f"ERROR={type(e).__name__}: {e}")

anyio.run(main)
PY
DOCTOR_OUT="$(BURP_MCP_URL="$BURP_MCP_URL_DEFAULT" py "$DOCTOR_PY" "$BRIDGE_CMD" 2>/dev/null || true)"
DOCTOR_BURP="$(printf '%s\n' "$DOCTOR_OUT" | sed -n 's/.*BURP=\([0-9]*\).*/\1/p' | head -n1)"
if [ -n "${DOCTOR_BURP:-}" ] && [ "$DOCTOR_BURP" -gt 0 ] 2>/dev/null; then
  ok "Doctor: Burp calisiyor, $DOCTOR_BURP arac gorunuyor (+ burp_status)."
  printf '%s\n' "$DOCTOR_OUT" | grep -q "REPEATER=ok" && ok "Doctor: repeater araci (create_repeater_tab) gorunuyor."
else
  warn "Doctor: su an Burp araclari gorunmuyor (Burp muhtemelen kapali)."
  warn "  Burp'u ac -> kopru araclari OTOMATIK alir ve opencode'a bildirir (yeniden baslatma gerekmez)."
fi

# --------------------------------------------------------------------------- #
# Ozet
# --------------------------------------------------------------------------- #
echo
printf '%s========================================================%s\n' "$C_B" "$C_RESET"
printf '%s  Kurulum tamamlandi 🎉%s\n' "$C_GREEN$C_B" "$C_RESET"
printf '%s========================================================%s\n' "$C_B" "$C_RESET"
echo
echo "Kurulanlar:"
echo "  • Burp MCP eklentisi (jar) : $JAR_DEST"
echo "  • Python koprusu           : $BRIDGE_CMD"
echo "  • opencode ayari           : $OPENCODE_CONFIG  (mcp.burp)"
echo "  • Burp launcher            : $BURP_LAUNCHER"
echo
printf '%sBurp'\''u ACMA yontemi (macOS icin bu SART):%s\n' "$C_B" "$C_RESET"
if [ "$BURP_PRESENT" = 0 ]; then
  if [ "$OS" = "Darwin" ]; then
    echo "  0) Once Burp'u kur:  brew install --cask burp-suite"
  else
    echo "  0) Once Burp'u kur:  https://portswigger.net/burp/releases/community"
  fi
fi
echo "  1) Burp'u SU launcher ile ac (eklenti OTOMATIK yuklenir):"
printf '        %s%s%s\n' "$C_GREEN$C_B" "$BURP_LAUNCHER" "$C_RESET"
echo "     (Burp'u normal ikonla acarsan macOS'ta eklenti gorunmez! Bu yuzden launcher sart.)"
echo "  2) MCP sekmesine gec, 'Enabled' isaretli degilse isaretle (ilk seferde tek tik)."
echo "  3) Dogrula:  curl -N $BURP_MCP_URL_DEFAULT   (SSE akisi gelmeli)"
echo
printf '%sBaslatma sirasi ARTIK onemli degil:%s Burp'\''u opencode'\''tan sonra acsan bile\n' "$C_GREEN$C_B" "$C_RESET"
echo "kopru araclari otomatik alir ve opencode'a bildirir (list_changed + disk onbellek)."
echo "Onceden bir kez calistiysa, Burp kapaliyken de araclar onbellekten gorunur."
echo
printf '%sArtik opencode icinde Burp araclari hazir.%s Test icin:\n' "$C_B" "$C_RESET"
echo "  • Kopru tekil testi:  BURP_MCP_URL=$BURP_MCP_URL_DEFAULT burp-mcp-bridge"
echo "  • opencode'u baslat ve bir Burp araci cagir ( or. 'burp_status')."
echo "  • Sadece 'burp_status' goruyorsan: Burp'u ac, birkac saniye bekle; araclar"
echo "    otomatik gelir. Gelmezse opencode'da burp MCP'yi reconnect et."
echo
warn "Not: PATH'e ~/.local/bin eklendi. Yeni bir terminal/opencode oturumu gerekebilir."
