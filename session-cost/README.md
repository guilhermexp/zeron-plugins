# Custo da Sessão

Diz a hora de continuar numa sessão ou de fazer handoff para uma nova, medindo o que deixa a sessão cara **a partir de agora**.

## O que mede
- **Custo por turno:** quantas vezes um turno aqui custa mais do que numa sessão nova com ~40k de contexto. Cada chamada relê o contexto inteiro. A conta usa o custo médio real das últimas 30 chamadas da sessão (saída e conteúdo novo), não um número fixo.
- **Relógio do cache:** quanto falta para o cache expirar.
  - **Claude:** a validade sai do próprio log (1h na assinatura, 5 min para chave de API ou subagentes).
  - **Codex:** ~10 min, aproximado, porque a OpenAI não documenta.
  - **Antigravity:** ~5 min, aproximado. Nos logs locais, metade das chamadas depois de 5–10 min parado perdeu o cache, e acima de 30 min todas perderam.
  - **Depois de expirar:** a próxima mensagem regrava o contexto inteiro, a 2× a entrada no Claude.
- **Gasto acumulado:** só informação, não decide a cor.

## Avisos
- **Painel da direita:** a seção **Sessão** mostra o custo por turno, o estado do cache, o contexto, o gasto acumulado e uma recomendação com cor.
- **Notificação:**
  - "Cache esfria em N min" numa sessão grande, enviada pelo serviço a cada minuto, mesmo sem janela aberta. Só para Claude, onde a validade é conhecida.
  - "Hora do handoff" quando o custo por turno passa do limite.

