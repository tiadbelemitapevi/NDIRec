#!/bin/bash
# Extrai do CHANGELOG.md a seção da versão informada e acrescenta instruções de instalação.
set -euo pipefail
V="${1:?versão}"
cd "$(dirname "$0")/.."
awk -v v="$V" '
  $0 ~ "^## \\[?" v "\\]?" { on=1; next }
  on && /^## / { exit }
  on { print }
' CHANGELOG.md
cat <<TXT

---

### Instalação
1. Baixe **NDI-Rec-${V}-macOS-AppleSilicon.zip** abaixo e abra o zip.
2. Arraste **NDI Rec.app** para a pasta **Aplicativos**.
3. Na primeira abertura o macOS bloqueia apps fora da App Store: tente abrir uma vez, depois vá em **Ajustes do Sistema › Privacidade e Segurança** e clique em **Abrir Mesmo Assim**.
   (Alternativa no Terminal: \`xattr -dr com.apple.quarantine "/Applications/NDI Rec.app"\`)
4. Permita o acesso à **rede local** quando o macOS perguntar.

Requer Mac com Apple Silicon (M1 ou posterior) e macOS 13 ou mais recente. O app já inclui o NDI e o conversor — não é preciso instalar nada.

Guia completo: https://tiadbelemitapevi.github.io/NDIRec/
TXT
