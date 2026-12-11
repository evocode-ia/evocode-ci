#!/bin/bash
# Limpeza automática do runner shell do GitLab no macOS (mac-evo-build-01).
# Roda todo dia pelo LaunchAgent cloud.evocode.gitlab-runner-limpeza. Apaga:
#   1. checkouts em BUILDS sem job há DIAS_SEM_USO dias (o job faz fetch, que atualiza .git/FETCH_HEAD);
#   2. pastas de topo de CACHE sem nenhuma mudança há DIAS_CACHE dias (inteiras);
#   3. se o disco ainda tiver menos de LIVRE_MIN_GB livres, os checkouts mais antigos, um a um,
#      poupando o que teve job nas últimas 3 horas (pode estar rodando agora).
# Não mexe em nada fora de BUILDS e CACHE.
set -uo pipefail
BUILDS="${BUILDS:-$HOME/gl/b}"
CACHE="${CACHE:-$HOME/gl/c}"
DIAS_SEM_USO="${DIAS_SEM_USO:-7}"
DIAS_CACHE="${DIAS_CACHE:-14}"
LIVRE_MIN_GB="${LIVRE_MIN_GB:-15}"
LOG="${LOG:-$HOME/gitlab-runner/limpeza.log}"

registra() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG"; }
livre_gb() { df -g "$BUILDS" 2>/dev/null | awk 'NR==2 {print $4}'; }
ultimo_uso() { # epoch do último job no checkout
  local d=$1 m=0 t f
  for f in "$d/.git/FETCH_HEAD" "$d/.git/index" "$d/.git/HEAD" "$d"; do
    [[ -e $f ]] || continue
    t=$(stat -f %m "$f")
    ((t > m)) && m=$t
  done
  echo "$m"
}
apaga() {
  chmod -R u+w "$1" 2>/dev/null
  rm -rf -- "$1"
  if [[ -e $1 ]]; then registra "FALHOU ao apagar $1 ($2)"; else registra "apagado $1 ($2)"; fi
}

mkdir -p "$BUILDS" "$CACHE"
registra "inicio: livre $(livre_gb) GB"
agora=$(date +%s)
lista=$(mktemp)
trap 'rm -f "$lista"' EXIT
# Checkouts: diretórios com .git até 7 níveis abaixo de BUILDS, com o epoch do último job.
find "$BUILDS" -mindepth 1 -maxdepth 7 -type d -name .git -prune -print 2>/dev/null | while read -r g; do
  d=${g%/.git}
  printf '%s\t%s\n' "$(ultimo_uso "$d")" "$d"
done | sort -n >"$lista"

limite=$((agora - DIAS_SEM_USO * 86400))
while IFS=$'\t' read -r uso d; do
  ((uso < limite)) && apaga "$d" "sem job desde $(date -r "$uso" +%Y-%m-%d)"
done <"$lista"

# Cache: cada entrada de topo (pasta de target, ferramenta baixada, cache do runner por grupo) sai inteira quando nem
# ela nem nada dentro dela mudou em DIAS_CACHE dias. Apagar arquivo a arquivo quebraria target do cargo e ferramenta
# extraída (que guarda a data do pacote): o job que reusa uma pasta dá `touch` nela.
for e in "$CACHE"/* "$CACHE"/.[!.]*; do
  [[ -e $e ]] || continue
  [[ -n $(find "$e" -mtime -"$DIAS_CACHE" -print -quit 2>/dev/null) ]] && continue
  apaga "$e" "cache sem uso há $DIAS_CACHE dias"
done

if (($(livre_gb) < LIVRE_MIN_GB)); then
  recente=$((agora - 3 * 3600))
  while IFS=$'\t' read -r uso d; do
    (($(livre_gb) >= LIVRE_MIN_GB)) && break
    [[ -d $d ]] && ((uso < recente)) && apaga "$d" "disco abaixo de $LIVRE_MIN_GB GB livres"
  done <"$lista"
fi
registra "fim: livre $(livre_gb) GB"
tail -n 1000 "$LOG" >"$LOG.tmp" && mv "$LOG.tmp" "$LOG"
