# Componentes de terceiros

O app compilado (Releases) inclui componentes de terceiros, cada um sob a sua própria licença.

## NDI® SDK for Apple — Vizrt NDI AB
- O app compilado inclui `libndi.dylib` e a ferramenta *NDI Record*, que vêm do NDI SDK for Apple e são redistribuídos conforme a licença do SDK.
- **NDI® é marca registrada da Vizrt NDI AB.** Este projeto não é afiliado, patrocinado nem endossado pela Vizrt NDI AB.
- Sobre o NDI e a licença do SDK: https://ndi.video
- O código-fonte deste repositório **não** contém arquivos do SDK. O script `build_app.sh` os copia de uma instalação local do SDK no momento da compilação.

## FFmpeg
- O app compilado inclui um executável estático do FFmpeg, usado só para converter NDI nativo em ProRes.
- Origem do binário: https://ffmpeg.martin-riedl.de (scripts de compilação e informações das bibliotecas incluídas estão no site).
- FFmpeg é software livre sob LGPL/GPL. Código-fonte: https://ffmpeg.org/download.html
- O FFmpeg roda como um programa separado. O código do NDI Rec não é ligado às bibliotecas do FFmpeg.

## Apple
- ProRes, Final Cut Pro, Logic Pro, macOS e Apple Silicon são marcas da Apple Inc.
