#!/usr/bin/env bash
# ==============================================================================
# conferir-saude.sh — o sistema está no ar? SÓ LEITURA.
#
# Existe porque "está dando erro inesperado" não diz onde dói, e adivinhar sai
# caro. Isto mede, na ordem em que as coisas quebram de verdade:
#
#   1. a MÁQUINA     load, memória, swap e disco. Um host sem memória ou com
#                    disco cheio derruba tudo ao mesmo tempo, e já aconteceu
#                    aqui: build em paralelo levou o host a load 104 com o swap
#                    100% cheio (está escrito no deploy-nv-thor.sh).
#   2. os CONTAINERS de pé? saudáveis? algum reiniciando em loop?
#   3. a API         o /api/health e o /api/platform/public, que é o que o
#                    layout do site chama em TODA página.
#   4. o CÓDIGO      qual versão está servindo, descoberta por marcas no código
#                    de dentro do container — não por data de arquivo.
#   5. o BANCO       responde? tabela sem GRANT? as colunas que o código novo
#                    espera existem? Código novo com banco velho é o erro mais
#                    chato de diagnosticar: a tela diz "erro" e o log diz
#                    "relation does not exist" três camadas abaixo.
#   6. os LOGS       as últimas linhas de erro de cada serviço.
#
# USO
#   bash conferir-saude.sh            # tudo
#   LINHAS=80 bash conferir-saude.sh  # mais linha de log
#
# Roda no HOST Proxmox (tyr), como root. Não escreve nada em lugar nenhum.
# ==============================================================================
set -uo pipefail   # sem -e: um item que falha não pode calar os outros

CT_APP=${CT_APP:-105}
CT_DB=${CT_DB:-102}
PG=${PG:-shared-postgres}
INFRA=${INFRA:-/opt/norty-shared-infra}
BANCO=${BANCO:-norty_vision}
CODIGO=${CODIGO:-/opt/fase3/norty-vision}
LINHAS=${LINHAS:-30}

C_OK=$'\033[32m'; C_AV=$'\033[33m'; C_ER=$'\033[31m'; C_AZ=$'\033[34m'; C_0=$'\033[0m'
log()   { printf '\n%s======>%s %s\n' "$C_AZ" "$C_0" "$*"; }
ok()    { printf '  %s[ok]%s %s\n' "$C_OK" "$C_0" "$*"; }
aviso() { printf '  %s[!]%s %s\n' "$C_AV" "$C_0" "$*"; }
ruim()  { printf '  %s[RUIM]%s %s\n' "$C_ER" "$C_0" "$*"; }
PROBLEMAS=0
marca_ruim() { ruim "$*"; PROBLEMAS=$((PROBLEMAS + 1)); }

[[ $EUID -eq 0 ]] || { echo "precisa ser root (pct pede root)" >&2; exit 1; }
command -v pct >/dev/null || { echo "sem \`pct\` — rode no HOST Proxmox, não dentro do CT" >&2; exit 1; }
no_ct()  { pct exec "$1" -- bash -c "$2" 2>&1; }

printf '%s[ok]%s máquina: %s  |  %s\n' "$C_OK" "$C_0" "$(hostname -s)" "$(date '+%d/%m/%Y %H:%M')"

# ---------------------------------------------------------------- 1. máquina
log "a máquina aguenta? (load, memória, swap, disco)"
NUCLEOS=$(nproc 2>/dev/null || echo 1)
CARGA=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || echo 0)
printf '  load %s em %s núcleo(s)\n' "$CARGA" "$NUCLEOS"
awk -v c="$CARGA" -v n="$NUCLEOS" 'BEGIN { if (c > n * 2) exit 1 }' \
  && ok "carga normal" || marca_ruim "load $CARGA para $NUCLEOS núcleo(s) — a máquina está afogada"
free -h 2>/dev/null | sed -n '1,3p' | sed 's/^/    /'
SWAP_USO=$(free | awk '/^Swap:/ { if ($2 > 0) printf "%d", $3 * 100 / $2; else print 0 }')
[[ "${SWAP_USO:-0}" -lt 80 ]] && ok "swap em ${SWAP_USO:-0}%" || marca_ruim "swap em ${SWAP_USO}% — com swap cheio tudo fica lento e aleatório"
df -h / /mnt/ssd 2>/dev/null | sed 's/^/    /'
while read -r uso ponto; do
  [[ "${uso%\%}" -lt 90 ]] || marca_ruim "disco em $uso em $ponto — disco cheio quebra tudo de uma vez"
