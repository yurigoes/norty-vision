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
#   5. ANDA OU NÃO        conta quantas vezes o redo COMEÇOU. Uma vez = está
#                         relendo. Mais de uma = recomeça a cada falha, que é o
#                         que acontece com disco cheio. Mais erro de escrita no
#                         log = é espaço, não lentidão.
#
# USO
#   bash socorro-postgres.sh          # diagnóstico (só leitura)
#
# Roda no HOST Proxmox (tyr), como root.
# ==============================================================================
set -uo pipefail

CT_DB=${CT_DB:-102}
PG=${PG:-shared-postgres}
INFRA=${INFRA:-/opt/norty-shared-infra}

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
# A PRIMEIRA VERSÃO DISTO DEU VEREDITO ERRADO EM PRODUÇÃO, e vale registrar
# como: ela pegava a última linha de `redo` em duas amostras e, se as duas
# fossem diferentes, concluía "andou". Na máquina real a segunda amostra veio
# VAZIA — a linha de redo tinha saído da janela de 200 linhas, empurrada pela
# enxurrada de `FATAL: the database system is in recovery mode` dos outros
# sistemas tentando conectar. Diferente de vazio não é progresso, e o script
# disse "está trabalhando, espere" quando o disco estava 100% cheio e a
# recuperação nunca ia terminar. Esperar era a pior coisa a fazer.
#
# Agora se CONTA quantas vezes o redo COMEÇOU, no log inteiro. Uma vez = está
# relendo. Mais de uma = recomeça a cada falha, que é o que acontece quando não
# há espaço pra escrever. Contagem não sai da janela.
log "a recuperação está progredindo ou recomeçando?"
INICIOS=$(no_ct "docker logs $PG 2>&1 | grep -c 'redo starts at'" | tr -d '[:space:]')
SEM_ESPACO=$(no_ct "docker logs $PG 2>&1 | grep -ciE 'no space left|could not write|could not extend'" | tr -d '[:space:]')
PRONTO=$(no_ct "docker exec $PG pg_isready -U postgres" | tr -d '\r')
printf '    "redo starts at" no log: %s vez(es)\n' "${INICIOS:-?}"
printf '    erro de escrita/espaço no log: %s linha(s)\n' "${SEM_ESPACO:-?}"
printf '    aceita conexão? %s\n' "${PRONTO:-?}"

if [[ "$PRONTO" == *"accepting connections"* ]]; then
  ok "VOLTOU: o banco aceita conexão. Recarregue o sistema e confira."
elif [[ "${SEM_ESPACO:-0}" != "0" ]]; then
  ruim "o Postgres não consegue ESCREVER. Isso é disco cheio, não lentidão."
  aviso "esperar não resolve: a recuperação também escreve. Rode:"
  aviso "    bash /root/disco-cheio-ct.sh"
elif [[ "${INICIOS:-0}" -gt 1 ]]; then
  ruim "a recuperação REcomeçou $INICIOS vezes — está em loop, não progredindo."
  aviso "veja o espaço em disco do CT primeiro:  bash /root/disco-cheio-ct.sh"
else
  aviso "começou uma vez e ainda não terminou. Pode ser WAL grande (só lento)."
  aviso "confira o disco de qualquer jeito:  bash /root/disco-cheio-ct.sh"
  aviso "e rode este de novo em 5 min: se o número de reinícios do redo subir,"
  aviso "é loop, não lentidão."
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
