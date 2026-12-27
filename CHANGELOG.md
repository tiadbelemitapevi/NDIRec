# Novidades

Todas as versões do NDI Rec. A mais recente fica no topo.

## [1.2.0] — 2026-12-27

**Pedidos**
- **Avisos não mexem mais nos quadros:** agora são cartões que flutuam sobre a imagem, sem empurrar nem redimensionar os quadros.
- **Avisos só aparecem se o problema durar:** os críticos esperam 5 s e os de atenção 8 s. Depois de resolvido, o aviso some em 3 s e não pisca quando a condição vai e volta.
- **Fim do "sem sinal" que pisca com tela de PC parada:** o NDI de tela só manda imagem quando algo muda. Enquanto a fonte continua conectada, o quadro mantém a última imagem; ao passar o mouse, aparece "imagem parada". "Sem sinal" só aparece se a fonte cair de verdade (desconectada por mais de 6 s). Ao conectar, o quadro mostra "Conectando…".
- **Quadros ocupam o máximo da tela:** o novo layout **Automático** (padrão) escolhe colunas e linhas para os quadros ficarem o maior possível, sem distorcer, na janela ou na tela cheia. A última linha incompleta fica centralizada. Com 8 câmeras numa tela de MacBook, cada quadro fica ~35% mais largo que na grade fixa de 4 colunas. As colunas fixas e os modelos prontos continuam disponíveis.
- **Configurações protegidas:** continuam em `~/Library/Application Support/NDIRec`, fora do app, então atualizar ou reinstalar não apaga nada. Agora há também:
  - cópia de segurança automática a cada abertura (até 30, na subpasta Backups);
  - recuperação automática a partir da última cópia, se o arquivo estiver danificado ou faltando;
  - leitura tolerante, em que um item com problema não derruba o resto;
  - botões **Abrir pasta**, **Exportar…** e **Importar…** em Configurações.

## [1.1.0] — 2026-12-27

**Pedidos**
- **Avisos fecháveis:** cada aviso do topo tem um × e há o botão "Fechar todos". Um aviso fechado só volta se ficar mais grave (de atenção para crítico) ou se sumir e reaparecer. As mensagens de erro dos quadros também podem ser fechadas.
- **Todas as gravações na mesma pasta**, com nomes fáceis de importar no Final Cut: `CAM 1 2026-12-27 18-09-00.mov`. No "Gravar todos", todas as câmeras usam o mesmo horário no nome. As partes saem como `… parte 002.mov` e os WAV como `… A01.wav`. Em Configurações › Organização dá para voltar a separar por dia ou por dia e câmera.
- **Troca rápida de fonte:** ao passar o mouse sobre o quadro, a fonte atual aparece embaixo do nome. Clique para escolher outra, sem abrir as configurações. O menu também está no botão direito.

**Revisão**
- Avisos menos insistentes. A CPU alta só gera aviso depois de 5 s seguidos, então picos rápidos não contam. O aviso de quadros descartados aparece só enquanto o número está subindo, não pela gravação inteira. Antes de gravar, as previsões nunca aparecem como críticas.
- Datas e horas dos nomes de arquivo e do registro de eventos agora têm formato fixo, sem depender do relógio de 12/24 h do macOS.
- Arquivos com nome repetido agora ganham " (2)" no fim do nome, como no Finder.
- O receptor NDI deixou de refazer a lista de quadros a cada vídeo recebido, o que reduz o processamento com muitas fontes.
- O menu de fontes marca a fonte atual, avisa quando a fonte está fora do ar e, durante a gravação, explica que a troca vale ao parar.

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
