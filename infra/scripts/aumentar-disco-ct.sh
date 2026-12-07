#!/usr/bin/env bash
# ==============================================================================
# aumentar-disco-ct.sh — aumenta o disco de um CT. MEDE ANTES; só escreve se
# você mandar, e com confirmação digitada.
#
# Com o disco em 100% e zero byte livre, aumentar é melhor que apagar: o
# `pct resize` estende o volume e o sistema de arquivos COM O CONTAINER DE PÉ,
# sem remover nada — e o Postgres volta a ter onde escrever pra terminar a
# recuperação.
#
# ------------------------------------------------------------------------------
# DUAS COISAS QUE NÃO DÁ PRA DESFAZER DEPOIS
#
# 1. DISCO DE CT NÃO ENCOLHE. Estender é fácil; reduzir, na prática, é
#    recriar o volume e restaurar. Então se pede o que precisa, não o que
#    caberia: o espaço que você der aqui sai do storage e não volta pros
#    outros CTs.
# 2. ESPAÇO NÃO É DIAGNÓSTICO. Alguma coisa comeu 47 GB. Se foi WAL preso por
#    um slot de replicação parado, o disco novo enche igual, só mais tarde.
#    Aumentar é pra VOLTAR AO AR; a causa se caça depois, com o banco de pé.
#
# ------------------------------------------------------------------------------
# USO
#   bash aumentar-disco-ct.sh                 # só mede e diz o que daria
#   bash aumentar-disco-ct.sh --aplicar       # aumenta (padrão +20G)
#   GB=40 bash aumentar-disco-ct.sh --aplicar # aumenta 40G
#
# Roda no HOST Proxmox (tyr), como root.
# ==============================================================================
set -uo pipefail

CT=${CT:-102}
GB=${GB:-20}
MARGEM_GB=${MARGEM_GB:-5}   # quanto deixar livre no storage depois de crescer
APLICAR=0; [[ "${1:-}" == "--aplicar" ]] && APLICAR=1