done < <(df --output=pcent,target / /mnt/ssd 2>/dev/null | tail -n +2 | awk '{print $1, $2}')

# ------------------------------------------------------------- 2. containers
log "os containers do Vision (CT $CT_APP)"
PS=$(no_ct "$CT_APP" "docker ps -a --filter name=nv- --format '{{.Names}}|{{.State}}|{{.Status}}'")
if [[ -z "${PS// /}" ]]; then
  marca_ruim "nenhum container nv-* no CT $CT_APP — o deploy nunca subiu, ou subiu com outro nome"
else
  while IFS='|' read -r nome estado status; do
    [[ -n "$nome" ]] || continue
    case "$estado" in
      running)
        case "$status" in
          *unhealthy*) marca_ruim "$nome: rodando mas UNHEALTHY — $status" ;;
          *health:\ starting*) aviso "$nome: subindo ainda — $status" ;;
          *) ok "$nome: $status" ;;
        esac
        # reinício em loop é pior que parado: o serviço pisca e ninguém vê
        R=$(no_ct "$CT_APP" "docker inspect -f '{{.RestartCount}}' $nome" | tr -d '[:space:]')
        [[ "${R:-0}" -lt 3 ]] || marca_ruim "$nome já reiniciou $R vez(es) — está em loop de crash"
        ;;
      *) marca_ruim "$nome: NÃO está rodando — $status" ;;
    esac
  done <<< "$PS"
fi

# -------------------------------------------------------------------- 3. API
log "a API responde?"
SAUDE=$(no_ct "$CT_APP" "docker exec nv-api wget -qO- --timeout=8 http://127.0.0.1:3001/api/health")
if [[ "$SAUDE" == *"ok"* || "$SAUDE" == *"\"status\""* ]]; then ok "/api/health: ${SAUDE:0:120}"
else marca_ruim "/api/health não respondeu direito: ${SAUDE:0:200}"; fi

# é ESTE que o layout do site chama em toda página
PUB=$(no_ct "$CT_APP" "docker exec nv-api wget -qO- --timeout=8 http://127.0.0.1:3001/api/platform/public")
if [[ "$PUB" == *"settings"* ]]; then ok "/api/platform/public: respondendo (é o que o site chama em toda página)"
else marca_ruim "/api/platform/public falhou: ${PUB:0:200}"; fi

WEB=$(no_ct "$CT_APP" "docker exec nv-web wget -qO- --timeout=8 http://127.0.0.1:3000/health")
[[ -n "${WEB// /}" && "$WEB" != *"wget:"* ]] && ok "web /health: ${WEB:0:80}" || marca_ruim "web /health falhou: ${WEB:0:200}"

# ----------------------------------------------------------------- 4. código
log "qual versão está servindo"
# marcas no código DENTRO do container. Data de arquivo mente (o rsync preserva
# mtime); a presença do código não.
probe() { # probe <descricao> <arquivo> <padrao>
  local d=$1 a=$2 p=$3 r
  r=$(no_ct "$CT_APP" "docker exec nv-api grep -c -- '$p' '$a' 2>/dev/null || echo 0" | tr -d '[:space:]')
  [[ "${r:-0}" != "0" ]] && printf '  %s[tem]%s  %s\n' "$C_OK" "$C_0" "$d" || printf '  [não tem] %s\n' "$d"
}
no_ct "$CT_APP" "docker exec nv-api ls /app/apps/api/dist >/dev/null 2>&1 && echo tem-dist" | grep -q tem-dist \
  && ok "a API está servindo build compilado (dist)" || aviso "não achei /app/apps/api/dist — confira o layout da imagem"
printf '  marcas do código de 03/11 (se faltarem, a produção está em versão anterior):\n'
probe "relatório de vendas com fuso da loja (instanteLocal)" /app/apps/api/dist/products/products.service.js "instanteLocal"
probe "transferência de loja no ponto (store-transfer)"      /app/apps/api/dist/ponto/ponto.module.js        "store-transfer"
probe "escala em planilha (escala-planilha)"                 /app/apps/api/dist/ponto/ponto.module.js        "escala-planilha"

