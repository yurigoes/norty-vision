#!/usr/bin/env bash
# ==============================================================================
# socorro-postgres.sh — o Postgres compartilhado está em recuperação. Está
# ANDANDO ou TRAVADO? SÓ LEITURA. NÃO reinicia nada.
#
#   FATAL: the database system is in recovery mode
#
# Isso é o Postgres relendo o WAL depois de uma parada suja. Enquanto relê, ele
# recusa TODA conexão — então a API fica de pé (o /api/health não toca o banco)
# e tudo que toca o banco responde 500, login incluído.
#
# ------------------------------------------------------------------------------
# NÃO REINICIE O CONTAINER PARA "DESTRAVAR"
#
# Reiniciar no meio da recuperação faz o Postgres começar de novo do último
# checkpoint: demora MAIS, não menos. E se a causa for disco cheio ou OOM, o
# reinício só esconde o motivo e volta ao mesmo lugar. Primeiro se mede.
#
# ------------------------------------------------------------------------------
# O QUE ELE OLHA, na ordem das causas reais
#
#   1. DISCO DO CT 102    o banco mora lá dentro, e o `df` do host NÃO mostra
#                         esse sistema de arquivos. Disco cheio é a causa
#                         número um de Postgres que cai e não volta.
#   2. MEMÓRIA / OOM      o kernel matando o postgres deixa exatamente esta
#                         cara: parada suja seguida de recuperação.
#   3. O CONTAINER        uptime e RestartCount: se está reiniciando em loop,
#                         cada volta reinicia a recuperação e ela nunca acaba.
#   4. O LOG              é o único lugar que diz o PROGRESSO: "redo in
#                         progress", "redo done", "database system is ready".
#   5. ANDA OU NÃO        duas amostras do log com 20s de intervalo. Se o LSN
#                         do redo avançou, é só esperar. Se não avançou, está
#                         travado e aí sim é outra conversa.
#
# USO
#   bash socorro-postgres.sh          # diagnóstico (só leitura)
#   ESPERA=60 bash socorro-postgres.sh  # intervalo maior entre as amostras
#
# Roda no HOST Proxmox (tyr), como root.
# ==============================================================================
set -uo pipefail

CT_DB=${CT_DB:-102}
PG=${PG:-shared-postgres}
INFRA=${INFRA:-/opt/norty-shared-infra}
ESPERA=${ESPERA:-20}

C_OK=$'\033[32m'; C_AV=$'\033[33m'; C_ER=$'\033[31m'; C_AZ=$'\033[34m'; C_0=$'\033[0m'
log()   { printf '\n%s======>%s %s\n' "$C_AZ" "$C_0" "$*"; }
ok()    { printf '  %s[ok]%s %s\n' "$C_OK" "$C_0" "$*"; }
aviso() { printf '  %s[!]%s %s\n' "$C_AV" "$C_0" "$*"; }
ruim()  { printf '  %s[RUIM]%s %s\n' "$C_ER" "$C_0" "$*"; }

[[ $EUID -eq 0 ]] || { echo "precisa ser root" >&2; exit 1; }
command -v pct >/dev/null || { echo "rode no HOST Proxmox" >&2; exit 1; }
no_ct() { pct exec "$CT_DB" -- bash -c "$1" 2>&1; }

printf '%s[ok]%s máquina: %s  |  %s\n' "$C_OK" "$C_0" "$(hostname -s)" "$(date '+%d/%m/%Y %H:%M:%S')"

# -------------------------------------------------- 1. disco DENTRO do CT 102
log "disco do CT $CT_DB (é onde o banco mora — o df do host não mostra isto)"
no_ct "df -h | grep -vE '^(tmpfs|udev|overlay.*/var/lib/docker/)' | head -12" | sed 's/^/    /'
CHEIO=0
while read -r pct_uso ponto; do
  [[ -n "${pct_uso:-}" ]] || continue
  if [[ "${pct_uso%\%}" -ge 95 ]]; then ruim "disco em $pct_uso em $ponto — é causa de parada suja e de recuperação que não termina"; CHEIO=1
  elif [[ "${pct_uso%\%}" -ge 85 ]]; then aviso "disco em $pct_uso em $ponto — apertado"; fi
done < <(no_ct "df --output=pcent,target 2>/dev/null | tail -n +2" | awk '{print $1, $2}')
[[ "$CHEIO" == "0" ]] && ok "nenhum sistema de arquivos do CT em 95%+"
printf '  inodes (acabar inode tem o mesmo efeito de acabar espaço):\n'
no_ct "df -i | awk 'NR==1 || \$5+0 >= 85' | head -6" | sed 's/^/    /'