## Compactar com o Jev e continuar em sessão nova
- **Compactar com o Jev** (painel e menu do chat): porte do [fast-jev-compaction](https://github.com/tamaratran/fast-jev-compaction) para dentro do plugin, sobre o log local de qualquer runtime (Claude Code, Codex, Antigravity, Pi). Não gasta nenhum turno da sessão atual.
  - O Markdown abre com o título da sessão, o projeto, a pasta de trabalho, o objetivo e o estado atual. O objetivo usa um trecho do último pedido ou até três itens de um pedido longo numerado. O estado separa as pendências detectadas do que o agente relatou. O cabeçalho usa dados locais, sem chamada adicional ao Jev.
  - O histórico mantém os textos do usuário e do agente em ordem, com os cortes de avisos automáticos descritos abaixo.
  - Para cada chamada de ferramenta fora da primeira mensagem e das 6 últimas, o Jev responde duas perguntas vendo a conversa inteira (a chamada ainda importa? o resultado inteiro ainda importa?). Com o corte em 0,5: mantém, corta o resultado em 300 caracteres com uma nota, ou tira a chamada junto com o resultado.
  - O estado mandado ao Jev cabe em 25k tokens pelos mesmos estágios do original (entradas cortadas, textos abreviados, mensagens antigas recolhidas, chamadas em uma linha, sequências fundidas), com perguntas em lotes de até 30k tokens em paralelo.
  - Diferença do original: quando nem assim cabe (sessões do Antigravity com milhares de chamadas), o original desiste; aqui as chamadas mais antigas saem sem pergunta, um quarto por vez, até caber.
  - O resultado fica em `~/.zeron/plugins/.storage/session-cost-handoffs/<id>.md`, nunca na pasta do projeto (arquivos com mais de 7 dias são limpos automaticamente ao gerar novos handoffs). Abaixo de 25% de redução, o plugin avisa e sugere o resumo pelo agente.
  - Os leitores respeitam a última compactação anterior (`compact_boundary` no Claude Code, `compacted` no Codex, `compaction` no Pi) em vez de ressuscitar o histórico desde o começo da sessão, e avisos automáticos antigos (`<task-notification>`, etc.) fora das mensagens fixadas são encurtados.
  - Prazo: a compactação e a conferência de pendências correm juntas, e o serviço dá 170 s ao handoff (a janela espera 180). As pendências têm teto de 120 s; passando dele, o handoff sai sem elas e diz isso. Numa sessão longa (800+ chamadas) a compactação levou de 36 a 85 s, conforme a demora do Jev.
  - Medido em sessões reais: Claude 75% menor (US$ 0,007), Codex 87% (US$ 0,002), Antigravity 99% (US$ 0,014 a 0,045), 1 a 5 s.
- **Um botão só, tudo no painel:** antes de compactar, **Compactar com o Jev**. Ao clicar, a linha vira o spinner do Zeron com "Compactando com o Jev…" e o relógio. Ao terminar, o resultado aparece no lugar: "Compactada há X" com tokens e redução, as pendências do jev-belay (a legenda da linha lista as que foram achadas naquela sessão, uma por linha) e **Continuar em sessão nova** (+handoff), que abre a sessão nova direto no mesmo runtime e modelo. Ao lado do **+handoff**, um botão discreto (`▾`) lista só os seus modelos favoritos (`★`) ativos no dispositivo: clicar em um deles abre a sessão nova de handoff direto naquele agente/modelo. Erro aparece em vermelho com **Tentar de novo**. Sem aviso flutuante (só quando a ação vem do menu da sessão, que pode estar fora da sessão aberta). Se a sessão andar depois da compactação (mais de 1 min), volta para Compactar.
- **Sessão nova:** como o plugin não reescreve a sessão do runtime, compactar = continuar numa sessão nova com o histórico compactado. Cria o chat no mesmo projeto, dispositivo, runtime, modelo e pasta. A primeira mensagem é curta e limpa: manda arquivar a sessão anterior e ler o arquivo `.md` do handoff (conferindo o cabeçalho e as pendências), sem colar o histórico inteiro no chat. O Zeron pede aprovação para a permissão de enviar mensagens.
- **Sessão antiga arquivada sozinha:** o primeiro passo da sessão nova é arquivar a anterior com `zeron tool call archive_chat` (`peer: true`). A API de plugins não tem como arquivar chats, por isso quem faz é a sessão nova.
- **Pedir resumo de handoff ao agente** (só no menu do chat): alternativa com resumo escrito, gravado no mesmo armazenamento do plugin (`<id>-agente.md`). Custa um turno da sessão atual.
- **Zero consumo automático em segundo plano:** o Jev só é chamado sob demanda quando você clica em **Compactar com o Jev** (o julgamento automático `compact-adviser` a cada turno foi removido). O relógio do cache só faz `stat` (`mtime`, sem ler logs) nas sessões com cache ainda quente, e não dispara subprocessos quando tudo está ocioso.

## Pendências no handoff (porte do jev-belay)

Junto com a compactação, o plugin roda o algoritmo do [jev-belay](https://github.com/valentynkit/jev-belay) sobre a sessão inteira e põe uma seção **Pendências** entre o cabeçalho e o histórico.

- **Fatos, sem rede:** do log de cada runtime saem os pedidos do usuário, as falas do agente, as alterações de arquivo (Edit/Write no Claude Code, `FileChange` no Codex, `edit_file`/`write_file` no Antigravity) e os comandos com resultado. Dois cintos de regex do belay dizem o que foi verificação e se passou: o executor citado no comando (vitest, pytest, cargo, tsc…) e o resumo que ele imprime. Também contam o código de saída que o Codex e o Antigravity gravam e o `Exit code N` do Claude Code.
- **O Jev só onde falta prova:** só os pedidos com alteração que nenhuma verificação aprovada cobriu depois, mais o último pedido, vão ao Jev. É uma chamada com as quatro perguntas do belay: disse que terminou? disse que testou? testar faz sentido aqui? o resultado foi completo, parcial ou travado? A decisão é do código, com os limiares do original (0,70 medido; 0,5 e piso de 0,4 raciocinados). Custa ~US$ 0,00005 por pedido julgado.
- **O que aparece:**
  - arquivos de código alterados depois da última verificação aprovada (só quando testar faz sentido; `.md`/`.txt` ficam de fora);
  - verificação que falhou e não passou depois;
  - pedido dado como pronto sem prova ("disse que os testes passaram", citando a última verificação quando ela foi antes das últimas alterações);
  - último pedido parcial ou travado, citado nas palavras do próprio agente;
  - último pedido sem resposta.
- **O que não faz:** o Jev não escreve texto, então o plugin não inventa um resumo do que faltou. O que falta sai do log ou da fala do agente.
- **Ajustes em relação ao original** (todos com caso em `python3 tests/belay_test.py`, junto com as fixtures e os testes do original):
  - **Executor na posição de comando:** o belay procura o executor em qualquer ponto do comando. Aqui ele tem que abrir algum trecho, e o resumo impresso não vale quando o comando só lê arquivos (`tail teste.log`, `sed -n x.test.mjs`). Ferramenta de leitura (`Read`, `read_file`, `view_file`) nunca vale como verificação, mesmo com "Tests: 3 passed" no texto.
  - **Script de teste do projeto conta** (`python3 tests/x.py`, `node test/a.test.mjs`, `python -m unittest`), aprovado ou não pelo código de saída. Validação feita à mão (rodar o instalador, abrir a página) não conta: use **Comando de verificação próprio** para o regex do seu script.
  - **Edição por shell conta como alteração:** `sed -i`, `perl -pi`, `cat > arquivo`, `tee`, `git apply`, `apply_patch` e scripts Python/Node que gravam arquivo. O alvo sai do literal, da variável (`p = Path.home()/"x"`), de `p.parent/"x"`, de `os.path.join`, de `sys.argv` e dos argumentos das chamadas (`edit("src/a.ts", …)`), completado pela pasta onde o comando rodou (`cd`, ou o `cwd` que o Codex, o Claude e o Antigravity gravam). Caminho montado (f-string, `+`, `with_suffix`) não é chutado: vira "edição por shell, alvo não identificado em <pasta>".
  - **Fora do projeto não conta:** temporários (`/tmp`, scratchpad), memória do agente, `.handoff/`, a pasta `.tmp/` do projeto, `node_modules` e `*.log`.
  - **Transcript novo do Claude Code:** as linhas `api-request-blob` (cópia do pedido mandado à API) são ignoradas; antes, cada pedido com imagem virava dois.
- **Limite que fica:** verificação só é reconhecida por executor conhecido, script de teste do projeto ou o regex próprio. Por isso a seção diz "sem verificação **reconhecida**".

## Troca de runtime no meio do chat

O Zeron deixa trocar o runtime de um chat (ex.: Antigravity → Pi). O plugin confere o runtime atual a cada turno e ao abrir o painel (medição com mais de 10 min é refeita). Se o runtime mudou e o novo não tem leitor (ex.: OpenCode), a medição antiga, de outro log, é descartada. O painel diz "Este chat agora roda no OpenCode, que o plugin ainda não mede", e o botão de compactar fica indisponível. "Compactada há X" só aparece quando a última atividade do chat é conhecida.

## Acesso ao Jev
- Jev é o modelo de decisão da TypeSafe: devolve probabilidades, não escreve texto. Chamado pelo OpenRouter (`POST /api/alpha/decisions`, modelo `typesafe/jev-1.14`), a US$ 0,042 por milhão de tokens de entrada.
- Chave: Configurações → Plugins → Custo da Sessão → "Chave do OpenRouter". Cole e salve ali; vazia, vale `OPENROUTER_API_KEY` ou o arquivo `~/.config/session-cost/openrouter.key`. Ao lado do campo, o status diz qual está em uso (só os 4 últimos caracteres). Quando a compactação falha por chave, o painel mostra "Configurar a chave do OpenRouter", que abre essa página. Sem chave ou com "Usar o Jev" desligado, o aviso volta a depender só do custo e a compactação fica indisponível.
- Envia ao OpenRouter/TypeSafe a conversa encaixada no estado (textos abreviados, entradas de ferramenta, notas de resultado).

## Por que não usar a troca de runtime do Zeron
Ao trocar de runtime no mesmo chat, o Zeron reenvia as últimas mensagens cruas (até ~80 mil caracteres) e corta o começo da conversa, onde ficam o objetivo e as decisões. Não há resumo, e um plugin não consegue acionar essa troca.

## Preços usados (relativos à entrada do modelo)
- **Claude:**
  - Saída 5×.
  - Escrita no cache: 1,25× (5 min) ou 2× (1h).
  - Leitura do cache: 0,05× no Opus e Sonnet 5.5, 0,025× no Fable/Mythos, 0,1× nos demais.
- **Codex:**
  - Entrada sem cache 1×; com cache 0,1× (0,05× no Astra); saída 5×; sem cobrança de escrita.
  - GPT-6.2 Sol acima de 272k: entrada 2× e saída 1,5×.
- **Antigravity (Gemini):**
  - Entrada sem cache 1×; com cache 0,1×; saída 6× (o raciocínio conta como saída).
  - Gemini Pro acima de 200k: entrada 2× e saída 1,5×.
  - Lê a conversa em `~/.gemini/antigravity-acp/conversations/<id>.db` (somente leitura). O chat do Zeron chega pelo processo `antigravity` e pelo log dele, que cita o id da conversa.
  - Compactação é estimada: conta quando o contexto cai mais de 40% de uma chamada para a outra.
- **Pi (multi-provider):**
  - Sem cota nem preço por provider: o Pi troca de provider (assinatura do Codex, Vercel AI Gateway, plano da Alibaba…), então a fatia da semana não é calculada. Para a razão de custo por turno vale uma proporção genérica: entrada sem cache 1×, cache 0,1×, saída 5×.
  - Lê a sessão em `~/.pi/agent/sessions/<pasta>/<iso>_<sessionId>.jsonl` (somente leitura), seguindo o ramo ativo da árvore (`id`/`parentId`). O chat do Zeron chega pelo diário do Zeron (`~/.zeron/orgs/*/*/journals/<chat>.jsonl`, último `sessionStarted` com `harness: "pi"`).
  - Contexto = `input + cacheRead + cacheWrite` da última chamada sem erro; compactações = entradas `compaction` do ramo; janela pelo `contextWindow` em `~/.pi/agent/models-store.json` (ou `alibaba-plan-models.cache.json`).
  - A validade do cache não é conhecida: sem aviso de cache expirando.
  - Compactar com o Jev e as pendências do belay leem as mensagens, as chamadas `bash` (com `isError`) e as edições `edit`/`write`.

A fatia da cota semanal é calibrada pelo uso semanal que o Zeron lê das contas Claude e Antigravity e pelos `rate_limits` que o Codex grava no próprio log.

## O que os números mostram
- **Opus 5.5:** reler o contexto custa pouco. Uma sessão de 400k custa só ~1,3–1,5× por turno. Nesse caso o que pesa é o cache expirar, porque voltar regrava tudo.
- **Codex:** releitura mais cara e cota menor, então o custo por turno pesa mais.
- **Antigravity:** a releitura a 0,1× (0,2× no Pro acima de 200k) pesa mais que no Claude. Uma sessão de ~250k já custa 3–4× por turno, e o cache dura poucos minutos.

## Limites (Configurações → Plugins → Custo da Sessão)
- **Custo por turno:** amarelo a partir de 2×, vermelho a partir de 3×.
- **Cache:** vigia sessões com pelo menos 150k de contexto e avisa 10 min antes de expirar. O cache é do provedor: expira por inatividade e cada chamada o renova, então o tempo conta da última chamada. Quando a validade cabe inteira na janela de aviso (Antigravity ~5 min, Codex ~10 min), "expira em X" acenderia depois de todo turno: nesses o painel só mostra o tempo, em cor neutra, e avisa quando já expirou.
