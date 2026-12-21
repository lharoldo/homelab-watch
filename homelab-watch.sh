#!/bin/bash
# homelab-watch — motor único de vigia + autocura do homelab.
#
# Registro declarativo em $REG/*.conf (um arquivo por app). Para cada app, três camadas:
#   (1) VIVO?   (2) FUNÇÃO real?   (3) RECURSO (disco)
# Anti-flap: uma falha só conta se repetir 2× seguidas.
# Política: cura segura (HEAL) → escala para o LLM (mãos/diagnóstico) → Telegram só na TRANSIÇÃO.
# Vigias do host Proxmox: carga · vzdump travado >2h · storage inactive · backup velho · patch.
#
# As 4 Leis (o portão que governa "agir sozinho" × "chamar o humano"):
#   L0 manter o homelab no ar · L1 não causar dano (nada irreversível sem OK humano)
#   L2 obedecer ao operador, exceto contra a L1 · L3 autopreservação (anti-loop, não corta o próprio acesso)
#
# Uso: homelab-watch.sh          -> DRY: imprime o que faria; NÃO age, NÃO alerta, NÃO grava estado
#      homelab-watch.sh --live   -> age de verdade (cura / escala / Telegram)
PATH=/usr/sbin:/usr/local/bin:/usr/bin:/sbin:/bin
ENV_FILE=${HW_ENV:-/etc/homelab-watch/.env}
[ -r "$ENV_FILE" ] && . "$ENV_FILE"
LIB=${HW_LIB:-/usr/local/lib/homelab-watch}
. "$LIB/tg-notify.sh"

REG=${HW_REG:-/etc/homelab-watch/apps}
VAR=${HW_VAR:-/var/lib/homelab-watch}
STATE=$VAR/watch.state
HEALS=$VAR/watch.heals
ESTADO=$VAR/estado.json            # o "corpo" que o portal lê
MAOS=/usr/local/bin/homelab-watch-maos.sh
RUNNER=/usr/local/bin/homelab-watch-escala.sh
BACKUP_CRIT=${BACKUP_CRIT:-}
BACKUP_DUMP=${BACKUP_DUMP:-/mnt/pve/nas-backup/dump}
STALE_DAYS=${STALE_DAYS:-2}
PATCH_HOSTS=${PATCH_HOSTS:-local}
UPD_SENTINEL=$VAR/last-update-ok   # tocado pelo script de update quando termina com rc=0
UPD_STALE_DAYS=3
UPD_CHECK=${UPD_CHECK:-0}                 # 1 = vigiar o updater (o script de update toca a sentinela)
SEC_CACHE=$VAR/sec-pending         # cache: não consulta o apt de todos os hosts a cada 10 min
SEC_TTL=21600
SEC_MAX=0

DRY=1; [ "${1:-}" = "--live" ] && DRY=0
export DRY
now=$(date +%s); mkdir -p "$VAR" "$REG"; touch "$STATE" "$HEALS"
APPJSON=""; HADPROB=0; HADHIGH=0; APP_SEEN=""

jsan(){ printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
log(){ echo "$@"; }
prio(){ case "$1" in critical) echo P1;; high) echo P2;; low) echo P4;; *) echo P3;; esac; }   # CRIT -> P1..P4
laststate(){ grep "^$1|" "$STATE" 2>/dev/null | head -1 | cut -d'|' -f2-; }
# setstate respeita o DRY. Lição: se a simulação gravasse estado, ela marcava o alarme como
# "já avisado" e a rodada LIVE seguinte ficava calada sobre um problema real.
setstate(){ if [ "$DRY" = 1 ]; then log "   [DRY estado] $1='${2:-}' (não gravado)"; return 0; fi
  grep -v "^$1|" "$STATE" > "$STATE.t" 2>/dev/null; [ -n "${2:-}" ] && echo "$1|$2" >> "$STATE.t"; mv "$STATE.t" "$STATE"; }