# ------------------------------------------------------------ 2. memória/OOM
log "memória do CT, e se o kernel matou alguém"
no_ct "free -h | sed -n '1,3p'" | sed 's/^/    /'
OOM=$(dmesg -T 2>/dev/null | grep -iE "out of memory|oom-kill|killed process" | tail -5)
if [[ -n "${OOM// /}" ]]; then ruim "o kernel do HOST matou processo por falta de memória:"; printf '%s\n' "$OOM" | sed 's/^/    /'
else ok "nenhum OOM-kill recente no log do kernel do host"; fi

# -------------------------------------------------------------- 3. container
log "o container do Postgres"
EST=$(no_ct "docker ps -a --filter name=$PG --format '{{.Names}}|{{.State}}|{{.Status}}'")
printf '    %s\n' "${EST:-(nao achei o container $PG)}"
R=$(no_ct "docker inspect -f '{{.RestartCount}}' $PG" | tr -d '[:space:]')
INICIO=$(no_ct "docker inspect -f '{{.State.StartedAt}}' $PG" | tr -d '[:space:]')
printf '    reinícios: %s   |   subiu em: %s\n' "${R:-?}" "${INICIO:-?}"
if [[ "${R:-0}" -ge 3 ]]; then
  ruim "está reiniciando em loop ($R vezes). Cada reinício REINICIA a recuperação — ela nunca termina assim."
  aviso "a causa do loop está no log abaixo; não reinicie de novo antes de ler."
else
  ok "não está em loop de reinício"
fi

# -------------------------------------------------------------------- 4. log
log "o que o Postgres está dizendo (é o único lugar com o PROGRESSO)"
no_ct "docker logs --tail 40 $PG 2>&1" | grep -iE "recovery|redo|checkpoint|starting|ready to accept|shut down|interrupted|last known up|PANIC|FATAL|could not|invalid|corrupt|out of|archive" \
  | tail -18 | sed 's/^/    /'

# ----------------------------------------------------------- 5. anda ou não?
log "a recuperação está ANDANDO? (duas amostras, ${ESPERA}s de intervalo)"
pega_redo() { no_ct "docker logs --tail 200 $PG 2>&1" | grep -iE "redo in progress|redo starts at|recovering|recovery of|consistent recovery state" | tail -1; }
pronto_ja() { no_ct "docker exec $PG pg_isready -U postgres" 2>&1 | tr -d '\r'; }

A1=$(pega_redo); P1=$(pronto_ja)
printf '    agora:  %s\n' "${A1:-(nenhuma linha de redo nas ultimas 200)}"
printf '    aceita conexao? %s\n' "${P1:-?}"
if [[ "$P1" == *"accepting connections"* ]]; then
  ok "JÁ VOLTOU: o banco aceita conexão agora. Recarregue o sistema e confira."
else
  printf '    esperando %ss...\n' "$ESPERA"
  sleep "$ESPERA"
  A2=$(pega_redo); P2=$(pronto_ja)
  printf '    depois:  %s\n' "${A2:-(nenhuma linha de redo)}"
  printf '    aceita conexao? %s\n' "${P2:-?}"
  if [[ "$P2" == *"accepting connections"* ]]; then
    ok "VOLTOU durante a medição. Recarregue o sistema e confira."
  elif [[ -n "${A1// /}" && "$A1" != "$A2" ]]; then
    ok "a recuperação ANDOU nesses ${ESPERA}s — está trabalhando. Espere e rode de novo."
    aviso "não reinicie: reiniciar agora joga fora o que já foi relido."
  else
    ruim "a recuperação NÃO avançou em ${ESPERA}s."
    aviso "pode ser WAL grande (aí é só mais lento) ou travada. Rode de novo em 5 min:"
    aviso "se continuar sem avançar e sem erro novo no log, me mande a saída inteira"
    aviso "ANTES de reiniciar qualquer coisa."
  fi
fi

cat <<'TXT'

  ENQUANTO ISSO, a verdade sobre o sistema: o banco é compartilhado, então
  TODOS os sistemas que vivem nele estão fora, não só o Vision. Não é problema
  de código nem do deploy — nada que se mexa no repositório muda isto.

  O QUE NÃO FAZER AGORA
    · não reiniciar o container do Postgres "pra ver se resolve"
    · não rodar migration, deploy nem o script de transferência de ponto
    · não restaurar backup por cima: a recuperação em curso pode terminar bem,
      e restaurar joga fora o que entrou depois do dump

TXT
