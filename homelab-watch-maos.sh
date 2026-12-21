#!/bin/bash
# homelab-watch-maos — as MÃOS: autocura escolhida por um LLM, com um portão determinístico.
#
# O LLM recebe o problema + um CONJUNTO FECHADO de ações reversíveis (declarado no .conf do app)
# e escolhe UMA (ou "propor") com uma confiança. Quem decide se age é este portão, não o LLM:
#   ação do conjunto + confiança >= CONF_MIN + ARMADA + anti-loop ok  → EXECUTA   (L1, ramo reversível)
#   "propor" | fora do conjunto | confiança baixa                     → PROPÕE ao humano
#   comando com cara de crítico (apagar, firewall, VPN, rota, reboot de host...) → PENDÊNCIA: só com /aprovo
#   anti-loop (L3): a mesma ação no mesmo problema no máximo 1× a cada 3h.
# ENLUVADO por padrão: ARMADAS vazio = só registra "EXECUTARIA", não roda nada. Armar 1 a 1.
#
# Uso (chamado pelo homelab-watch):  homelab-watch-maos.sh "<título>" "<arquivo de contexto>" "<ACOES>"
#   ACOES = "id1|comando reversível 1 ;; id2|comando reversível 2"
PATH=/usr/sbin:/usr/local/bin:/usr/bin:/sbin:/bin
[ -r "${HW_ENV:-/etc/homelab-watch/.env}" ] && . "${HW_ENV:-/etc/homelab-watch/.env}"
LIB=${HW_LIB:-/usr/local/lib/homelab-watch}
. "$LIB/tg-notify.sh"; . "$LIB/llm.sh"
ARMADAS=${ARMADAS:-}
CONF_MIN=${CONF_MIN:-0.70}
VAR=${HW_VAR:-/var/lib/homelab-watch}
AUDIT=$VAR/maos.log; LOOP=$VAR/maos.loop; PEND=$VAR/pendencia.json
# defesa em profundidade: mesmo que apareça no conjunto, isto NUNCA roda sem OK humano
CRITICAS_RE='apagar|delete|rm |power.?cycle|desliga|firewall|iptables|nft|wg |wireguard|route|gateway|reboot.?host|shutdown|mkfs|format'
now=$(date +%s); mkdir -p "$VAR"; touch "$AUDIT" "$LOOP"
audit(){ echo "[$(date '+%F %T')] $*" >> "$AUDIT"; }
loopcnt(){ awk -F'|' -v k="$1" -v n="$now" '$1==k && (n-$2)<10800{c++} END{print c+0}' "$LOOP"; }
loopmark(){ echo "$1|$now" >> "$LOOP"; }
jesc(){ printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

TITULO="$1"; CTX=$(head -c 4000 "$2" 2>/dev/null); ACOES="$3"
[ -z "$ACOES" ] && { tg_send "⚠️ [mãos] $TITULO — sem conjunto de ações; fica com o humano." P3; exit 0; }

# monta o conjunto fechado: id -> comando
IDS=""; declare -A CMD=()
while IFS= read -r pair; do
  pair=$(echo "$pair" | sed 's/^ *//; s/ *$//'); [ -z "$pair" ] && continue
  id=${pair%%|*}; cmd=${pair#*|}; [ "$id" = "$pair" ] && continue
  CMD[$id]="$cmd"; IDS="$IDS $id"
done < <(echo "$ACOES" | sed 's/ *;; */\n/g')

# ===== o cérebro: o LLM escolhe UMA opção do conjunto + confiança =====
PROMPT="Você é o operador de plantão de um homelab. PROBLEMA: $TITULO
CONTEXTO: $CTX
As ações abaixo foram pré-aprovadas como SEGURAS e REVERSÍVEIS (um portão bloqueia o que for perigoso).
Se UMA delas resolve o problema, escolha-a. Use 'propor' só se nenhuma resolve ou se seria preciso algo destrutivo:
$(for id in $IDS; do echo "  - $id : ${CMD[$id]}"; done)
  - propor : nenhuma ação da lista resolve → humano
Responda em UMA linha, sem mais nada: acao=<id_ou_propor> confianca=<0.0-1.0>"
ESCOLHA=$(llm_ask "$PROMPT" 180 | grep -oE 'acao=[^ ]+ *confianca=[0-9.]+' | head -1)
ACAO=$(echo "$ESCOLHA" | grep -oE 'acao=[^ ]+' | cut -d= -f2)
CONF=$(echo "$ESCOLHA" | grep -oE 'confianca=[0-9.]+' | cut -d= -f2)
[ -z "$ACAO" ] && { audit "LLM sem resposta ($TITULO) -> propõe"; tg_send "⚠️ [mãos] $TITULO — LLM não respondeu; fica com o humano.
$(echo "$CTX" | head -c 800)" P3; exit 0; }

# ===== o portão (L1 / L3) =====
CMDSEL="${CMD[$ACAO]:-}"
if [ "$ACAO" = propor ] || [ -z "$CMDSEL" ]; then
  audit "PROPÕE ($TITULO): acao=$ACAO conf=$CONF"
  tg_send "⚠️ [mãos] LLM pede humano — $TITULO (acao=$ACAO conf=${CONF:-?})
$(echo "$CTX" | head -c 800)" P3; exit 0
fi
if echo "$CMDSEL" | grep -qiE "$CRITICAS_RE"; then
  audit "BLOQUEIO L1/L3 ($TITULO): $ACAO é crítica ($CMDSEL) -> pendência"
  printf '{"ts":%s,"titulo":"%s","acao":"%s","cmd":"%s"}\n' "$now" "$(jesc "$TITULO")" "$(jesc "$ACAO")" "$(jesc "$CMDSEL")" > "$PEND"
  tg_send "🔴 [mãos] o LLM escolheu uma ação CRÍTICA ($ACAO). Lei 1: preciso do seu OK.
\`$CMDSEL\`
$TITULO
Responda no grupo: /aprovo  ou  /nega" P2; exit 0
fi
if ! awk -v c="$CONF" -v m="$CONF_MIN" 'BEGIN{exit !(c+0>=m+0)}'; then
  audit "PROPÕE ($TITULO): confiança $CONF < $CONF_MIN em $ACAO"
  tg_send "⚠️ [mãos] $TITULO — LLM escolheu $ACAO com confiança baixa ($CONF); só proponho: \`$CMDSEL\`" P3; exit 0
fi
if [ "$(loopcnt "$ACAO-$TITULO")" -ge 1 ]; then
  audit "ANTI-LOOP ($TITULO): $ACAO já rodou há menos de 3h"
  tg_send "🔴 [mãos] $ACAO em '$TITULO' já foi tentada há menos de 3h e o problema voltou. Anti-loop: fica com o humano." P2; exit 0
fi

case " $ARMADAS " in
  *" $ACAO "*)
    loopmark "$ACAO-$TITULO"; audit "EXECUTA ($TITULO): $ACAO conf=$CONF -> $CMDSEL"
    if eval "$CMDSEL" >/dev/null 2>&1; then tg_send "✅ [mãos] curado — $TITULO
ação=$ACAO (conf $CONF): \`$CMDSEL\`"
    else tg_send "❌ [mãos] tentei curar $TITULO com $ACAO e o comando falhou: \`$CMDSEL\`" P2; fi ;;
  *)
    audit "LUVA ($TITULO): EXECUTARIA $ACAO conf=$CONF -> $CMDSEL"
    tg_send "ℹ️ [mãos/luva] $TITULO — o LLM escolheu $ACAO (conf $CONF). EXECUTARIA: \`$CMDSEL\` (não armada: incluir em ARMADAS quando aprovar)" ;;
esac
exit 0
