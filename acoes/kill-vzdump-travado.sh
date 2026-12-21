#!/bin/bash
# kill-vzdump-travado — ação segura das mãos: mata SÓ o(s) /usr/bin/vzdump rodando há mais de 2h
# (o que segura o lock global de backup). Casa o binário exato para não matar processos vizinhos.
killed=0
for p in $(ps -eo pid,etimes,args 2>/dev/null | awk '$0 ~ /\/usr\/bin\/vzdump/ && $2>7200 {print $1}'); do
  kill -9 "$p" 2>/dev/null && killed=$((killed+1))
done
echo "kill-vzdump-travado: $killed processo(s) encerrado(s)"
exit 0   # 0 travados também é sucesso: não havia o que curar
