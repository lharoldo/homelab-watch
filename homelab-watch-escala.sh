#!/bin/bash
# homelab-watch-escala — plantão: app SEM ações declaradas → o LLM diagnostica e PROPÕE (texto).
# O vigia já coletou o contexto; o LLM só raciocina. A ação fica com o humano (L1).
# Teto de escaladas por hora/dia: pega LOOP de escalada (um bug que escala a cada ciclo).
# Status: homelab-watch-escala.sh --status
PATH=/usr/sbin:/usr/local/bin:/usr/bin:/bin
[ -r "${HW_ENV:-/etc/homelab-watch/.env}" ] && . "${HW_ENV:-/etc/homelab-watch/.env}"
LIB=${HW_LIB:-/usr/local/lib/homelab-watch}
. "$LIB/tg-notify.sh"; . "$LIB/llm.sh"
VAR=${HW_VAR:-/var/lib/homelab-watch}
LEDGER=$VAR/escaladas.log
RESPLOG=$VAR/llm-respostas.log     # o raciocínio fica auditável (não só no Telegram, truncado)
MAX_1H=4; MAX_1D=15
now=$(date +%s); mkdir -p "$VAR"; [ -f "$LEDGER" ] || : > "$LEDGER"
cntwin(){ awk -v s="$((now-$1))" '$1>=s{c++} END{print c+0}' "$LEDGER" 2>/dev/null; }
n1h=$(cntwin 3600); n1d=$(cntwin 86400)
[ "${1:-}" = "--status" ] && { echo "escaladas: ${n1h}/h (máx $MAX_1H) · ${n1d}/dia (máx $MAX_1D)"; exit 0; }

TITULO="$1"; CTX=$(head -c 6000 "$2" 2>/dev/null)
if [ "$n1h" -ge "$MAX_1H" ] || [ "$n1d" -ge "$MAX_1D" ]; then
  tg_send "⚠️ [escala] '$TITULO' suprimida (teto ${n1h}/h, ${n1d}/dia). Provável loop de escalada." P3; exit 0
fi
echo "$now $TITULO" >> "$LEDGER"

PROMPT="Você é o engenheiro de plantão de um homelab (Proxmox, containers LXC, NAS de backup, roteadores OpenWrt).
O vigia automático escalou isto porque NÃO resolveu sozinho. Diagnostique a causa PROVÁVEL e proponha a AÇÃO
MAIS SEGURA (1 a 3 passos), em português e curto. Se a ação for destrutiva ou arriscada (reboot de host, apagar
dado, firewall/VPN/rota), diga que precisa de aprovação humana. NÃO execute nada.

== $TITULO ==
$CTX"
OUT=$(llm_ask "$PROMPT" 220)
if [ -n "$OUT" ]; then
  # grava antes de mandar: se o Telegram falhar, o raciocínio não se perde (cap de 2 MB)
  [ -f "$RESPLOG" ] && [ "$(stat -c %s "$RESPLOG")" -gt 2097152 ] && tail -c 1048576 "$RESPLOG" > "$RESPLOG.t" && mv "$RESPLOG.t" "$RESPLOG"
  { echo "===== $(date '+%F %T') | $TITULO"; printf '%s\n\n' "$OUT"; } >> "$RESPLOG"
  tg_send "ℹ️ [escala/LLM] $TITULO:

$(printf '%s' "$OUT" | head -c 3200)

— proposta; a ação precisa do seu OK (escaladas ${n1h}/h ${n1d}/dia)"
  exit 0
fi
tg_send "🔴 [escala] LLM indisponível — $TITULO
$(printf '%s' "$CTX" | head -c 1500)" P2
exit 0