healcnt(){ awk -F'|' -v t="heal-$1" -v n="$now" '$1==t && (n-$2)<21600{c++} END{print c+0}' "$HEALS"; }
healmark(){ echo "heal-$1|$now" >> "$HEALS"; }
do_heal(){ local app="$1" cmd="$2"                     # L1, ramo reversível: age sozinho no baixo risco
  if [ "$DRY" = 1 ]; then log "   [DRY cura] rodaria: $cmd"; return 0; fi
  [ "$(healcnt "$app")" -ge 2 ] && return 1             # L3 anti-loop: no máximo 2 curas em 6h, depois escala
  healmark "$app"; eval "$cmd" >/dev/null 2>&1; return 0; }
do_escalate(){ local title="$1" ctx="$2"               # app com ACOES -> mãos (LLM escolhe + portão); sem ações -> diagnóstico
  if [ "$DRY" = 1 ]; then log "   [DRY escala LLM] $title ${ACOES:+(mãos escolheriam de: $ACOES)}"; return; fi
  local f; f=$(mktemp); printf '%s\n' "$ctx" > "$f"
  if [ -n "${ACOES:-}" ] && [ -x "$MAOS" ]; then "$MAOS" "$title" "$f" "$ACOES"
  else [ -x "$RUNNER" ] && "$RUNNER" "$title" "$f"; fi
  rm -f "$f"; }

# helpers
ct_running(){ pct status "$1" 2>/dev/null | grep -q running; }
ct_disk(){ timeout 8 pct exec "$1" -- df -P / 2>/dev/null | awk 'NR==2{gsub("%","",$5);print $5}'; }
confirm_fail(){ eval "$1" >/dev/null 2>&1 && return 1; sleep 5; eval "$1" >/dev/null 2>&1 && return 1; return 0; }  # anti-flap 2×
# "TRAVADO" = pct exec sem resposta em 30 s (2×). Com timeout curto, disco lento no host
# fazia um CT saudável parecer travado — alarme falso.

evaluate(){  # ecoa "chave|mensagem|ação"  (ação: heal | escalate | vazio)
  local prob="" key="" act=""
  case "$KIND" in
    ct)        # container LXC no Proxmox
      if confirm_fail "ct_running $ID"; then key="down"; prob="container PARADO"; act="${HEAL:+heal}"; act="${act:-escalate}"
      elif confirm_fail "timeout 30 pct exec $ID -- true"; then key="stuck"; prob="TRAVADO (não responde a comando)"; act="escalate"
      else
        if [[ "$RES" == *disk* ]]; then local d; d=$(ct_disk "$ID"); [ -n "$d" ] && [ "$d" -ge 90 ] && { key="disk"; prob="disco ${d}% cheio"; act=""; }; fi
        if [ -z "$key" ] && [ -n "$FUNC" ] && confirm_fail "timeout 20 $FUNC"; then key="func"; prob="VIVO mas FUNÇÃO travada (2×)"; act="${HEAL:+heal}"; act="${act:-escalate}"; fi
      fi ;;
    service)   # host:porta TCP + checagem funcional opcional
      local h p; h=${LIVE%:*}; p=${LIVE#*:}
      if confirm_fail "timeout 4 bash -c 'exec 3<>/dev/tcp/$h/$p'"; then key="down"; prob="porta $p fechada"; act="${HEAL:+heal}"; act="${act:-escalate}"
      elif [ -n "$FUNC" ] && confirm_fail "timeout 20 $FUNC"; then key="func"; prob="porta ok mas FUNÇÃO travada (2×)"; act="${HEAL:+heal}"; act="${act:-escalate}"; fi ;;
    ping)      # ICMP + checagem funcional opcional
      if confirm_fail "ping -c1 -W3 $LIVE"; then key="down"; prob="não responde a ping (2×)"; act="escalate"
      elif [ -n "$FUNC" ] && confirm_fail "timeout 20 $FUNC"; then key="func"; prob="vivo mas FUNÇÃO travada (2×)"; act="escalate"; fi ;;
    systemd)   # unit local (no host onde o vigia roda)
      if confirm_fail "systemctl is-active --quiet $ID"; then key="down"; prob="unit $ID inativa"; act="${HEAL:+heal}"; act="${act:-escalate}"
      elif [ -n "$FUNC" ] && confirm_fail "timeout 20 $FUNC"; then key="func"; prob="unit ativa mas FUNÇÃO travada (2×)"; act="${HEAL:+heal}"; act="${act:-escalate}"; fi ;;
  esac
  echo "${key}|${prob}|${act}"
}

