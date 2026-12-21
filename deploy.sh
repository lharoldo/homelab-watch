#!/bin/bash
# deploy.sh — instala tudo do repo nos lugares certos (idempotente). O repo é a fonte de verdade:
# o ci-pull.sh (cron) faz git pull e chama este deploy quando algo mudou.
# Uso manual: cd /opt/homelab-watch && sudo ./deploy.sh
set -e
D=$(cd "$(dirname "$0")" && pwd)
echo "== deploy homelab-watch (de $D) =="

# valida sintaxe ANTES de instalar (não sobe lixo para produção)
for s in "$D"/*.sh "$D"/acoes/*.sh "$D"/lib/*.sh "$D"/malha/*.sh; do bash -n "$s"; done
python3 -m py_compile "$D/portal/homelab-watch-portal.py"

install -d /usr/local/lib/homelab-watch /etc/homelab-watch/apps /var/lib/homelab-watch
install -m644 "$D"/lib/*.sh /usr/local/lib/homelab-watch/
for s in homelab-watch homelab-watch-maos homelab-watch-escala homelab-watch-ouvidos vpn-peer-watch; do
  install -m755 "$D/$s.sh" "/usr/local/bin/$s.sh"
done
install -m755 "$D"/acoes/*.sh /usr/local/bin/
install -m755 "$D/portal/homelab-watch-portal.py" /usr/local/bin/homelab-watch-portal.py
install -m644 "$D"/apps/*.conf /etc/homelab-watch/apps/

# segredos: o .env nunca vem do repo. Se ainda não existe, cria a partir do exemplo e avisa.
if [ ! -f /etc/homelab-watch/.env ]; then
  install -m600 "$D/.env.example" /etc/homelab-watch/.env
  echo "!! /etc/homelab-watch/.env criado a partir do exemplo — preencha TG_TOKEN, TG_CHAT e o LLM"
fi

install -m644 "$D"/cron/* /etc/cron.d/
install -m644 "$D/portal/homelab-watch-portal.service" /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now homelab-watch-portal >/dev/null 2>&1 || true
systemctl restart homelab-watch-portal
echo "== deploy OK $(date '+%F %T') · portal $(systemctl is-active homelab-watch-portal) =="
