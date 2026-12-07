#!/usr/bin/env bash
# ==============================================================================
# disco-cheio-ct.sh — o disco do CT encheu e o Postgres não consegue recuperar.
# Mede primeiro; libera só o que NÃO perde dado, e só se você mandar.
#
#   /dev/mapper/ssd-vm--102--disk--0  50G  47G  0  100% /
#
# Com ZERO byte livre o Postgres não escreve. Ele caiu por isso, e a
# recuperação — que também escreve — não tem como terminar: cada tentativa
# falha e recomeça. Esperar não resolve. Liberar espaço resolve.
#
# ------------------------------------------------------------------------------
# NUNCA APAGUE NADA DE DENTRO DO DIRETÓRIO DE DADOS DO POSTGRES
#
# Em especial o `pg_wal`. Aquele diretório grande é exatamente o que o Postgres
# está relendo pra voltar íntegro; apagar WAL à mão troca "banco fora do ar"
# por "banco corrompido sem volta". Se o pg_wal for o que encheu o disco, a
# causa é quase sempre um SLOT DE REPLICAÇÃO PARADO (um terminal de ponto que
# sumiu, por exemplo): o Postgres guarda WAL eternamente esperando ele voltar.
# Isso se resolve DEPOIS que o banco subir, derrubando o slot — não agora.
#
# ------------------------------------------------------------------------------
# USO
#   bash disco-cheio-ct.sh            # só mede e diz quanto cada coisa daria
#   bash disco-cheio-ct.sh --liberar  # libera o que não perde dado (confirma)
#
# Roda no HOST Proxmox (tyr), como root.
# ==============================================================================
set -uo pipefail

CT=${CT:-102}
PG=${PG:-shared-postgres}
LIBERAR=0; [[ "${1:-}" == "--liberar" ]] && LIBERAR=1

C_OK=$'\033[32m'; C_AV=$'\033[33m'; C_ER=$'\033[31m'; C_AZ=$'\033[34m'; C_0=$'\033[0m'
log()   { printf '\n%s======>%s %s\n' "$C_AZ" "$C_0" "$*"; }
ok()    { printf '  %s[ok]%s %s\n' "$C_OK" "$C_0" "$*"; }
aviso() { printf '  %s[!]%s %s\n' "$C_AV" "$C_0" "$*"; }
ruim()  { printf '  %s[RUIM]%s %s\n' "$C_ER" "$C_0" "$*"; }

[[ $EUID -eq 0 ]] || { echo "precisa ser root" >&2; exit 1; }
command -v pct >/dev/null || { echo "rode no HOST Proxmox" >&2; exit 1; }
no_ct() { pct exec "$CT" -- bash -c "$1" 2>&1; }
livre_kb() { no_ct "df --output=avail / | tail -1" | tr -d '[:space:]'; }

printf '%s[ok]%s máquina: %s  |  %s  |  CT %s\n' "$C_OK" "$C_0" "$(hostname -s)" "$(date '+%d/%m/%Y %H:%M:%S')" "$CT"

log "espaço agora"
no_ct "df -h /" | sed 's/^/    /'
L0=$(livre_kb); printf '    livre: %s KiB\n' "${L0:-?}"

# --------------------------------------------------- a recuperação está em loop?
# O jeito certo de ver: contar quantas vezes o Postgres COMEÇOU o redo. Uma vez
# = está relendo. Várias = recomeça a cada falha, e com disco cheio é isso que
# acontece. (A primeira versão desta conferência comparava a última linha de
# redo entre duas amostras e concluía "andou" quando ela simplesmente tinha
# saído da janela de log — empurrada pela enxurrada de FATAL dos outros
# sistemas tentando conectar. Contar não tem esse furo.)
log "a recuperação está recomeçando?"
INICIOS=$(no_ct "docker logs $PG 2>&1 | grep -c 'redo starts at'" | tr -d '[:space:]')
printf '    "redo starts at" apareceu %s vez(es) no log do container\n' "${INICIOS:-?}"
if [[ "${INICIOS:-0}" -gt 1 ]]; then
  ruim "a recuperação REcomeçou $INICIOS vezes — ela não está progredindo, está em loop"
  aviso "com disco cheio é exatamente o esperado: cada tentativa falha ao escrever"
elif [[ "${INICIOS:-0}" == "1" ]]; then
  aviso "começou uma vez. Pode estar relendo de verdade — mas sem espaço não termina."
fi
no_ct "docker logs --tail 400 $PG 2>&1 | grep -iE 'no space|could not write|could not extend|PANIC|disk full|redo starts|redo done|ready to accept' | tail -8" | sed 's/^/    /'

