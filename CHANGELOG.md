# Novidades

Todas as versões do NDI Rec. A mais recente fica no topo.

## [1.0.2] — 2026-12-21

- **Novo ícone:** play grafite com o ponto de gravação vermelho, sobre fundo claro no estilo dos apps nativos do macOS. Atualizado no app, na página e no controle pelo celular.

## [1.0.1] — 2026-12-21

- **Ícone do app:** quatro telas de multiview, o botão de gravar e a barra de medidores de áudio. Aparece no Dock, no Finder e no Launchpad.
- Ícone também no controle pelo celular: dá para adicionar à tela de início do iPhone ou Android como se fosse um app.

## [1.0.0] — 2026-12-21

Primeira versão pública.

**Multiview e exibição**
- Até 16 fontes NDI com descoberta automática na rede, em grade de 1 a 6 colunas. Quadros podem ocupar várias células e são reordenados arrastando.
- Exibição fluida, cadenciada pelos timestamps NDI. Opções de baixa banda (proxy) ou resolução total, e limite de 30 ou 15 fps na tela.
- Modo **Ocultar barras** (⌘B), tela cheia (⌃⌘F) e clique duplo para ampliar um quadro.
- Medidores de áudio por canal e botão **Ouvir** em cada quadro.
- **Receptor compartilhado:** vários quadros com a mesma fonte usam uma única conexão NDI.

**Gravação**
- NDI nativo (sem recodificar), ProRes (Proxy, LT, 422, HQ e 4444), H.264 e HEVC, usando o motor ProRes e o Media Engine do Apple Silicon.
- Gravação por quadro ou de todos, com confirmação para parar.
- Redundância em dois destinos, com a codificação feita uma vez só.
- Timecode pela hora do dia em todos os .mov, para sincronizar multicâmera no Final Cut.
- Escolha dos canais de áudio, faixa multicanal ou mono por canal, PCM 24-bit ou AAC, e WAV por canal.
- Arquivos em fragmentos de 10 s, resistentes a travamentos, e divisão opcional por tempo.
- Proteção contra disco desconectado ou cheio. O Mac não dorme enquanto grava.

**Ferramentas**
- **Ensaio:** grava alguns segundos e confere arquivos, áudio, timecode, carga do Mac, rede e espaço em disco.
- **Conversão NDI → ProRes** automática ou manual, com FFmpeg embutido e motor ProRes. Por padrão espera as gravações terminarem.
- Previsões de espaço, tempo restante, carga de codificação, CPU e rede, com alertas.
- **Controle pelo celular**, com miniaturas, medidores e PIN opcional.
- Registro de eventos diário em `~/Library/Logs/NDIRec/`.
