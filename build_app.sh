#!/bin/bash
# Compila o NDI Rec e monta um "NDI Rec.app" AUTOSSUFICIENTE (Apple Silicon):
# a biblioteca NDI e a ferramenta NDI Record vão DENTRO do app.
# O app gerado pode ser copiado para qualquer Mac Apple Silicon sem instalar nada.
#
# Só neste Mac onde se compila é preciso, uma única vez:
#   1) xcode-select --install        (compilador da Apple)
#   2) NDI SDK for Apple instalado    (https://ndi.video/for-developers/ndi-sdk/)
#   3) internet na 1ª vez (baixa o FFmpeg estático usado na conversão para ProRes)
set -euo pipefail
cd "$(dirname "$0")"

SDK_DIRS=("/Library/NDI SDK for Apple" "/Library/NDI Advanced SDK for Apple")

# --- localizar arquivos do NDI ---------------------------------------------
LIBNDI=""
for d in "${SDK_DIRS[@]}"; do
  for f in "$d/lib/macOS/libndi.dylib" "$d/lib/macOS/libndi_advanced.dylib"; do
    [[ -f "$f" ]] && { LIBNDI="$f"; break 2; }
  done
done
[[ -z "$LIBNDI" && -f /usr/local/lib/libndi.dylib ]] && LIBNDI="/usr/local/lib/libndi.dylib"

RECORD_TOOL=""
for d in "${SDK_DIRS[@]}"; do
  [[ -d "$d" ]] || continue
  RECORD_TOOL="$(find "$d" -maxdepth 4 -type f -perm -u+x -iname '*record*' \
                 ! -name '*.h' ! -name '*.txt' ! -name '*.pdf' ! -path '*.app/*' 2>/dev/null | head -n 1 || true)"
  [[ -n "$RECORD_TOOL" ]] && break
done

if [[ -z "$LIBNDI" ]]; then
  echo "✖ Não encontrei a libndi. Instale o NDI SDK for Apple neste Mac (só para compilar) e rode de novo."
  exit 1
fi
if [[ -z "$RECORD_TOOL" ]]; then
  echo "⚠ Não encontrei a ferramenta NDI Record no SDK."
  echo "  O app funciona, mas o formato 'NDI nativo' ficará indisponível."
fi

# --- FFmpeg (conversor NDI nativo → ProRes) ----------------------------------
# Usa vendor/ffmpeg se você colocar um; senão baixa um FFmpeg estático arm64
# (sem dependências, roda em qualquer Mac Apple Silicon) de ffmpeg.martin-riedl.de.
FFMPEG=""
if [[ -x "vendor/ffmpeg" ]]; then
  FFMPEG="vendor/ffmpeg"
else
  mkdir -p build/vendor
  if [[ ! -x build/vendor/ffmpeg ]]; then
    echo "▶ Baixando FFmpeg estático (arm64)…"
    if curl -fL --retry 3 -o build/vendor/ffmpeg.zip \
        "https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/release/ffmpeg.zip"; then
      ( cd build/vendor && unzip -o -q ffmpeg.zip ) || true
      F="$(find build/vendor -type f -name ffmpeg 2>/dev/null | head -n 1 || true)"
      [[ -n "$F" && "$F" != "build/vendor/ffmpeg" ]] && mv "$F" build/vendor/ffmpeg
      chmod +x build/vendor/ffmpeg 2>/dev/null || true
    fi
  fi
  [[ -x build/vendor/ffmpeg ]] && FFMPEG="build/vendor/ffmpeg"
fi
if [[ -n "$FFMPEG" ]]; then
  if ! "$FFMPEG" -hide_banner -decoders 2>/dev/null | grep -q speedhq; then
    echo "⚠ Este FFmpeg não decodifica SpeedHQ (NDI). A conversão ficará indisponível."
    FFMPEG=""
  elif ! "$FFMPEG" -hide_banner -encoders 2>/dev/null | grep -q prores_videotoolbox; then
    echo "⚠ FFmpeg sem prores_videotoolbox: a conversão usará ProRes por software."
  fi
else
  echo "⚠ Não foi possível obter o FFmpeg (sem internet?). A conversão para ProRes ficará indisponível."
fi

# --- compilar ---------------------------------------------------------------
echo "▶ Compilando (release)…"
swift build -c release --arch arm64
BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"

# --- montar o .app ------------------------------------------------------------
APP="build/NDI Rec.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks" "$APP/Contents/Resources/ndi"
cp "$BIN_DIR/NDIRec" "$APP/Contents/MacOS/NDIRec"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# ícone do app (Resources/AppIcon.iconset → AppIcon.icns)
if [[ -d Resources/AppIcon.iconset ]]; then
  iconutil -c icns Resources/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
fi
# versão (ex.: VERSION=1.2.0 ./build_app.sh — a compilação automática usa a tag do GitHub)
if [[ -n "${VERSION:-}" ]]; then
  plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
  plutil -replace CFBundleVersion -string "${BUILD_NUMBER:-$VERSION}" "$APP/Contents/Info.plist"
fi

echo "▶ Embutindo NDI: $LIBNDI"
cp "$LIBNDI" "$APP/Contents/Frameworks/libndi.dylib"
# cópia ao lado da ferramenta, caso ela procure a lib na própria pasta
cp "$LIBNDI" "$APP/Contents/Resources/ndi/libndi.dylib"
if [[ -n "$RECORD_TOOL" ]]; then
  echo "▶ Embutindo NDI Record: $RECORD_TOOL"
  cp "$RECORD_TOOL" "$APP/Contents/Resources/ndi/ndi-record"
  chmod +x "$APP/Contents/Resources/ndi/ndi-record"
fi
if [[ -n "$FFMPEG" ]]; then
  echo "▶ Embutindo FFmpeg: $FFMPEG"
  mkdir -p "$APP/Contents/Resources/ffmpeg"
  cp "$FFMPEG" "$APP/Contents/Resources/ffmpeg/ffmpeg"
  chmod +x "$APP/Contents/Resources/ffmpeg/ffmpeg"
  xattr -cr "$APP/Contents/Resources/ffmpeg" 2>/dev/null || true
fi
# licença do NDI acompanha o app
for d in "${SDK_DIRS[@]}"; do
  for lic in "$d/licenses" "$d/LICENSE" "$d/Licenses"; do
    [[ -e "$lic" ]] && cp -R "$lic" "$APP/Contents/Resources/ndi/" 2>/dev/null || true
  done
done

# --- assinar ------------------------------------------------------------------
echo "▶ Assinando (ad-hoc)…"
find "$APP/Contents/Resources" "$APP/Contents/Frameworks" -type f \( -name '*.dylib' -o -name 'ndi-record' -o -name 'ffmpeg' \) \
  -exec codesign --force --sign - {} \;
codesign --force --sign - "$APP"

# zip pronto para levar a outros Macs
( cd build && rm -f "NDI Rec.zip" && ditto -c -k --keepParent "NDI Rec.app" "NDI Rec.zip" )

echo
echo "✔ Pronto: $(pwd)/$APP"
echo "  Também gerado: build/NDI Rec.zip (para copiar em outros Macs)."
echo "  Instale arrastando para Aplicativos. Na 1ª abertura: botão direito > Abrir, e permita a rede local."
