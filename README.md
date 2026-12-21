# homelab-watch

Vigia de homelab que testa os serviços, tenta consertar sozinho o que é seguro, pede ajuda a um
LLM quando não sabe o que fazer e avisa no Telegram com prioridade P1–P4.

> *if it isn't monitored, it isn't in production*

Tudo em Bash + um portal em Python puro (stdlib). Roda num host Proxmox via cron, sem agente,
sem banco de dados, sem container.

## O problema

Num homelab, o pior tipo de falha é a que fica calada: o backup que trava e segura o lock de todos
os outros, o túnel VPN que perde uma rota e só quebra a volta dos pacotes, o updater que diz
"concluído" sem ter atualizado nada. Ping verde não prova que o serviço funciona. E um vigia que
grita a cada 10 minutos é tão inútil quanto um que nunca grita.

O homelab-watch responde três perguntas por serviço e só abre a boca quando o estado **muda**:

1. **Está vivo?** (ping, porta TCP, container rodando, unit ativa)
2. **Está funcionando?** (o DNS resolve, a página responde, o broker entrega mensagem)
3. **Tem recurso?** (disco abaixo de 90%)

## Arquitetura

```mermaid
flowchart LR
    cron([cron */10]) --> W[homelab-watch.sh<br/>SENTE]
    W -->|apps/*.conf| C{falhou 2x?}
    C -- não --> OK[estado ok]
    C -- sim, tem HEAL --> H[cura segura<br/>máx 2x em 6h]
    C -- sim, tem ACOES --> M[homelab-watch-maos.sh<br/>LLM escolhe + PORTÃO]
    C -- sim, sem ações --> E[homelab-watch-escala.sh<br/>LLM diagnostica]
    M -- reversível, confiante, armada --> X[executa]
    M -- crítica --> PD[(pendencia.json)]
    PD --> O[homelab-watch-ouvidos.sh<br/>/aprovo · /nega]
    W --> J[(estado.json)] --> PT[portal :8770]
    W & M & E & O --> TG[[Telegram P1–P4]]
```

| Peça | Papel |
|---|---|
| `homelab-watch.sh` | **Sente.** Lê o registro `apps/*.conf`, roda as 3 camadas com anti-flap (2 falhas seguidas), cura, escala, emite `estado.json`. Também vigia o host Proxmox: carga, vzdump travado, storage inativo, backup velho, patches de segurança pendentes, e descobre sozinho todo container sem `.conf`. |
| `homelab-watch-maos.sh` | **Mãos.** O LLM recebe o problema e um conjunto **fechado** de ações reversíveis e escolhe uma, com uma confiança. Quem decide se executa é um portão determinístico. |
| `homelab-watch-escala.sh` | **Plantão.** App sem ações declaradas: o LLM só diagnostica e propõe, em texto. Teto de 4 escaladas/h e 15/dia contra loop. |
| `homelab-watch-ouvidos.sh` | **Ouvidos.** Lê `/aprovo` e `/nega` no grupo do Telegram e executa (ou descarta) a pendência crítica. `nega` sempre vence. |
| `portal/` | Painel web read-only que lê o `estado.json` a cada 5 s. |
| `vpn-peer-watch.sh` | Sonda o WireGuard do roteador OpenWrt: porta, peers, último handshake. |
| `malha/` | Auditoria da malha VPN site-to-site contra um mapa único (ver abaixo). |
| `lib/` | `tg-notify.sh` (veredito + prioridade + envio só na transição) e `llm.sh` (qualquer LLM). |
| `deploy.sh` · `ci-pull.sh` | CI/CD por pull: o repo é a fonte de verdade, o host puxa a `main` e se reinstala. |

### O portão: quando a máquina age sozinha

O LLM nunca executa nada. Ele escolhe, e um código de 20 linhas decide, seguindo quatro regras
(as "4 Leis", adaptadas de Asimov):

- **L0**: manter o homelab no ar. Deixar cair por omissão também conta como falha.
- **L1**: não causar dano. Reversível e de baixo risco pode rodar sozinho. Irreversível ou crítico
  (apagar dado, firewall, VPN, rota, reboot de host) vira **pendência** e espera o humano.
- **L2**: obedecer ao operador, exceto contra a L1.
- **L3**: autopreservação. Anti-loop (a mesma ação no mesmo problema no máximo 1× a cada 3 h),
  e nunca cortar o próprio acesso.

