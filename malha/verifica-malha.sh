#!/bin/bash
# verifica-malha.sh — confere a malha de VPN WireGuard (site-to-site) contra um mapa único.
# Nasceu de um incidente: uma impressora de outro site ficou inalcançável porque UM ponto do
# caminho não conhecia a rede de destino — e ninguém sabia até alguém tentar usar.
#
#   verifica-malha.sh        confere e avisa no Telegram só quando algo MUDA (quebrou / voltou)
#   verifica-malha.sh -v     mostra tudo na tela, sem Telegram
#
# Camada 1 — CONFIGURAÇÃO: cada ponto conhece todas as redes que o mapa exige (pontos.conf).
# Camada 2 — CAMINHO REAL: ping de cada lado para cada lado, com origem na LAN de quem testa
#            (caminhos.conf) — prova ida E volta.
# Mapa: redes.conf. Os três arquivos ficam ao lado do script (ver os *.example).
set -uo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERBOSO=false; [ "${1:-}" = "-v" ] && VERBOSO=true
[ -r "${HW_ENV:-/etc/homelab-watch/.env}" ] && . "${HW_ENV:-/etc/homelab-watch/.env}"
TG_STATE=/var/lib/tg-notify/verifica-malha.state
. "${HW_LIB:-$DIR/../lib}/tg-notify.sh"
$VERBOSO && export DRY=1     # -v nunca manda Telegram nem grava estado

for f in redes pontos caminhos; do
  [ -r "$DIR/$f.conf" ] || { echo "falta $DIR/$f.conf (copie de $f.conf.example)"; exit 2; }
done
conf(){ grep -vE '^\s*(#|$)' "$DIR/$1.conf"; }
PRINCIPAL=$(conf redes | head -1 | cut -d'|' -f1)

SSHO=(-o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o LogLevel=ERROR)
remoto(){ timeout 40 ssh -n "${SSHO[@]}" "$1" "$2" 2>/dev/null; }   # remoto <user@host> <comando>
redes(){ local l; for l in "$@"; do conf redes | awk -F'|' -v l="$l" '$1==l {print $2}'; done | tr ' ' '\n' | grep .; }
alvo(){ conf redes | awk -F'|' -v l="$1" '$1==l {print $3}'; }

FALHAS=(); OKS=0
marca(){ # marca <chave> <ok:1|0> <descrição do problema>
  local chave="$1" ruim=$(( 1 - $2 )) desc="$3" cl=P3
  case "$chave" in *"$PRINCIPAL"*) cl=P2;; esac
  if [ "$ruim" = 1 ]; then FALHAS+=("$desc"); $VERBOSO && echo "  ❌ $desc"
  else OKS=$((OKS+1)); $VERBOSO && echo "  ✅ $chave"; fi
  $VERBOSO || tg_edge "$chave" "$ruim" "🔴 [malha] $desc" "✅ [malha] normalizou: $chave" "$cl"
}

$VERBOSO && echo "━━ Camada 1 — configuração"
while IFS='|' read -r ponto acesso cmd lados; do
  tem=$(remoto "$acesso" "$cmd")
  # saída vazia = não consegui ENTRAR no ponto (ssh caiu, reboot) — não é "perdeu as rotas"
  if [ -z "$(echo "$tem" | tr -d ' \n')" ]; then marca "cfg:$ponto" 0 "$ponto inacessível (não deu para ler a config)"; continue; fi
  # shellcheck disable=SC2086
  falta=$(redes $lados | while read -r r; do echo "$tem" | tr ' ,' '\n\n' | grep -qxF "$r" || echo "$r"; done | tr '\n' ' ')
  marca "cfg:$ponto" "$([ -z "$falta" ] && echo 1 || echo 0)" "$ponto não conhece: $falta"
done < <(conf pontos)

$VERBOSO && echo "━━ Camada 2 — caminho real (origem na LAN de quem testa)"
while IFS='|' read -r de acesso origem destinos; do
  for para in $destinos; do
    ip=$(alvo "$para"); [ -z "$ip" ] && { echo "lado '$para' sem alvo em redes.conf"; continue; }
    if remoto "$acesso" "ping -c2 -W3 -I $origem $ip >/dev/null 2>&1 && echo ok" | grep -q ok; then r=1; else r=0; fi
    marca "rota:$de→$para" "$r" "$de ($origem) não chega em $para ($ip)"
  done
done < <(conf caminhos)

if $VERBOSO; then
  echo; [ ${#FALHAS[@]} -eq 0 ] && echo "✅ malha inteira OK ($OKS verificações)" \
    || { echo "❌ ${#FALHAS[@]} problema(s):"; printf '   - %s\n' "${FALHAS[@]}"; }
fi
logger -t verifica-malha "ok=$OKS falhas=${#FALHAS[@]}"
[ ${#FALHAS[@]} -eq 0 ]
