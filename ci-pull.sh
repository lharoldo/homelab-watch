#!/bin/bash
# ci-pull.sh — CI/CD por pull: puxa o repo e re-deploya quando chega commit novo na main.
# Cron a cada 15 min no host. O repo (Forgejo/Gitea/GitHub) é a fonte de verdade.
REPO=${HW_REPO:-/opt/homelab-watch}
LOG=/var/lib/homelab-watch/deploy.log
mkdir -p /var/lib/homelab-watch
cd "$REPO" 2>/dev/null || { echo "[$(date '+%F %T')] clone ausente em $REPO" >> "$LOG"; exit 1; }
before=$(git rev-parse HEAD 2>/dev/null)

# Produção segue a MAIN, explicitamente. Um `git pull` seco segue a branch em que o clone estiver;
# um checkout esquecido faria código não revisado chegar à produção pelo cron.
ATUAL=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
if [ "$ATUAL" != main ]; then
  echo "[$(date '+%F %T')] CI ABORTADO: clone em '$ATUAL', não em 'main'." >> "$LOG"; exit 0
fi
# Falha de pull não pode ser silenciosa: senão a produção congela no último commit e ninguém sabe.
if ! git pull -q --ff-only origin main 2>>"$LOG"; then
  echo "[$(date '+%F %T')] CI-FALHOU: pull --ff-only falhou. Produção congelada em $before." >> "$LOG"; exit 0
fi
after=$(git rev-parse HEAD)
[ "$before" = "$after" ] && exit 0
echo "[$(date '+%F %T')] CI: $before -> $after -> deploy" >> "$LOG"
/bin/bash "$REPO/deploy.sh" >> "$LOG" 2>&1 || echo "[$(date '+%F %T')] CI-FALHOU: deploy de $after falhou" >> "$LOG"