C_OK=$'\033[32m'; C_AV=$'\033[33m'; C_ER=$'\033[31m'; C_AZ=$'\033[34m'; C_0=$'\033[0m'
log()   { printf '\n%s======>%s %s\n' "$C_AZ" "$C_0" "$*"; }
ok()    { printf '  %s[ok]%s %s\n' "$C_OK" "$C_0" "$*"; }
aviso() { printf '  %s[!]%s %s\n' "$C_AV" "$C_0" "$*"; }
morre() { printf '\n%s[ERRO]%s %s\n' "$C_ER" "$C_0" "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || morre "precisa ser root (pct pede root)"
command -v pct >/dev/null || morre "sem \`pct\` — rode no HOST Proxmox"
[[ "$GB" =~ ^[0-9]+$ && "$GB" -ge 1 && "$GB" -le 500 ]] || morre "GB inválido: $GB"

printf '%s[ok]%s máquina: %s  |  CT %s  |  %s\n' "$C_OK" "$C_0" "$(hostname -s)" "$CT" "$(date '+%d/%m/%Y %H:%M')"
pct status "$CT" >/dev/null 2>&1 || morre "CT $CT não existe nesta máquina"

# --- o que o CT tem hoje ----------------------------------------------------
log "o disco do CT $CT hoje"
ROOTFS=$(pct config "$CT" | sed -n 's/^rootfs: *//p')
[[ -n "$ROOTFS" ]] || morre "não li a linha rootfs do CT $CT"
printf '    rootfs: %s\n' "$ROOTFS"
STORAGE=${ROOTFS%%:*}
TAM_ATUAL=$(sed -n 's/.*size=\([0-9]*[GMT]\).*/\1/p' <<< "$ROOTFS")
printf '    storage: %s   |   tamanho configurado: %s\n' "$STORAGE" "${TAM_ATUAL:-?}"
pct exec "$CT" -- df -h / 2>/dev/null | sed 's/^/    /'
LIVRE_KB=$(pct exec "$CT" -- bash -c "df --output=avail / | tail -1" 2>/dev/null | tr -d '[:space:]')
printf '    livre dentro do CT: %s KiB\n' "${LIVRE_KB:-?}"

# --- cabe? -----------------------------------------------------------------
log "o storage \`$STORAGE\` tem espaço pra dar $GB GiB?"
LINHA=$(pvesm status --storage "$STORAGE" 2>/dev/null | tail -n +2)
[[ -n "${LINHA// /}" ]] || morre "não consegui ler o storage \`$STORAGE\` com \`pvesm status\`"
printf '    %s\n' "$(pvesm status --storage "$STORAGE" 2>/dev/null | head -1)"
printf '    %s\n' "$LINHA"
DISP_KB=$(awk '{print $(NF-1)}' <<< "$LINHA")
[[ "$DISP_KB" =~ ^[0-9]+$ ]] || morre "não entendi o espaço disponível de \`$STORAGE\`: $LINHA"
DISP_GB=$(( DISP_KB / 1024 / 1024 ))
printf '    disponível no storage: %s GiB\n' "$DISP_GB"
# LVM-thin permite sobrealocar; crescer além do físico troca "disco cheio no
# CT" por "pool cheio", que derruba TODOS os CTs do storage. Então o limite é
# o espaço real, com margem.
if [[ "$DISP_GB" -lt $(( GB + MARGEM_GB )) ]]; then
  morre "o storage tem $DISP_GB GiB e eu preciso de $GB + $MARGEM_GB de margem.
  Crescer além disso enche o storage e derruba TODOS os CTs dele, não só o $CT.
  Opções: peça menos (GB=<n>), libere espaço antes (disco-cheio-ct.sh), ou
  acrescente disco físico ao storage."
fi
ok "cabe: $GB GiB de $DISP_GB GiB disponíveis, sobrando $(( DISP_GB - GB )) GiB"

if [[ "$APLICAR" == "0" ]]; then
  cat <<TXT

  Só medi. Para aumentar de verdade:

      bash /root/aumentar-disco-ct.sh --aplicar          # +${GB}G
      GB=40 bash /root/aumentar-disco-ct.sh --aplicar    # outro tamanho

  O container NÃO precisa parar: o pct resize estende o volume e o sistema de
  arquivos com ele de pé.

TXT
  exit 0
fi

# --- aplicar ---------------------------------------------------------------
printf '\n%s' "$C_AV"
cat <<TXT
Vou estender o rootfs do CT $CT em +${GB}G, no storage $STORAGE.
Isto NÃO apaga nada e NÃO para o container — mas também NÃO TEM VOLTA:
disco de CT não encolhe depois.
TXT
printf '%s' "$C_0"
read -r -p "Confirma? digite  aumentar  e Enter: " r
[[ "$r" == "aumentar" ]] || { aviso "abortado. Nada foi alterado."; exit 1; }

log "estendendo +${GB}G"
pct resize "$CT" rootfs "+${GB}G" || morre "o pct resize falhou. Nada foi alterado no sistema de arquivos.
  A mensagem acima diz o motivo — me mande ela."

log "conferindo DENTRO do CT"
pct exec "$CT" -- df -h / 2>/dev/null | sed 's/^/    /'
LIVRE2_KB=$(pct exec "$CT" -- bash -c "df --output=avail / | tail -1" 2>/dev/null | tr -d '[:space:]')
printf '    livre agora: %s KiB (%s MiB)\n' "${LIVRE2_KB:-?}" "$(( ${LIVRE2_KB:-0} / 1024 ))"

if [[ "${LIVRE2_KB:-0}" -le "${LIVRE_KB:-0}" ]]; then
  # O `pct resize` normalmente estende o volume E o sistema de arquivos. Quando
  # só o volume cresce, falta a segunda metade da MESMA operação que você já
  # confirmou — então ela se completa aqui, em vez de te mandar dar uma volta.
  # O dispositivo sai do `df` de dentro do CT, que é a fonte certa.
  aviso "o volume cresceu mas o sistema de arquivos não acompanhou — completando"
  DEV=$(pct exec "$CT" -- bash -c "df --output=source / | tail -1" 2>/dev/null | tr -d '[:space:]')
  if [[ -n "${DEV// /}" ]]; then
    printf '    dispositivo: %s\n' "$DEV"
    pct exec "$CT" -- resize2fs "$DEV" 2>&1 | sed 's/^/    /'
    pct exec "$CT" -- df -h / 2>/dev/null | sed 's/^/    /'
    LIVRE2_KB=$(pct exec "$CT" -- bash -c "df --output=avail / | tail -1" 2>/dev/null | tr -d '[:space:]')
  else
    aviso "não descobri o dispositivo pelo df do CT"
  fi
fi
if [[ "${LIVRE2_KB:-0}" -le "${LIVRE_KB:-0}" ]]; then
  morre "o espaço livre dentro do CT não aumentou. Me mande a saída inteira
  antes de mexer em mais nada — não reinicie o Postgres ainda."
fi
ok "o CT $CT tem espaço agora: $(( ${LIVRE2_KB:-0} / 1024 )) MiB livres"

cat <<TXT

  AGORA SIM reinicie o Postgres, pra ele retomar a recuperação com disco livre:

      pct exec $CT -- docker restart ${PG:-shared-postgres}

  e acompanhe:

      bash /root/socorro-postgres.sh

  DEPOIS que estiver no ar, a causa: alguma coisa comeu 47 GB. O suspeito são
  os slots de replicação dos terminais de ponto (\`norty_ponto_repl_*\` no log):
  slot parado faz o Postgres guardar WAL pra sempre. Com o banco de pé:

      select slot_name, active, pg_size_pretty(
               pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)) as wal_preso
        from pg_replication_slots order by 3 desc;

  Se aparecer slot com active = false segurando GB de WAL, é esse o culpado —
  e aí o disco novo só comprou tempo.

TXT
