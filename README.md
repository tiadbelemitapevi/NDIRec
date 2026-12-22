<div align="center">

<img src="docs/icon-256.png" width="128" alt="Ícone do NDI Rec">

# NDI Rec

**Gravador multicâmera NDI® para Mac com Apple Silicon**

Monitore e grave até 16 fontes NDI ao mesmo tempo: multiview, redundância em dois discos, timecode para multicâmera e controle pelo celular.

[**⬇︎ Baixar a última versão**](https://github.com/tiadbelemitapevi/NDIRec/releases/latest) · [**Guia completo e tutoriais**](https://tiadbelemitapevi.github.io/NDIRec/) · [Novidades](CHANGELOG.md)

![macOS 13+](https://img.shields.io/badge/macOS-13%2B-111?logo=apple) ![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-M1%E2%80%93M4-111) ![Compilação](https://github.com/tiadbelemitapevi/NDIRec/actions/workflows/build.yml/badge.svg)

</div>

---

## Recursos

| | |
|---|---|
| **Multiview** | Até 16 fontes, grade de 1 a 6 colunas, quadros grandes, reordenar arrastando, ampliar com clique duplo, barras que se escondem sozinhas |
| **Formatos** | **NDI nativo** (sem recodificar), **ProRes** Proxy/LT/422/HQ/4444, **H.264/HEVC** pelo Media Engine |
| **Segurança** | Redundância em 2 discos, arquivos à prova de travamento (fragmentos de 10 s), proteção contra disco desconectado ou cheio |
| **Pós-produção** | Timecode pela hora do dia: no Final Cut, **Sincronizar usando timecode** alinha as câmeras sozinho |
| **Áudio** | Medidores por canal, ouvir uma fonte, escolha de canais, faixas mono ou multicanal, WAV por canal |
| **Conversão** | NDI nativo → ProRes automática (FFmpeg + motor ProRes), por padrão depois das gravações |
| **Ensaio** | Grava alguns segundos e confere tudo: arquivos, áudio, timecode, CPU, rede e disco |
| **Celular** | Página web com miniaturas, medidores, gravar e parar, protegida por PIN |
| **Desempenho** | Receptor compartilhado por fonte, exibição fora da thread principal, prioridades ajustadas aos núcleos P/E |

## Instalar

1. Baixe o `NDI-Rec-…-macOS-AppleSilicon.zip` em [Releases](https://github.com/tiadbelemitapevi/NDIRec/releases/latest).
2. Arraste o **NDI Rec.app** para **Aplicativos**.
3. Na primeira abertura, vá em **Ajustes do Sistema › Privacidade e Segurança › Abrir Mesmo Assim**. Ou rode no Terminal:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/NDI Rec.app"
   ```
4. Permita o acesso à **rede local**.

O app já inclui o NDI e o conversor, então não é preciso instalar mais nada. Requer Mac com **Apple Silicon** e **macOS 13** ou mais recente.

Os passos de uso estão nos **[tutoriais](https://tiadbelemitapevi.github.io/NDIRec/#tutoriais)**.

## Compilar a partir do código

Cada push na `main` é compilado automaticamente num Mac do GitHub (aba **Actions**). Para publicar uma versão em **Releases**, rode o workflow com o número da versão, como explicado abaixo.

Para compilar no seu Mac:

```bash
xcode-select --install          # compilador da Apple (uma vez)
# instale o NDI SDK for Apple:  https://ndi.video/for-developers/ndi-sdk/
./build_app.sh                  # gera build/NDI Rec.app e build/NDI Rec.zip
```

O script embute a `libndi`, a ferramenta *NDI Record* e um FFmpeg estático (baixado na primeira vez) dentro do app.

### Publicar uma nova versão

1. Descreva as mudanças no topo do [CHANGELOG.md](CHANGELOG.md) (`## [1.1.0] — data`).
2. Em **Actions › Compilar NDI Rec › Run workflow**, informe a versão (ex.: `1.1.0`). Também dá para enviar uma tag `v1.1.0`.
3. O GitHub compila e publica a versão em Releases, com o app pronto e o código.

## Estrutura

```
Sources/CNDI/              carregador da libndi (dlopen) e estruturas do SDK
Sources/NDIRec/
  ReceiverHub.swift        receptor NDI compartilhado por fonte
  SlotEngine.swift         quadro do multiview: exibição, medidores, gravação
  RecordingSession.swift   codificação, segmentos, redundância, timecode; NDI nativo
  FileWriter.swift         AVAssetWriter, faixas de áudio, timecode, WAV
  VideoEncoder.swift       VideoToolbox (ProRes / H.264 / HEVC)
  Converter.swift          fila de conversão NDI → ProRes (FFmpeg)
  Rehearsal.swift          ensaio e verificação dos arquivos
  AudioMonitor.swift       ouvir o áudio de uma fonte
  Estimator.swift          previsões de disco, rede e carga; CPU
  AppModel.swift           estado geral, destinos, alertas
  WebServer.swift / WebPage.swift   controle pelo celular
  Views/                   interface SwiftUI
docs/                      página de apresentação (GitHub Pages)
```

## Licenças e marcas

NDI® é marca registrada da Vizrt NDI AB. Este projeto não é afiliado à Vizrt. O app compilado inclui componentes do NDI SDK e do FFmpeg; veja [THIRD_PARTY.md](THIRD_PARTY.md).
