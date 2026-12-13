#!/usr/bin/env bash
#
# install-bc250-kernel.sh — Instala o meta-pacote linux-cachyos-bc250-meta
# diretamente dos GitHub Releases (sem usar o repositório pacman quebrado).
#
# Uso: sudo ./install-bc250-kernel.sh
#
set -euo pipefail

# ---------- Configuração ----------
readonly REPO_OWNER="MastaG"
readonly REPO_NAME="linux-cachyos-bc250"
readonly RELEASE_TAG="repo"
readonly API_URL="https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/releases/tags/${RELEASE_TAG}"
readonly WORKDIR="/tmp/bc250-install"
readonly PACMAN_CONF="/etc/pacman.conf"
readonly FAN_MODULE_CONF="/etc/modules-load.d/nct6687.conf"
readonly REPO_BLOCK="bc250-cachyos"
readonly META_PATTERN="linux-cachyos-bc250-meta-[^/]*\.pkg\.tar\.zst$"

# ---------- Cores ----------
readonly C_RED=$'\033[1;31m' C_GRN=$'\033[1;32m' C_YLW=$'\033[1;33m'
readonly C_BLU=$'\033[1;34m' C_RST=$'\033[0m'
log()  { echo "${C_BLU}[*]${C_RST} $*"; }
ok()   { echo "${C_GRN}[✓]${C_RST} $*"; }
warn() { echo "${C_YLW}[!]${C_RST} $*"; }
die()  { echo "${C_RED}[✗]${C_RST} $*" >&2; exit 1; }

# ---------- Pre-flight ----------
[[ $EUID -eq 0 ]] || die "Execute como root: sudo $0"
command -v pacman >/dev/null 2>&1 || die "pacman não encontrado."
command -v curl   >/dev/null 2>&1 || die "curl não encontrado. Instale com: pacman -S curl"
command -v perl   >/dev/null 2>&1 || warn "perl não encontrado (usaremos grep -P como fallback)."

