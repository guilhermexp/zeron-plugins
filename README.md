# Zeron plugins

Plugins que criamos para o [Zeron](https://github.com/zeronsh/zeron), um por pasta.

| Plugin | O que faz |
| --- | --- |
| [Provider Usage](provider-usage/) | Mostra no painel a cota usada de cada provedor, o tempo até renovar e o ritmo de consumo. |
| [Custo da Sessão](session-cost/) | Mede o custo por turno e a validade do cache, e compacta a conversa para continuar em sessão nova. |
| [Session Recap](session-recap/) | Resume em uma ou duas frases a conversa que ficou parada. |
| [Projects Worked](projects-worked/) | Lista os projetos em que a conversa trabalhou e abre um chat lateral em cada um. |
| [Project Skills](project-skills/) | Lista as skills do repositório e quantas vezes cada uma foi usada. |
| [Project Mentions](project-mentions/) | Acrescenta a aba Projects ao menu `@` do campo de mensagem. |
| [Mermaid Paper](mermaid-paper/) | Exibe diagramas Mermaid em fundo branco ou translúcido, com zoom e acesso ao código original por conversa. |
| [Panel Widgets](panel-widgets/) | Escolhe quais seções e plugins aparecem no painel lateral. |
| [Quick Compact](quick-compact/) | Acrescenta um botão de `/compact` ao cartão da janela de contexto. |
| [Codex Computer Use](codex-computer-use/) | Dá aos agentes o Computer Use do Codex. Exige macOS com o ChatGPT.app instalado. |
| [Agents Box](agents-box/) | Mostra no chat o trabalho feito em uma box remota e pelo Pi local. |

## Instalar

No Zeron, abra Settings → Plugins e instale pelo link da pasta do plugin:

```text
https://github.com/guilhermexp/zeron-plugins/tree/main/provider-usage
```

O Zeron confere a assinatura e pede sua aprovação antes de ligar o plugin. Vários deles exigem `python3`.

O Agents Box vai sem assinatura, então o link não o instala. Copie a pasta para `~/.zeron/plugins/` e aprove no Zeron. Ele depende de uma infraestrutura própria: o CLI `agents-box` e um host SSH chamado `agents-us-agent`. Para abrir atividades no Shipyard, defina `AGENTS_BOX_URL` com o endereço do seu servidor. As telas do Pi foram geradas para o Zeron 0.3.33; em outra versão, o plugin usa as telas originais.

## Alterar um plugin

Edite o plugin em `~/.zeron/plugins/<id>`. O Zeron assina de novo a cada vez que você salva. Depois copie a pasta para cá, sem `__pycache__`, e confira:

```sh
zeron plugin verify "$PWD/provider-usage"
```

O Agents Box daqui difere da versão instalada: o endereço do servidor vem de `AGENTS_BOX_URL`. Não o sobrescreva com a cópia local.

Os avisos de licença do código de terceiros estão em [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
