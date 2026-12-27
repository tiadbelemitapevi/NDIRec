# Novidades

Todas as versões do NDI Rec. A mais recente fica no topo.

## [1.4.1] — 2026-12-27

- **Teste de capacidade em rampa:** em vez de um número fixo de fluxos, o teste começa com poucos e vai somando (ProRes de 6 até 32 fluxos, H.264/HEVC de 4 até 32) até o total parar de subir, que é o limite real do motor. Antes, o H.264 podia sair abaixo do real porque cada fluxo andava perto do tempo real.
- Cada fluxo agora roda na sua própria thread. Antes, com mais fluxos que núcleos, uma parte deles esperava a vez.
- Se acabarem as sessões de hardware, o teste para ali e não mistura com codificação por software.
- O resultado mostra com quantos fluxos o teto foi atingido. O registro de eventos traz cada etapa da rampa.

## [1.4.0] — 2026-12-27

**Teste de capacidade (teto real de codificação)**
- A Apple publica quantos motores ProRes e de vídeo cada chip tem, mas não a vazão em Mpx/s. Até aqui o app usava uma estimativa conservadora por chip.
- Novo botão **Medir o teto real deste Mac**, em Configurações › Este Mac e no painel do monitor:
  - roda o mesmo codificador e as mesmas configurações da gravação, com 12 fluxos 1080p em ProRes e 8 em H.264/HEVC ao mesmo tempo, durante cerca de 20 s;
  - o máximo medido vira o teto (100%) do percentual;
  - com teto medido, o aviso aparece a partir de 85%, e o crítico a partir de 100%;
  - o painel mostra quantas câmeras 1080p60 cabem, com folga de 15%.
- O teto fica salvo e ligado ao chip deste Mac. Uma configuração importada de outro Mac volta à estimativa.

**Botão único Gravar todos / Parar todos**
- Na barra de cima e no controle pelo celular, o botão vira "Parar todos" enquanto há gravação. Durante o ensaio, mostra "Ensaio em andamento".

**Convivência com o Logic ao vivo**
- Avisos novos:
  - **Mac quente:** o macOS está reduzindo o desempenho, o que derruba o áudio em tempo real mesmo sem a CPU no máximo;
  - **Modo de Pouca Energia** ligado;
  - **Mac na bateria.**
- **Registro de desempenho:** o registro de eventos anota início e fim, com o horário, de cada episódio:
  - núcleos de desempenho acima de 85%;
  - GPU acima de 90%;
  - temperatura alta;
  - pressão de memória;
  - rede acima de 85% do link;
  - disco lento (mais de 50 ms por escrita);
  - recepção NDI descartando vídeo ou áudio;
  - engasgos de disco.
  Dá para cruzar com o momento exato de uma falha no Logic.
- **Disco:** nova opção, ligada por padrão, que dá prioridade ao disco do Logic e de outros apps. O NDI Rec segura até 10 s de vídeo e 30 s de áudio na memória enquanto espera.
- A exibição dos quadros passou a ter prioridade menor, deixando mais folga para o áudio em tempo real de outros apps.
- Configurações › Convivência com o Logic traz as recomendações de montagem: portas, discos, energia e formato de gravação.

**Robustez das gravações**
- **Fonte parada (ex.: tela de PC estática) em ProRes/H.264:** depois de 2 s sem vídeo novo, o app repete o último quadro. O arquivo mantém a taxa constante e o áudio não trava esperando o vídeo; antes, ele podia se perder por alguns segundos e voltar. Quando a fonte volta, a linha do tempo continua sem saltos.
- A fila na memória para engasgos de disco passou a ser medida em tempo: até 10 s de vídeo e 30 s de áudio (antes eram 2 s de vídeo em 60p). Perdas por disco lento agora entram na contagem de quadros perdidos e geram aviso.
- **Áudio:** variações de até 250 ms no relógio da fonte agora são absorvidas (antes, 40 ms já criavam um pequeno buraco). Saltos reais da fonte e correções de deriva vão para o registro de eventos.

## [1.3.0] — 2026-12-27

**Medições reais no lugar de estimativas**
- **Disco:** a taxa de gravação agora é medida pelo crescimento real dos arquivos (vídeo e WAV) de cada câmera. A previsão de "cabe" usa a taxa medida ou, se for maior, a queda real do espaço livre, que inclui o Logic, as conversões e outros apps gravando no mesmo disco. O espaço livre mostrado é o livre de verdade; o que o macOS ainda pode liberar aparece à parte.
- **Rede:** medida nos contadores da placa, com entrada e saída por interface, nome (Ethernet, adaptador USB etc.) e velocidade do link. Os alertas comparam com o link real (1, 2,5 ou 10 GbE). Antes de gravar, a previsão soma ao tráfego atual as conexões extras que cada gravação NDI nativa abre, uma por destino.
- **CPU:** medida por núcleo. O uso do app inclui os processos NDI Record (gravação nativa) e FFmpeg (conversões), que antes ficavam de fora. O valor aparece no padrão do Monitor de Atividade (100% = um núcleo) e como % do Mac.
- **GPU:** utilização real, pela mesma fonte do Monitor de Atividade.
- **ProRes e H.264/HEVC:** durante a gravação, mostra a vazão real do codificador (Mpx/s), o atraso médio, a fila e se está em hardware.
- **Memória:** usada, total e nível de pressão.
- **Previsões mais certas:** depois de um ensaio ou de uma gravação, cada câmera passa a usar a taxa medida, inclusive o bitrate real de cada fonte NDI.

**Monitor do Mac na barra inferior**
- A barra mostra um traço por núcleo de eficiência (E) e de desempenho (P), além de CPU, uso do app, GPU, memória, rede e ProRes.
- Um clique abre os detalhes:
  - cada núcleo com o seu percentual;
  - os processos do app;
  - a rede por interface;
  - por disco, a gravação do app, a escrita e a leitura de todos os apps no disco físico, a latência de escrita e a previsão com a sua base (medida ou estimada);
  - a codificação.
- Quando a janela fica estreita, a barra passa para uma versão compacta.

**Outros**
- Novos alertas:
  - GPU acima de 95%;
  - pressão de memória alta ou crítica;
  - núcleos de desempenho saturados.
- O relatório do ensaio traz:
  - CPU e núcleos de desempenho medidos;
  - GPU;
  - a rede em % do link real;
  - a previsão de disco pelas taxas medidas no ensaio.
- Os quadros mostram "medido" na taxa de gravação quando o valor é real.
- O controle pelo celular mostra CPU (E/P), GPU, memória e rede medidas.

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
