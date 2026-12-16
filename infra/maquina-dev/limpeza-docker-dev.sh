#!/bin/bash
# Limpeza do Docker da máquina de desenvolvimento srv-evo-build-01 (timer de usuário do systemd, diário 04:30).
# Retenção: skills/higiene-e-retencao/references/retencao-e-limpeza.md (nexthop-dev-standards), decidida em 16/12/2026.
# Só o seguro sai sozinho:
#   - imagem sem tag (dangling);
#   - build cache sem uso há 30 dias, e o que passar de 20 GB (o compartilhado com imagem só sai com a imagem);
#   - container parado há 30 dias sem nada na camada gravável (docker rm sem -v: o volume fica).
# O resto (imagem com tag sem container, volume sem container) vai para o arquivo de pendências, para decisão humana.
set -uo pipefail
DIAS="${DIAS:-30}"
CACHE_MAX="${CACHE_MAX:-20GB}"
ESTADO_DIR="${ESTADO_DIR:-$HOME/.local/state/limpeza-docker-dev}"
LOG="$ESTADO_DIR/limpeza.log"
PENDENTES="$ESTADO_DIR/pendentes.txt"
mkdir -p "$ESTADO_DIR"

reg() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; }
disco() { df -h --output=size,used,avail,pcent / | tail -1 | tr -s ' '; }

reg "início: $(disco)"
docker system df >>"$LOG" 2>&1
docker image prune -f 2>&1 | tail -1 | sed 's/^/  imagens sem tag: /' >>"$LOG"
docker builder prune -af --filter "until=$((DIAS * 24))h" 2>&1 | tail -1 | sed 's/^/  build cache 30 dias: /' >>"$LOG"
docker builder prune -af --max-used-space "$CACHE_MAX" 2>&1 | tail -1 | sed "s/^/  build cache acima de $CACHE_MAX: /" >>"$LOG"

limite=$(($(date +%s) - DIAS * 86400))
n=0
for id in $(docker ps -aq --filter status=exited --filter status=dead); do
  read -r rw fim nome < <(docker inspect --size -f '{{.SizeRw}} {{.State.FinishedAt}} {{.Name}}' "$id")
  fim_s=$(date -d "$fim" +%s 2>/dev/null || echo "$(date +%s)")
  if [[ $rw == 0 ]] && ((fim_s > 0 && fim_s < limite)); then
    docker rm "$id" >/dev/null && { reg "  container apagado ${nome#/} (parado desde ${fim:0:10}, camada gravável vazia)"; n=$((n + 1)); }
  fi
done
reg "  containers parados há $DIAS dias sem dado: $n apagados"

{
  echo "# Pendências de decisão humana — $(date '+%Y-%m-%d %H:%M') — $(hostname -s)"
  echo
  echo "## Imagens com tag sem nenhum container (podem ser de stack parado)"
  usadas=$(docker ps -aq | xargs -r docker inspect -f '{{.Image}}' | sort -u)
  docker images --no-trunc --format '{{.ID}}|{{.Repository}}:{{.Tag}}|{{.Size}}|{{.CreatedSince}}' |
    grep -v '<none>:<none>' | while IFS='|' read -r iid nome tam idade; do
      grep -qx "$iid" <<<"$usadas" || echo "$nome  $tam  criada $idade"
    done
  echo
  echo "## Volumes sem container (podem ser banco de projeto parado)"
  docker volume ls -qf dangling=true | while read -r v; do
    echo "$v  criado $(docker volume inspect -f '{{.CreatedAt}}' "$v" | cut -c1-10)"
  done
  echo
  echo "## Containers parados que ficam (menos de $DIAS dias ou com dado na camada gravável)"
  docker ps -a --filter status=exited --filter status=dead --format '{{.Names}}  {{.Status}}  {{.Size}}'
} >"$PENDENTES" 2>&1
reg "  pendências em $PENDENTES"

reg "fim: $(disco)"
docker system df >>"$LOG" 2>&1
tail -n 5000 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
