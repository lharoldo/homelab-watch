#!/bin/bash
# vpn-peer-watch.sh — vigia do servidor WireGuard que roda no roteador OpenWrt.
#
# Por que cada limiar:
#  CRITICO (2): interface sem a porta esperada ou com 0 peers = falha ESTRUTURAL (daemon morto,
#               config perdida num sysupgrade). Sempre alertar: sem isso o acesso remoto morre em silêncio.
#  AVISO   (1): servidor de pé, mas NENHUM peer com handshake em 24h. Sugere IP público novo,
#               DDNS dessincronizado ou firewall do provedor. Não é crítico: pode ser só desuso.
#  INCERTO (3): a sonda SSH falhou. Isso é cegueira da sonda, não VPN quebrada — tratar como
#               quebra daria alarme falso toda vez que o roteador estivesse ocupado.
#  Peer ocioso individual nunca alerta (de madrugada ninguém conecta).
#
# Saída: 1 linha (OK:/AVISO:/CRITICO:/INCERTO:) e exit 0/1/2/3.
# Dois apps do registro usam o mesmo script (um olha o rc 2, outro o rc 1) — daí o cache curto.
[ -r "${HW_ENV:-/etc/homelab-watch/.env}" ] && . "${HW_ENV:-/etc/homelab-watch/.env}"
ROUTER_SSH=${ROUTER_SSH:-root@192.168.1.1}
WG_IFACE=${WG_IFACE:-wg0}
WANT_PORT=${WG_PORT:-51820}
JANELA=86400
CACHE=/run/vpn-peer-watch.cache; CACHE_TTL=120

if [ -f "$CACHE" ]; then
  idade=$(( $(date +%s) - $(stat -c %Y "$CACHE" 2>/dev/null || echo 0) ))
  if [ "$idade" -ge 0 ] && [ "$idade" -lt "$CACHE_TTL" ]; then
    sed -n '1p' "$CACHE"                       # linha 1 = mensagem, linha 2 = exit
    rc=$(sed -n '2p' "$CACHE" | tr -dc 0-9); exit "${rc:-3}"
  fi
fi

# Chave SSH é o caminho preferido; senha (ROUTER_PASS) só se o roteador não aceitar chave.
SSH=(ssh -o StrictHostKeyChecking=accept-new -o ConnectTimeout=8)
[ -n "${ROUTER_PASS:-}" ] && SSH=(sshpass -e "${SSH[@]}") && export SSHPASS="$ROUTER_PASS" || SSH+=(-o BatchMode=yes)

# timeout DURO: o ConnectTimeout só cobre o aperto de mão; um dropbear travado penduraria o vigia.
# O `exit 0` remoto é de propósito: `wg show` de interface INEXISTENTE sai com rc=1, e isso seria
# lido como "sonda falhou" (INCERTO) — a VPN realmente morta jamais alertaria. O rc do ssh tem
# que refletir só o TRANSPORTE; o diagnóstico vem do conteúdo.
RAW=$(timeout 25 "${SSH[@]}" "$ROUTER_SSH" \
  "echo NOW:\$(date +%s); echo PORT:\$(wg show $WG_IFACE listen-port 2>/dev/null); echo HS:; wg show $WG_IFACE latest-handshakes 2>/dev/null; exit 0" 2>/dev/null)
RC=$?

resultado(){ printf '%s\n%s\n' "$1" "$2" > "$CACHE" 2>/dev/null; echo "$1"; exit "$2"; }

if [ "$RC" -ne 0 ] || ! echo "$RAW" | grep -q '^NOW:'; then
  echo "INCERTO: sonda SSH ao roteador falhou ou veio incompleta (rc=$RC)"; exit 3   # não vai pro cache
fi
# parsing direto, sem eval: os valores vêm de um host remoto
NOW=$(echo "$RAW"  | sed -n 's/^NOW://p'  | head -1)
PORT=$(echo "$RAW" | sed -n 's/^PORT://p' | head -1)
read -r TOTAL RECENTE < <(echo "$RAW" | sed -n '/^HS:/,$p' | tail -n +2 | awk -v now="$NOW" -v j="$JANELA" '
  NF>=2 { total++; hs=$2+0; if (hs>0 && (now-hs)<=j) recente++ } END { print total+0, recente+0 }')
case "$NOW" in ''|*[!0-9]*) echo "INCERTO: relógio do roteador ilegível"; exit 3;; esac

[ "$PORT" != "$WANT_PORT" ] || [ "$TOTAL" -eq 0 ] && resultado "CRITICO: $WG_IFACE fora do ar (porta='${PORT:-nenhuma}' esperada=$WANT_PORT, peers=$TOTAL)" 2
[ "$RECENTE" -eq 0 ] && resultado "AVISO: $WG_IFACE de pé com $TOTAL peers, mas 0 handshake em 24h" 1
resultado "OK: $WG_IFACE up, $TOTAL peers, $RECENTE com handshake <24h" 0