```
LLM: acao=X confianca=0.9
  │
  ├─ X = "propor" ou fora do conjunto ............ PROPÕE ao humano
  ├─ comando casa com apagar|firewall|wg|route… .. PENDÊNCIA → /aprovo · /nega
  ├─ confiança < CONF_MIN (0.70) ................. PROPÕE
  ├─ já rodou há < 3 h ........................... anti-loop → humano
  ├─ X não está em ARMADAS ....................... LUVA: registra "EXECUTARIA", não roda
  └─ senão ....................................... EXECUTA e reporta
```

A defesa é em profundidade: mesmo que alguém declare uma ação perigosa no `.conf`, a regex de
ações críticas a barra. E tudo começa **enluvado** (`ARMADAS=""`): cada ação é armada uma a uma,
depois de ver no log que o LLM a escolheria nas horas certas.

## Registro de apps (`apps/*.conf`)

Um arquivo por serviço, em sintaxe de shell (é carregado com `source`):

| Campo | Obrigatório | Significado |
|---|---|---|
| `NAME` | sim | Nome que aparece no alerta e no portal. |
| `KIND` | sim | `ping` · `service` (host:porta TCP) · `systemd` (unit local) · `ct` (container LXC no Proxmox). |
| `LIVE` | ping/service | IP (`ping`) ou `host:porta` (`service`). |
| `ID` | systemd/ct | Nome da unit ou ID do container. |
| `FUNC` | não | Comando que prova que o serviço **funciona**; roda dentro de `timeout 20`. Encadeie com `&&`. |
| `RES` | não | `disk` = alerta com disco ≥ 90% (só `ct`). |
| `HEAL` | não | Cura imediata e segura, sem LLM. No máximo 2× em 6 h; depois escala. |
| `CRIT` | não | `critical` → P1 · `high` → P2 · `medium` (padrão) → P3 · `low` → P4. |
| `ACOES` | não | Conjunto fechado para o LLM: `"id1\|cmd1 ;; id2\|cmd2"`. Só executa o que estiver em `ARMADAS`. |

Exemplos em [`apps/`](apps): HTTP (`web-app.conf`), DNS com ping + resolução (`dns.conf`),
MQTT (`mqtt-broker.conf`) e unit systemd com cura automática (`nginx.conf`).

## Como usar

```bash
git clone <este repo> /opt/homelab-watch
cd /opt/homelab-watch
$EDITOR apps/*.conf                   # troque os exemplos pelos seus serviços
sudo ./deploy.sh                     # instala em /usr/local, cria /etc/homelab-watch/.env (chmod 600)
sudo nano /etc/homelab-watch/.env    # TG_TOKEN, TG_CHAT, LLM_API_URL/LLM_MODEL ou LLM_CMD

sudo homelab-watch.sh                # DRY: mostra o que faria, sem agir, alertar nem gravar estado
sudo homelab-watch.sh --live         # o que o cron roda a cada 10 min
homelab-watch-escala.sh --status     # consumo de escaladas
```

O LLM pode ser local (Ollama, llama.cpp, vLLM, via API compatível com OpenAI) ou na nuvem. Para
este uso um modelo de 7–9 B parâmetros dá conta: a tarefa é escolher uma opção numa lista curta.

Dependências: `bash`, `curl`, `python3`, `iputils-ping`; opcionais `dig`, `mosquitto-clients`,
`sshpass` (só se o roteador não aceitar chave SSH). Os vigias de Proxmox (`ct`, vzdump, storage)
se desligam sozinhos fora de um host Proxmox.

## Exemplos de saída

DRY no terminal:

```
=== homelab-watch (DRY) — 2026-12-21 09:20:33 ===
• DNS da casa [critical]: OK
• Wiki interna (HTTP) [high/P2]: porta 8080 fechada  → ação=escalate
   [DRY Telegram] P2 🔴 [watch] Wiki interna (HTTP) — porta 8080 fechada.
   [DRY escala LLM] Wiki interna (HTTP): porta 8080 fechada (mãos escolheriam de: reiniciar_wiki|...)
• nginx (proxy reverso) [medium/P3]: unit nginx inativa  → ação=heal
   [DRY cura] rodaria: systemctl restart nginx
• HOST: OK (load 0.79 / 4 núcleos)
• BACKUP: sem vzdump travado
=== fim (estado.json emitido) ===
```

No Telegram (prioridade + veredito no começo, para ler de relance):

