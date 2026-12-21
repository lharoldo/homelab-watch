#!/bin/bash
# homelab-watch-ouvidos — os OUVIDOS: único leitor do getUpdates do bot.
# Fecha o ciclo humano da Lei 1: lê /aprovo ou /nega no grupo (NEGA sempre vence), casa com a
# PENDÊNCIA aberta pelas mãos e, se aprovada, executa, responde e limpa. Cron a cada minuto.
PATH=/usr/sbin:/usr/local/bin:/usr/bin:/sbin:/bin
exec 9>/run/homelab-watch-ouvidos.lock; flock -n 9 || exit 0
[ -r "${HW_ENV:-/etc/homelab-watch/.env}" ] && . "${HW_ENV:-/etc/homelab-watch/.env}"
LIB=${HW_LIB:-/usr/local/lib/homelab-watch}
. "$LIB/tg-notify.sh"
[ -n "${TG_TOKEN:-}" ] && [ -n "${TG_CHAT:-}" ] || exit 0
VAR=${HW_VAR:-/var/lib/homelab-watch}
PEND=$VAR/pendencia.json; OFFSET=$VAR/tg-offset; AUDIT=$VAR/ouvidos.log
mkdir -p "$VAR"; touch "$AUDIT"
audit(){ echo "[$(date '+%F %T')] $*" >> "$AUDIT"; }

off=$(cat "$OFFSET" 2>/dev/null); off=${off:-0}
resp=$(curl -s -m15 "https://api.telegram.org/bot$TG_TOKEN/getUpdates?offset=$off&timeout=1")
[ -z "$resp" ] && exit 0

# maior update_id + veredito (só mensagens do NOSSO grupo; nega vence)
read -r newoff vered < <(python3 - "$resp" "$TG_CHAT" "${TG_APROVADORES:-}" <<'PY' 2>/dev/null
import sys, json
try: d = json.loads(sys.argv[1])
except Exception: print("0 "); sys.exit()
chat = sys.argv[2]; mx = 0; ver = ""
aprov = {x.strip() for x in sys.argv[3].split(",") if x.strip()}   # ids de usuário que podem decidir
for u in d.get("result", []):
    mx = max(mx, u.get("update_id", 0))
    m = u.get("message", {})
    if str(m.get("chat", {}).get("id", "")) != chat: continue
    if aprov and str(m.get("from", {}).get("id", "")) not in aprov: continue
    t = (m.get("text", "") or "").strip().lower().split("@")[0]
    if t in ("/nega", "nega"): ver = "nega"
    elif t in ("/aprovo", "aprovo") and ver != "nega": ver = "aprovo"
print(mx, ver)
PY
)
[ -n "$newoff" ] && [ "$newoff" != 0 ] && echo $((newoff+1)) > "$OFFSET"   # não reprocessa
[ -z "$vered" ] && exit 0

[ ! -s "$PEND" ] && { audit "veredito '$vered' sem pendência aberta"; exit 0; }
CMD=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('cmd',''))" "$PEND" 2>/dev/null)
TIT=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('titulo',''))" "$PEND" 2>/dev/null)
[ -z "$CMD" ] && { rm -f "$PEND"; exit 0; }
TS=$(python3 -c "import json,sys;print(int(json.load(open(sys.argv[1])).get('ts',0)))" "$PEND" 2>/dev/null)
if [ $(( $(date +%s) - ${TS:-0} )) -gt "${PEND_TTL:-1800}" ]; then   # aprovação velha não vale
  audit "pendência vencida ($TIT), descartada"; tg_send "ℹ️ Pendência vencida, não executei: $TIT"; rm -f "$PEND"; exit 0; fi

if [ "$vered" = nega ]; then
  audit "NEGADO ($TIT): $CMD"; tg_send "ℹ️ Negado — não executei: $TIT"; rm -f "$PEND"; exit 0
fi
audit "APROVADO ($TIT) -> EXECUTA: $CMD"
if eval "$CMD" >/dev/null 2>&1; then tg_send "✅ Aprovado e executado: $TIT
\`$CMD\`"
else tg_send "❌ Aprovado, mas o comando falhou: $TIT
\`$CMD\`" P2; fi
rm -f "$PEND"
exit 0