# ---------- 1) Remover bloco [bc250-cachyos] quebrado ----------
remove_broken_repo() {
    log "Verificando bloco [${REPO_BLOCK}] em ${PACMAN_CONF}..."
    if grep -q "^\[${REPO_BLOCK}\]" "$PACMAN_CONF"; then
        cp -a "$PACMAN_CONF" "${PACMAN_CONF}.bak.$(date +%Y%m%d-%H%M%S)"
        awk -v hdr="[${REPO_BLOCK}]" '
            $0 == hdr { skip=1; next }
            /^\[/     { skip=0 }
            !skip     { print }
        ' "$PACMAN_CONF" > "${PACMAN_CONF}.tmp"
        mv "${PACMAN_CONF}.tmp" "$PACMAN_CONF"
        ok "Bloco [${REPO_BLOCK}] removido (backup salvo)."
    else
        ok "Bloco [${REPO_BLOCK}] não estava presente."
    fi
}

# ---------- 2) Ativar módulo nct6687 ----------
enable_fan_module() {
    log "Ativando carregamento do módulo nct6687..."
    printf 'nct6687\n' > "$FAN_MODULE_CONF"
    ok "Módulo nct6687 configurado em ${FAN_MODULE_CONF}."
}

# ---------- 3) Listar assets do release ----------
fetch_asset_urls() {
    curl -fsSL "$API_URL" \
        | grep -oP '"browser_download_url":\s*"\K[^"]+' \
        | grep '\.pkg\.tar\.zst$'
}

# ---------- 4) Baixar um asset para o WORKDIR ----------
download_to_workdir() {
    local url=$1 fname
    fname=$(basename "$url")
    if [ -f "${WORKDIR}/${fname}" ]; then
        return 0
    fi
    log "Baixando ${fname}..."
    if ! curl -fL --progress-bar -o "${WORKDIR}/${fname}" "$url"; then
        warn "Falha ao baixar ${fname}"
        rm -f "${WORKDIR}/${fname}"
        return 1
    fi
}

# ---------- 4b) Remover versões antigas do meta ----------
cleanup_old_meta() {
    local keep=$1 f
    for f in "${WORKDIR}"/linux-cachyos-bc250-meta-*.pkg.tar.zst; do
        [ -e "$f" ] || continue
        if [ "$(basename "$f")" != "$keep" ]; then
            log "Removendo meta antigo do cache: $(basename "$f")"
            rm -f "$f"
        fi
    done
}

# ---------- 5) Encontrar URL de um pacote por nome + versão ----------
find_url_for_dep() {
    local dep=$1
    local pkgname="${dep%%[<>=]*}"
    [ -z "$pkgname" ] && pkgname="$dep"
    local constraint="${dep#"$pkgname"}"
    local want_ver=""

    local ver_re='^[<>=]*([0-9][^<>=]*)'
    if [[ "$constraint" =~ $ver_re ]]; then
        want_ver="${BASH_REMATCH[1]}"
    fi

    local matches
    matches=$(echo "$ALL_URLS" \
        | grep -E "/${pkgname}-[0-9][^/]*\.pkg\.tar\.zst$" \
        | sort -V || true)
    if [ -z "$matches" ]; then
        return 1
    fi

    if [ -n "$want_ver" ]; then
        local ver_re_escaped=${want_ver//./\\.}
        local exact
        exact=$(echo "$matches" \
            | grep -E "/${pkgname}-${ver_re_escaped}[-.]" \
            | head -1 || true)
        if [ -n "$exact" ]; then
            echo "$exact"
            return 0
        fi
    fi
    echo "$matches" | tail -1
}

# ---------- 6) Instalar todos os .pkg.tar.zst do WORKDIR ----------
attempt_install() {
    local files=("${WORKDIR}"/*.pkg.tar.zst)
    if [ ! -e "${files[0]}" ]; then
        return 1
    fi
    pacman -U --noconfirm --needed --noprogressbar "${files[@]}" 2>&1 < /dev/null
}

# ---------- 7) Extrair deps faltantes (PT + EN) ----------
extract_missing() {
    local input
    input=$(cat)
    {
        # Português e inglês com aspas duplas
        #   não é possível resolver "X"
        #   não foi possível satisfazer a dependência "X"
        #   cannot resolve "X"
        printf '%s\n' "$input" \
            | grep -oP '(?:resolver?|dependency|dependência)\s+"\K[^"]+' \
            || true
        # Inglês com aspas simples
        #   unable to satisfy dependency 'X'
        printf '%s\n' "$input" \
            | grep -oP "dependency\s+'\K[^']+" \
            || true
    } | sort -u
}

# ---------- 8) Loop principal ----------
install_bc250() {
    log "Consultando GitHub API para listar assets..."
    ALL_URLS=$(fetch_asset_urls || true)
    if [ -z "$ALL_URLS" ]; then
        die "Não foi possível listar assets. Verifique sua conexão."
    fi

    local meta_url
    meta_url=$(echo "$ALL_URLS" | grep -E "$META_PATTERN" | sort -V | tail -1 || true)
    if [ -z "$meta_url" ]; then
        die "Meta-pacote não encontrado no release '${RELEASE_TAG}'."
    fi
    log "Meta-pacote identificado: $(basename "$meta_url")"

    mkdir -p "$WORKDIR"
    download_to_workdir "$meta_url" || die "Falha ao baixar meta-pacote."
    cleanup_old_meta "$(basename "$meta_url")"

    # Atualiza a base de pacotes oficiais (necessário p/ resolver deps dos repos padrão)
    if ! pacman -Sy --noconfirm >/dev/null 2>&1; then
        warn "pacman -Sy falhou. Prosseguindo mesmo assim."
    fi

    local round=0 max_rounds=15 fallback_used=0
    while [ $round -lt $max_rounds ]; do
        round=$((round+1))
        log "Rodada ${round}/${max_rounds}: tentando instalar..."

        local output
        if output=$(attempt_install); then
            ok "Todos os pacotes instalados com sucesso."
            return 0
        fi

        echo "$output" | tail -20 | sed 's/^/    /'

        local missing
        missing=$(echo "$output" | extract_missing)

        if [ -z "$missing" ]; then
            if [ "$fallback_used" = "0" ]; then
                warn "Extração de deps falhou. Ativando fallback: baixar TODOS os assets."
                warn "Isso pode baixar vários GB. Se não quiser, cancele agora (Ctrl+C)."
                sleep 3
                fallback_used=1
                while IFS= read -r url; do
                    [ -z "$url" ] && continue
                    download_to_workdir "$url" || true
                done <<< "$ALL_URLS"
                continue
            fi
            warn "Fallback já foi usado. Intervenção manual necessária."
            return 1
        fi

        log "Dependências faltantes: $(echo "$missing" | tr '\n' ' ')"
        local any_downloaded=0
        while IFS= read -r dep; do
            [ -z "$dep" ] && continue
            local url
            if ! url=$(find_url_for_dep "$dep"); then
                warn "Asset não encontrado no release para: $dep"
                continue
            fi
            if download_to_workdir "$url"; then
                any_downloaded=1
            fi
        done <<< "$missing"

        if [ $any_downloaded -eq 0 ]; then
            die "Nenhum novo pacote pôde ser baixado. Veja os avisos acima."
        fi
    done
    die "Número máximo de rodadas (${max_rounds}) atingido."
}

# ---------- 9) Pós-instalação ----------
post_install() {
    log "Pacotes bc250 instalados:"
    pacman -Q 2>/dev/null | grep 'bc250' || warn "Nenhum pacote bc250 na lista."
    echo
    warn "Reinicie o sistema: sudo reboot"
    warn "Após reiniciar: uname -r  &&  lsmod | grep nct6687"
    echo
    warn "LEMBRETE (8 núcleos): o firmware SMU precisa estar patcheado"
    warn "para que a telemetria (temperaturas/clocks) seja lida corretamente."
}

# ---------- Main ----------
main() {
    echo "${C_BLU}==== Instalador CachyOS BC-250 (meta via GitHub) ====${C_RST}"
    remove_broken_repo
    enable_fan_module
    install_bc250
    post_install
    echo "${C_GRN}Concluído.${C_RST}"
}

main "$@"