# ------------------------------------------------------------------ 5. banco
log "o banco responde, e tem o que o código espera?"
# O SQL vai como ARGUMENTO entre aspas, que é a forma que já rodou na tyr
# (inventario-ponto.sh, relatorio-armacoes.sh). Passar por stdin com `$(cat)`
# atravessa bash -> pct -> docker -> psql e eu já tinha rejeitado isso uma vez
# justamente por aspas em três camadas; não vou reinventar aqui.
psql_ct() {
  pct exec "$CT_DB" -- bash -c "cd $INFRA && set -a && . ./.env && set +a && \
    docker exec -i -e PGPASSWORD=\"\$POSTGRES_PASSWORD\" $PG \
    psql -U postgres -d $BANCO $*" 2>&1
}
psql_db() { psql_ct -tAq -c "\"$1\""; }

VIVO=$(psql_db "select 1" | tr -d '[:space:]')
if [[ "$VIVO" != "1" ]]; then
  marca_ruim "o banco $BANCO não respondeu: ${VIVO:0:200}"
else
  ok "banco $BANCO respondendo"
  SEM_GRANT=$(psql_db "select count(*) from (select c.oid from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='r' offset 0) t where not has_table_privilege('yugo_app', t.oid, 'UPDATE')" | tr -d '[:space:]')
  [[ "${SEM_GRANT:-x}" == "0" ]] && ok "yugo_app escreve em todas as tabelas" \
    || marca_ruim "$SEM_GRANT tabela(s) sem GRANT pro yugo_app — a API responde 42501 nelas (foi o que parou o ponto em outubro)"
  SEM_SEQ=$(psql_db "select count(*) from (select c.oid from pg_class c join pg_namespace n on n.oid=c.relnamespace where n.nspname='public' and c.relkind='S' offset 0) s where not has_sequence_privilege('yugo_app', s.oid, 'USAGE')" | tr -d '[:space:]')
  [[ "${SEM_SEQ:-x}" == "0" ]] && ok "yugo_app usa todas as sequências" \
    || marca_ruim "$SEM_SEQ sequência(s) sem GRANT — o SELECT passa e o INSERT falha"
  # código novo com banco velho: as três migrations de 03/11
  printf '  colunas que o código de 03/11 espera:\n'
  for par in "ponto_schedule_plan:rank" "ponto_extra_shift:daily_value_cents" "ponto_store_transfer:to_store_id"; do
    t=${par%%:*}; c=${par##*:}
    n=$(psql_db "select count(*) from information_schema.columns where table_name='$t' and column_name='$c'" | tr -d '[:space:]')
    [[ "${n:-0}" == "1" ]] && printf '    %s[tem]%s  %s.%s\n' "$C_OK" "$C_0" "$t" "$c" \
      || { printf '    %s[FALTA]%s %s.%s\n' "$C_ER" "$C_0" "$t" "$c"; PROBLEMAS=$((PROBLEMAS + 1)); }
  done
fi

# ------------------------------------------------------------------- 6. logs
log "últimas linhas de erro (as $LINHAS finais de cada serviço)"
for svc in nv-api nv-web; do
  printf '\n  --- %s ---\n' "$svc"
  no_ct "$CT_APP" "docker logs --tail $LINHAS $svc 2>&1" \
    | grep -iE "error|erro|exception|failed|falhou|refused|denied|timeout|ECONN|42501|does not exist|Cannot|Unhandled" \
    | tail -12 | sed 's/^/    /' || true
  printf '    (se não apareceu nada acima, não há erro nas últimas %s linhas)\n' "$LINHAS"
done

# ---------------------------------------------------------------- veredito
echo
if [[ "$PROBLEMAS" == "0" ]]; then
  printf '%s[SAUDÁVEL]%s nada fora do lugar nos seis itens.\n' "$C_OK" "$C_0"
  cat <<'TXT'

  Se a tela mesmo assim dá erro, o que falta é o identificador DELE:

    · na tela de erro, embaixo, aparece  ref: xxxxxxxx  — me manda esse código
    · no navegador: F12 > Console, a linha que começa com [global-error]
    · e, se der, a tela e o que você clicou antes

  Com o ref eu acho o erro exato no log do nv-web: ele sai com o mesmo código.
TXT
else
  printf '%s[%s PROBLEMA(S)]%s as linhas marcadas acima.\n' "$C_ER" "$PROBLEMAS" "$C_0"
fi