```
P2 🔴 [watch] vzdump TRAVADO >2h segurando o lock global — nenhum backup roda.
P4 ℹ️ [mãos/luva] vzdump travado >2h — o LLM escolheu matar_vzdump (conf 0.92). EXECUTARIA: `kill-vzdump-travado.sh`
P2 🔴 [mãos] o LLM escolheu uma ação CRÍTICA (reboot_ct). Lei 1: preciso do seu OK.
   Responda no grupo: /aprovo  ou  /nega
P4 ✅ Aprovado e executado: CT104 travado
P3 🔴 [malha] escritorio (LAN do escritório) não chega em sitio (alvo do sítio)
P4 ✅ [malha] normalizou: rota:escritorio→sitio
```

## Malha VPN (`malha/`)

Em WireGuard, o `allowed-ips` é **rota e filtro de origem** ao mesmo tempo. Se uma rede falta em
qualquer ponto do caminho, a ida passa e a volta morre, sem erro em lugar nenhum. O
`verifica-malha.sh` compara a malha real com um mapa único:

```
   casa ───wg─── sitio            redes.conf     lado | redes | alvo sempre ligado
     │  ╲                         pontos.conf    ponto | ssh | comando que lista redes | lados exigidos
     │   ╲wg                      caminhos.conf  de | ssh | IP de origem (LAN) | destinos
     wg   escritorio
```

- **Camada 1 (configuração):** cada ponto conhece todas as redes que o mapa exige?
- **Camada 2 (caminho real):** ping de cada lado para cada lado, com **origem na LAN** de quem
  testa. O IP do túnel como origem provaria só meio caminho.

`verifica-malha.sh -v` mostra tudo na tela; sem `-v` (cron a cada 30 min) avisa só quando uma
verificação quebra ou volta. Rede nova entra primeiro no `redes.conf`, e o script passa a acusar
todo ponto que ainda não a conhece.

## Lições aprendidas

Cada uma dessas virou uma linha de código depois de um incidente real:

- **Backup travado é silencioso.** Um snapshot de container com montagem FUSE travou o vzdump por
  ~18 h segurando o lock global, e nenhum outro backup rodou. Daí o vigia de "vzdump > 2 h" e a ação
  `matar_vzdump`, que casa só o binário exato.
- **Backup inexistente tem que gritar.** O primeiro código fazia `continue` quando não achava
  nenhum arquivo, e um CT crítico sem backup nenhum aparecia como OK.
- **Simulação não pode gravar estado.** O modo DRY marcava alarmes como "já avisado", e a rodada
  real seguinte ficava calada sobre um problema de verdade.
- **Alarme fantasma × falha mascarada.** CT destruído deixava um alarme eterno. Mas encerrar o
  alarme de todo CT "não visto" esconderia um CT que caiu. A regra ficou: só encerra se a
  configuração do CT sumiu.
- **Sonda cega não é serviço quebrado.** Se o SSH até o roteador falha, o resultado é INCERTO, não
  CRÍTICO. E o `exit 0` no comando remoto existe porque `wg show` de interface inexistente sai com
  erro, o que fazia a VPN realmente morta ser lida como "sonda falhou".
- **Uma leitura não é tendência.** Storage CIFS "soluça" por segundos; anti-flap de 2 leituras
  antes de acordar alguém.
- **"Concluído" não quer dizer atualizado.** Um updater retornava sucesso havia meses. O vigia
  passou a cobrar a sentinela de sucesso e a contar pacotes de segurança pendentes por host.
- **Produção segue a `main`, explicitamente.** O `ci-pull.sh` recusa deploy se o clone estiver em
  outra branch e registra quando o pull falha, para a produção não congelar sem ninguém saber.
- **IA com rédea curta.** O LLM é bom para escolher entre opções e explicar um contexto, e não
  deveria ter um shell. Conjunto fechado + portão determinístico + luva por padrão + anti-loop.

## Licença

MIT. Veja [LICENSE](LICENSE).

## Segurança (resumo)
- `/aprovo` e `/nega` só valem de quem estiver em `TG_APROVADORES`, com o comando exato, e a pendência vence em `PEND_TTL` (30 min).
- As "mãos" só executam ações de uma lista fechada; ações críticas sempre viram pendência para um humano.
- O portal escuta em `127.0.0.1` por padrão (`PORTAL_HOST`); para a rede, ponha atrás de um proxy com autenticação.