# --------------------------------------------------------- quem comeu o disco
log "quem está ocupando o disco (os 15 maiores, direto no CT)"
no_ct "du -xh --max-depth=2 / 2>/dev/null | sort -rh | head -15" | sed 's/^/    /'
log "docker: imagem, cache de build e volume"
no_ct "docker system df 2>&1" | sed 's/^/    /'
log "o diretório de dados do Postgres (NÃO se apaga nada aqui)"
DADOS=$(no_ct "docker inspect -f '{{range .Mounts}}{{if eq .Destination \"/var/lib/postgresql/data\"}}{{.Source}}{{end}}{{end}}' $PG" | tr -d '[:space:]')
if [[ -n "${DADOS// /}" ]]; then
  printf '    dados em: %s\n' "$DADOS"
  no_ct "du -xh --max-depth=1 '$DADOS' 2>/dev/null | sort -rh | head -8" | sed 's/^/    /'
  WAL=$(no_ct "du -xsh '$DADOS/pg_wal' 2>/dev/null | cut -f1" | tr -d '[:space:]')
  QTD=$(no_ct "ls -1 '$DADOS/pg_wal' 2>/dev/null | grep -cE '^[0-9A-F]{24}$'" | tr -d '[:space:]')
  printf '    pg_wal: %s em %s arquivo(s)\n' "${WAL:-?}" "${QTD:-?}"
  [[ "${QTD:-0}" -gt 200 ]] && aviso "WAL muito grande: suspeita de SLOT DE REPLICAÇÃO PARADO. Resolve DEPOIS que subir." || true
else
  aviso "não descobri o diretório de dados pelo mount do container"
fi

# ------------------------------------------------------------- o que liberar
log "o que dá pra liberar SEM perder dado"
CACHE=$(no_ct "docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null" | sed 's/^/    /')
printf '%s\n' "$CACHE"
cat <<'TXT'

    Seguro (não é dado do sistema, só subproduto):
      1. cache de build do Docker        docker builder prune -af
      2. imagens órfãs (sem tag)         docker image prune -af
      3. log dos containers (json.log)   truncar os maiores
    Perigoso, NÃO entra aqui:
      · qualquer coisa dentro do diretório de dados do Postgres, pg_wal acima
        de tudo — é o que ele está relendo pra voltar íntegro
TXT

if [[ "$LIBERAR" == "0" ]]; then
  cat <<'TXT'

  Para liberar (só os três itens seguros, com confirmação):

      bash /root/disco-cheio-ct.sh --liberar

TXT
  exit 0
fi

# ------------------------------------------------------------------- liberar
printf '\n%s' "$C_AV"
cat <<'TXT'
Vou liberar SOMENTE: cache de build do Docker, imagens órfãs e os logs de
container maiores que 100 MB. Nada do diretório de dados do Postgres é tocado.
TXT
printf '%s' "$C_0"
read -r -p "Confirma? digite  liberar  e Enter: " r
[[ "$r" == "liberar" ]] || { aviso "abortado. Nada foi apagado."; exit 1; }

log "1/3 cache de build"
no_ct "docker builder prune -af 2>&1 | tail -3" | sed 's/^/    /'
printf '    livre agora: %s KiB\n' "$(livre_kb)"

log "2/3 imagens órfãs (sem tag)"
no_ct "docker image prune -af 2>&1 | tail -3" | sed 's/^/    /'
printf '    livre agora: %s KiB\n' "$(livre_kb)"

log "3/3 logs de container acima de 100 MB (truncados, não apagados)"
no_ct "find /var/lib/docker/containers -name '*-json.log' -size +100M -printf '%s %p\n' 2>/dev/null | sort -rn | head -10" | sed 's/^/    antes: /'
no_ct "find /var/lib/docker/containers -name '*-json.log' -size +100M -exec truncate -s 0 {} \; 2>/dev/null; echo truncados"  | sed 's/^/    /'

L1=$(livre_kb)
log "resultado"
no_ct "df -h /" | sed 's/^/    /'
GANHO=$(( ${L1:-0} - ${L0:-0} ))
printf '    liberado: %s KiB (%s MiB)\n' "$GANHO" "$(( GANHO / 1024 ))"
if [[ "${L1:-0}" -lt 524288 ]]; then
  ruim "ainda tem menos de 512 MiB livres — não é o bastante pro Postgres recuperar."
  aviso "veja a lista dos 15 maiores acima e me diga o que são: o próximo corte"
  aviso "tem que ser decidido olhando, não no escuro. NÃO mexa no pg_wal."
else
  ok "espaço suficiente pra recuperação tentar de novo"
  printf '\n    Agora o Postgres precisa de um reinício LIMPO pra retomar a recuperação\n'
  printf '    com disco livre. Só depois de liberar espaço isso faz sentido:\n\n'
  printf '        pct exec %s -- docker restart %s\n\n' "$CT" "$PG"
  printf '    e acompanhe:  bash /root/socorro-postgres.sh\n'
fi