log "=== homelab-watch ($([ "$DRY" = 1 ] && echo DRY || echo LIVE)) — $(date '+%F %T') ==="
shopt -s nullglob
for conf in "$REG"/*.conf; do
  NAME=; KIND=; ID=; LIVE=; FUNC=; RES=; HEAL=; CRIT=medium; ACOES=
  . "$conf"
  APP_SEEN="$APP_SEEN|$NAME|"; P=$(prio "$CRIT")
  r=$(evaluate); key=${r%%|*}; rest=${r#*|}; prob=${rest%%|*}; act=${rest#*|}
  last=$(laststate "$NAME")
  APPJSON="$APPJSON{\"nome\":\"$(jsan "$NAME")\",\"crit\":\"$CRIT\",\"status\":\"$([ -n "$key" ] && echo problem || echo ok)\",\"prob\":\"$(jsan "$prob")\"},"
  [ -n "$key" ] && { HADPROB=1; case "$CRIT" in high|critical) HADHIGH=1;; esac; }
  if [ -n "$key" ]; then
    log "• $NAME [$CRIT/$P]: $prob  → ação=${act:-alerta}"
    if [ "$key" != "$last" ]; then
      setstate "$NAME" "$key"
      if [ "$act" = "heal" ] && [ -n "$HEAL" ]; then
        if do_heal "$NAME" "$HEAL"; then tg_send "⚠️ [watch] $NAME — $prob → curei sozinho (\`$HEAL\`)." "$P"
        else tg_send "🔴 [watch] $NAME — $prob; já tentei curar 2× em 6h. Escalando para o LLM." "$P"; do_escalate "$NAME não cura ($prob)" "$NAME $prob; cura '$HEAL' falhou ou bateu no anti-loop"; fi
      else
        tg_send "🔴 [watch] $NAME — $prob." "$P"; do_escalate "$NAME: $prob" "app=$NAME crit=$CRIT prob=$prob"
      fi
    fi
  else
    log "• $NAME [$CRIT]: OK"
    [ -n "$last" ] && { setstate "$NAME" ""; tg_send "✅ [watch] $NAME normalizou."; }
  fi
done

# ===== AUTO-DESCOBERTA: todo CT rodando SEM .conf próprio ganha um vigia básico (travado/disco) =====
if command -v pct >/dev/null 2>&1; then
covered=" $(for c in "$REG"/*.conf; do ( . "$c"; [ "$KIND" = ct ] && echo "$ID" ); done | tr '\n' ' ') "
AUTO_SEEN=" "     # sondados nesta rodada (existe E está rodando)
AUTO_EXISTE=" "   # existe (a conf do CT está lá), mesmo parado
for f in /etc/pve/lxc/*.conf; do
  id=$(basename "$f" .conf); nm=$(awk -F': ' '/^hostname/{print $2}' "$f" 2>/dev/null); nm=${nm:-ct$id}
  AUTO_EXISTE="$AUTO_EXISTE$nm "
  ct_running "$id" || continue
  case "$covered" in *" $id "*) continue;; esac
  AUTO_SEEN="$AUTO_SEEN$nm "
  akey=""; aprob=""
  if confirm_fail "timeout 30 pct exec $id -- true"; then akey="stuck"; aprob="TRAVADO (não responde)"
  else ad=$(ct_disk "$id"); [ -n "$ad" ] && [ "$ad" -ge 90 ] && { akey="disk"; aprob="disco ${ad}% cheio"; }; fi
  alast=$(laststate "auto-$nm")
  if [ -n "$akey" ]; then
    log "• [auto] CT$id $nm: $aprob → escala"
    [ "$akey" != "$alast" ] && { setstate "auto-$nm" "$akey"; tg_send "🔴 [watch] [auto] CT$id ($nm): $aprob." P3; do_escalate "CT$id $nm: $aprob" "auto-descoberto; $aprob"; }
  else
    log "• [auto] CT$id $nm: OK"
    [ -n "$alast" ] && { setstate "auto-$nm" ""; tg_send "✅ [watch] [auto] CT$id ($nm) normalizou."; }
  fi
done
# Alarme fantasma: CT DESTRUÍDO enquanto estava "travado" nunca mais passa pelo laço acima,
# e o alarme ficaria preso para sempre. Mas CT que CAIU também não passa — encerrar esse
# alarme seria o vigia mascarando a falha que existe para achar. Só encerra se a conf sumiu.
for k in $(grep -o "^auto-[^|]*" "$STATE" 2>/dev/null); do
  nm=${k#auto-}
  case "$AUTO_SEEN" in *" $nm "*) continue;; esac
  case "$AUTO_EXISTE" in
    *" $nm "*) log "- [auto] $nm existe mas não está rodando — alarme MANTIDO"
               [ "$(laststate "$k")" != parado ] && { setstate "$k" parado; tg_send "🔴 [watch] [auto] $nm PAROU (a conf do CT ainda existe). Conferir." P3; }
               continue;;
  esac
  log "- [auto] $nm não existe mais → encerrando alarme"
  setstate "$k" ""; tg_send "ℹ️ [watch] [auto] $nm foi removido (conf do CT não existe mais). Alarme encerrado."
done
fi

# ===== HOST: carga sustentada (load15 > núcleos) =====
HL=$(awk '{print int($3)}' /proc/loadavg); HC=$(nproc); HLF=$(cut -d' ' -f3 /proc/loadavg)
if [ "$HL" -gt "$HC" ]; then
  log "• HOST: SOBRECARGA load15=$HLF cores=$HC"
  [ "$(laststate HOST)" != overload ] && { setstate HOST overload; tg_send "⚠️ [watch] host sobrecarregado (load15 $HLF / $HC núcleos)." P3; }
else
  log "• HOST: OK (load $HLF / $HC núcleos)"
  [ "$(laststate HOST)" = overload ] && { setstate HOST ""; tg_send "✅ [watch] host normalizou."; }
fi

# ===== vzdump travado > 2h =====
# Incidente real: um backup de CT com montagem FUSE travou o snapshot por ~18h segurando o lock
# global do vzdump — NENHUM outro backup rodou, e nada avisou.
stuck_vz=$(ps -eo etimes,args 2>/dev/null | awk '/[v]zdump / && $1>7200{print $0; exit}')
if [ -n "$stuck_vz" ]; then
  log "• BACKUP: vzdump TRAVADO >2h"
  if [ "$(laststate vzdump-stuck)" != stuck ]; then setstate vzdump-stuck stuck
    tg_send "🔴 [watch] vzdump TRAVADO >2h segurando o lock global — nenhum backup roda." P2
    ACOES="matar_vzdump|/usr/local/bin/kill-vzdump-travado.sh"; do_escalate "vzdump travado >2h" "$stuck_vz"; ACOES=
  fi
else
  log "• BACKUP: sem vzdump travado"
  [ "$(laststate vzdump-stuck)" = stuck ] && { setstate vzdump-stuck ""; tg_send "✅ [watch] vzdump destravado."; }
fi

# ===== storage inactive (NFS/CIFS caiu) — anti-flap: 1ª leitura silencia, 2ª seguida alerta =====
if command -v pvesm >/dev/null 2>&1; then
for s in $(pvesm status 2>/dev/null | awk 'NR>1 && $3=="inactive"{print $1}'); do
  log "• STORAGE $s: INACTIVE"
  case "$(laststate "stor-$s")" in
    inactive) ;;
    inactive1) setstate "stor-$s" inactive; tg_send "🔴 [watch] storage $s inativo há 2 leituras seguidas — montagem caiu?" P2; do_escalate "storage $s inactive" "pvesm status: $s inactive (2 leituras)" ;;
    *) setstate "stor-$s" inactive1; log "  (1ª leitura — confirma no próximo ciclo)" ;;
  esac
done
for s in $(grep '^stor-' "$STATE" 2>/dev/null | cut -d'|' -f1 | sed 's/^stor-//'); do
  # limpa se NÃO está mais inactive (ativo, desabilitado de propósito ou removido)
  pvesm status 2>/dev/null | awk -v s="$s" 'NR>1 && $1==s && $3=="inactive"{f=1} END{exit f}' && { prev=$(laststate "stor-$s"); setstate "stor-$s" ""; [ "$prev" = inactive ] && tg_send "✅ [watch] storage $s ativo de novo."; }
done
fi

# ===== backup velho (ou inexistente) dos CTs críticos =====
for id in $BACKUP_CRIT; do
  latest=$(ls -t "$BACKUP_DUMP"/vzdump-lxc-"$id"-*.tar.zst 2>/dev/null | head -1)
  # backup INEXISTENTE tem que gritar, não ser pulado (falha calada clássica)
  if [ -z "$latest" ]; then
    log "• BACKUP CT$id: NENHUM backup em $BACKUP_DUMP"
    [ "$(laststate "bkp-$id")" != missing ] && { setstate "bkp-$id" missing; HADPROB=1
      tg_send "🔴 [watch] CT$id é crítico mas não tem backup nenhum. Conferir o job diário." P2
      do_escalate "CT$id sem backup" "nada casou $BACKUP_DUMP/vzdump-lxc-$id-*.tar.zst"; }
    continue
  fi
  age=$(( (now - $(stat -c %Y "$latest" 2>/dev/null || echo "$now")) / 86400 ))
  if [ "$age" -ge "$STALE_DAYS" ]; then
    log "• BACKUP CT$id: VELHO ${age}d"
    [ "$(laststate "bkp-$id")" != stale ] && { setstate "bkp-$id" stale; tg_send "⚠️ [watch] backup do CT$id com ${age} dias (>= $STALE_DAYS)." P3; do_escalate "backup CT$id velho ${age}d" "último backup: $latest"; }
  else
    log "• BACKUP CT$id: ok (${age}d)"
    [ -n "$(laststate "bkp-$id")" ] && { setstate "bkp-$id" ""; tg_send "✅ [watch] backup do CT$id fresco de novo."; }
  fi
done

# ===== PATCH: (a) o updater está concluindo? (b) sobrou pendência de segurança? =====
# Lição: um updater "terminava com sucesso" havia meses sem atualizar nada, e o vigia nunca
# perguntava "há quanto tempo isto não toma patch".
if [ "$UPD_CHECK" = 1 ]; then
uage=999; [ -f "$UPD_SENTINEL" ] && uage=$(( (now - $(stat -c %Y "$UPD_SENTINEL")) / 86400 ))
if [ "$uage" -ge "$UPD_STALE_DAYS" ]; then
  log "• PATCH: updater sem sucesso há ${uage}d"
  [ "$(laststate patch-upd)" != stale ] && { setstate patch-upd stale; HADPROB=1
    tg_send "⚠️ [watch] updater sem concluir com sucesso há ${uage} dias." P3
    do_escalate "updater parado ${uage}d" "sentinela $UPD_SENTINEL com ${uage}d"; }
else
  log "• PATCH: updater ok (${uage}d)"
  [ "$(laststate patch-upd)" = stale ] && { setstate patch-upd ""; tg_send "✅ [watch] updater voltou a concluir."; }
fi
fi
sec_age=999999999; [ -f "$SEC_CACHE" ] && sec_age=$(( now - $(stat -c %Y "$SEC_CACHE") ))
if [ "$sec_age" -ge "$SEC_TTL" ]; then
  : > "$SEC_CACHE.t"
  for h in $PATCH_HOSTS; do
    if [ "$h" = local ]; then n=$(apt-get -s upgrade 2>/dev/null | grep -ci '^Inst .*security'); nm=$(hostname -s)
    else
      n=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "$h" "apt-get -s upgrade 2>/dev/null | grep -ci '^Inst .*security'" 2>/dev/null)
      nm=${h#*@}; [ -z "$n" ] && n=-1   # -1 = inalcançável (não alarma: host pode estar desligado)
    fi
    echo "$nm|$n" >> "$SEC_CACHE.t"
  done
  mv "$SEC_CACHE.t" "$SEC_CACHE"
fi
while IFS='|' read -r nm n; do
  [ -z "$nm" ] && continue
  [ "$n" = "-1" ] && { log "• PATCH $nm: inalcançável (pulado)"; continue; }
  if [ "$n" -gt "$SEC_MAX" ]; then
    log "• PATCH $nm: $n pacote(s) de segurança pendente(s)"
    [ "$(laststate "patch-$nm")" != pending ] && { setstate "patch-$nm" pending; HADPROB=1
      tg_send "⚠️ [watch] $nm com $n pacote(s) de SEGURANÇA pendente(s)." P3
      do_escalate "$nm com $n pendências de segurança" "apt-get -s upgrade contou $n"; }
  else
    log "• PATCH $nm: sem pendência de segurança"
    [ "$(laststate "patch-$nm")" = pending ] && { setstate "patch-$nm" ""; tg_send "✅ [watch] $nm sem pendência de segurança."; }
  fi
done < "$SEC_CACHE"

# ===== PODA: estado órfão =====
# Vigia aposentado (app removida do registro, CT fora do BACKUP_CRIT) não limpava a própria linha
# e deixava o painel amarelo para sempre com tudo ok.
for k in $(cut -d'|' -f1 "$STATE" 2>/dev/null | grep '^bkp-'); do
  case " $BACKUP_CRIT " in *" ${k#bkp-} "*) ;; *) log "• PODA: $k"; setstate "$k" "";; esac
done
while IFS= read -r k; do
  case "$k" in auto-*|stor-*|bkp-*|patch-*|HOST|vzdump-stuck) continue;; esac
  case "$APP_SEEN" in *"|$k|"*) ;; *) log "• PODA: '$k' (app fora do registro)"; setstate "$k" "";; esac
done < <(cut -d'|' -f1 "$STATE" 2>/dev/null)

# ===== emite o estado.json (o portal lê) =====
GERAL=ok; [ "$HADPROB" = 1 ] && GERAL=atencao; [ "$HADHIGH" = 1 ] && GERAL=critico
[ -s "$STATE" ] && GERAL="${GERAL/ok/atencao}"
VZ=$([ "$(laststate vzdump-stuck)" = stuck ] && echo true || echo false)
printf '{"ts":%s,"estado_geral":"%s","host":{"load15":"%s","cores":%s,"ok":%s},"backup":{"vzdump_travado":%s},"apps":[%s]}\n' \
  "$now" "$GERAL" "$HLF" "$HC" "$([ "$HL" -gt "$HC" ] && echo false || echo true)" "$VZ" "${APPJSON%,}" > "$ESTADO.t" && mv "$ESTADO.t" "$ESTADO"
log "=== fim (estado.json emitido) ==="
exit 0
