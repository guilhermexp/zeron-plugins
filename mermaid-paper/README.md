# Mermaid

Peça ao agente para desenhar um diagrama no Mermaid. Para abrir a aba por conta própria, clique no **+** do painel e escolha **Mermaid**. Cada conversa guarda o último diagrama e a revisão.

Se o painel mostrar duas opções **Mermaid**, desative **Mermaid Live** em **Settings > Plugins**.

O fundo começa branco. Clique no círculo meio preenchido ao lado do zoom para usar o painel translúcido do Zeron. Clique novamente para voltar ao branco. O plugin lembra a escolha nas próximas conversas.

Nos fluxogramas, os blocos recebem tons suaves das cores definidas no código. Em **Código**, clique em **Copiar** para recuperar o texto original.

Use a roda do mouse para ampliar ou reduzir. Arraste para mover o desenho. Um clique duplo ajusta o diagrama ao painel. Com o foco no desenho, use as setas para mover, `+` e `-` para mudar o zoom e `0` para ajustar.

## Ferramentas

O agente usa `mermaid_paper__mermaid_set` com o campo `source` para salvar e abrir o diagrama. Depois de desenhar, `mermaid_paper__mermaid_get` retorna o código, a revisão e o resultado em `render`. Esse campo fica ausente enquanto o painel ainda não informou o resultado.

Use `mermaid_paper__mermaid_open` para reabrir a aba e `mermaid_paper__mermaid_clear` para remover o diagrama. Todas as ferramentas aceitam o campo opcional `session` com o ID da conversa.

## Acessos

O plugin adiciona uma opção ao painel, abre a aba, oferece as ferramentas ao agente e copia o código quando você pede. A visualização web carrega o Mermaid 11.12.2 de `cdn.jsdelivr.net` e processa o diagrama no dispositivo. Se o download falhar, a aba **Código** continua disponível.
