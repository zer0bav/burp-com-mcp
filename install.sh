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
BURP_MCP_URL_DEFAULT="http://127.0.0.1:9876/sse"

OPENCODE_CONFIG="$HOME/.config/opencode/opencode.json"
BURP_USER_CONFIG="$HOME/.BurpSuite/UserConfigCommunity.json"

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
have_jdk() {
  have javac || return 1
  return 0
}

info "Java (JDK) kontrol ediliyor..."
if have_jdk; then
  ok "JDK mevcut ($(javac -version 2>&1))"
else
  warn "JDK bulunamadi, kuruluyor..."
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
    for p in /opt/homebrew/opt/openjdk@17/bin /usr/local/opt/openjdk@17/bin; do
      [ -d "$p" ] && export PATH="$p:$PATH"
    done
  fi
  have_jdk && ok "JDK kuruldu ($(javac -version 2>&1))" || { err "JDK kurulamadi."; exit 1; }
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
  ok "Burp otomatik-yukleme ayari yazildi."
  BURP_AUTOLOAD=1
else
  warn "Burp config'i yazilamadi; eklentiyi Burp icinden bir kez elle yukleyin (asagida)."
  BURP_AUTOLOAD=0
fi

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
echo "  • Burp otomatik-yukleme    : $([ "${BURP_AUTOLOAD:-0}" = 1 ] && echo 'yazildi' || echo 'yazilamadi (elle yukleyin)')"
echo
printf '%sSirada tek dogal adim — Burp'\''u bir kez ac:%s\n' "$C_B" "$C_RESET"
if [ "$BURP_PRESENT" = 0 ]; then
  if [ "$OS" = "Darwin" ]; then
    echo "  1) Burp Community kurmak icin:  brew install --cask burp-suite"
  else
    echo "  1) Burp Community indir/kur:  https://portswigger.net/burp/releases/community"
  fi
  echo "  2) Burp Suite Community'yi ac."
else
  echo "  1) Burp Suite Community'yi ac."
fi
if [ "${BURP_AUTOLOAD:-0}" = 1 ]; then
  echo "  2) 'MCP Server' eklentisi otomatik yuklenir. MCP sekmesine gec ve"
  echo "     'Enabled' isaretli degilse isaretle (ilk seferde tek tik gerekebilir)."
else
  echo "  2) Extensions -> Add -> Java -> $JAR_DEST sec. Sonra MCP sekmesi -> Enabled."
fi
echo "  3) Dogrula:  curl -N $BURP_MCP_URL_DEFAULT   (SSE akisi gelmeli)"
echo
printf '%sArtik opencode icinde Burp araclari hazir.%s Test icin:\n' "$C_B" "$C_RESET"
echo "  • Kopru tekil testi:  BURP_MCP_URL=$BURP_MCP_URL_DEFAULT burp-mcp-bridge"
echo "  • opencode'u baslat ve bir Burp araci cagir ( or. 'burp_status')."
echo
warn "Not: PATH'e ~/.local/bin eklendi. Yeni bir terminal/opencode oturumu gerekebilir."
