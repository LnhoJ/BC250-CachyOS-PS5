#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
    exec sudo "$0" "$@"
fi

ORIGINAL_USER="${SUDO_USER:-$USER}"

SUDOERS_FILE="/etc/sudoers.d/99-bc250-temp-nopasswd"
cleanup_sudoers() {
    rm -f "$SUDOERS_FILE"
}
trap 'cleanup_sudoers; exit 0' INT TERM
trap cleanup_sudoers EXIT

rm -f "$SUDOERS_FILE"
echo "$ORIGINAL_USER ALL=(ALL) NOPASSWD: ALL" > "$SUDOERS_FILE"
chmod 0440 "$SUDOERS_FILE"
if ! visudo -c -f "$SUDOERS_FILE" &>/dev/null; then
    echo "Erro: arquivo sudoers inválido. Abortando."
    rm -f "$SUDOERS_FILE"
    exit 1
fi

if [[ -t 1 ]] && command -v tput &>/dev/null; then
    bold=$(tput bold)
    green=$(tput setaf 2)
    yellow=$(tput setaf 3)
    cyan=$(tput setaf 6)
    red=$(tput setaf 1)
    magenta=$(tput setaf 5)
    reset=$(tput sgr0)
else
    bold=""; green=""; yellow=""; cyan=""; red=""; magenta=""; reset=""
fi

QUADRO_WIDTH=50

info()  { echo -e "  ${cyan}>${reset}  $*"; }
ok()    { echo -e "  ${bold}${green}[OK]${reset}  $*"; }
warn()  { echo -e "  ${bold}${yellow}[!]${reset}  $*"; }
err()   { echo -e "  ${bold}${red}[ERRO]${reset}  $*" >&2; }

header() {
    local width=40 text="$*"
    local text_len=$(printf "%s" "$text" | wc -m)
    local left_pad=$(( (width - text_len) / 2 ))
    local right_pad=$(( width - text_len - left_pad ))
    local line=$(printf '%*s' "$width" '' | tr ' ' '=')
    echo -e "\n  ${bold}${cyan}${line}"
    printf "  ${bold}${cyan}%*s%s%*s${reset}\n" "$left_pad" "" "$text" "$right_pad" ""
    echo -e "  ${bold}${cyan}${line}\n"
}

subheader() {
    echo -e "\n  ${bold}${cyan}>>${reset}  $*"
}

sep() {
    echo -e "  ${cyan}---${reset}  $*"
}

print_quadro_border() {
    local corner="${1:-+}"
    printf "  ${bold}${green}%s" "$corner"
    printf '%*s' $((QUADRO_WIDTH-2)) '' | tr ' ' '-'
    printf "%s${reset}\n" "$corner"
}

print_quadro_line() {
    local text="$1"
    local len=$(printf "%s" "$text" | wc -m)
    local padding=$((QUADRO_WIDTH - len - 4))
    if (( padding < 0 )); then
        padding=0
        text="${text:0:$((QUADRO_WIDTH-4))}…"
    fi
    printf "  ${bold}${green}| %s%${padding}s |${reset}\n" "$text" ""
}

print_quadro_title() {
    print_quadro_border "+"
    print_quadro_line "$1"
    print_quadro_border "|"
}

spinner() {
    local pid=$1 spin='-\|/' i=0
    printf "\r  ${cyan}*${reset}  ${spin:0:1}"
    while kill -0 "$pid" 2>/dev/null; do
        i=$(( (i+1) % 4 ))
        printf "\r  ${cyan}*${reset}  ${spin:$i:1}"
        sleep .1
    done
    printf "\r  ${cyan}*${reset}  %-30s\r" ""
    echo ""
}

run_as_user() {
    sudo -u "$ORIGINAL_USER" bash -c "$*"
}

# ============================================================
# Acumulador unificado de parâmetros do kernel.
#   - Todos os módulos do script chamam add_kparam() para
#     agendar; nada é escrito no bootloader até apply_kernel_params().
#   - apply_kernel_params() é chamado UMA VEZ ao final (após a
#     seção do Kyty), garantindo uma única escrita em
#     /etc/default/limine e um único limine-update.
# ============================================================
declare -a KERNEL_EXTRA_PARAMS=()

add_kparam() {
    local p="$1"
    local existing
    for existing in "${KERNEL_EXTRA_PARAMS[@]:-}"; do
        [[ "$existing" == "$p" ]] && return 0
    done
    KERNEL_EXTRA_PARAMS+=("$p")
}

apply_kernel_params() {
    local limine="${1:-/etc/default/limine}"
    local cmdline_file="/etc/kernel/cmdline"

    # ---- Fallback: sem limine, escreve em /etc/kernel/cmdline ----
    if [[ ! -f "$limine" ]]; then
        warn "Arquivo $limine ausente — aplicando em $cmdline_file"
        mkdir -p "$(dirname "$cmdline_file")"
        touch "$cmdline_file"
        local p
        for p in "${KERNEL_EXTRA_PARAMS[@]}"; do
            grep -qxF -- "$p" "$cmdline_file" 2>/dev/null || echo "$p" >> "$cmdline_file"
        done
        return 0
    fi

    cp -a "$limine" "${limine}.bak.$(date +%Y%m%d-%H%M%S)"

    # ---- Extrai o conteúdo de TODAS as linhas KERNEL_CMDLINE[default] (= e +=) ----
    local merged=""
    local line
    while IFS= read -r line; do
        [[ "$line" =~ ^KERNEL_CMDLINE\[default\]\+?=\"(.*)\"$ ]] || continue
        merged+=" ${BASH_REMATCH[1]}"
    done < "$limine"
    merged="${merged# }"

    [[ -z "$merged" ]] && merged="$(cat /proc/cmdline)"

    # ---- Tokeniza e deduplica por chave (último valor vence) ----
    declare -A kv=()
    declare -a order=()
    local t k
    IFS=' ' read -ra toks <<< "$merged"
    for t in "${toks[@]}"; do
        [[ -z "$t" ]] && continue
        k="${t%%=*}"
        if [[ -z "${kv[$k]+x}" ]]; then order+=("$k"); fi
        kv[$k]="$t"
    done

    # ---- Aplica os parâmetros agendados (sobrescrevem existentes) ----
    local p
    for p in "${KERNEL_EXTRA_PARAMS[@]}"; do
        k="${p%%=*}"
        if [[ -z "${kv[$k]+x}" ]]; then order+=("$k"); fi
        kv[$k]="$p"
    done

    # ---- Normalização: mitigations e loglevel sempre no fim ----
    local -a new_order=()
    for k in "${order[@]}"; do
        [[ "$k" == "mitigations" || "$k" == "loglevel" ]] && continue
        new_order+=("$k")
    done
    [[ -n "${kv[mitigations]+x}" ]] && new_order+=("mitigations")
    [[ -n "${kv[loglevel]+x}"   ]] && new_order+=("loglevel")
    order=("${new_order[@]}")

    # ---- Reconstrói e escreve UMA ÚNICA linha ----
    local final=""
    for k in "${order[@]}"; do final+="${kv[$k]} "; done
    final="${final% }"

    awk '/^KERNEL_CMDLINE\[default\](=|\+=)/ { next } { print }' "$limine" > "${limine}.tmp"
    printf 'KERNEL_CMDLINE[default]="%s"\n' "$final" >> "${limine}.tmp"
    mv "${limine}.tmp" "$limine"

    ok "Kernel cmdline consolidado: ${#order[@]} parâmetro(s) em $limine (linha única)"
}

# ============================================================
# Criação de swapfile — versão unificada para os 3 branches
# (default, custom_path, device_file).
#   - $1 swapfile  : caminho final do arquivo swap
#   - $2 fs_base   : path cujo filesystem é inspecionado (btrfs vs outros)
#   - $3 is_default: "true" aplica o tratamento btrfs de /var/swap
# ============================================================
ensure_swapfile() {
    local swapfile="$1" fs_base="${2:-/}" is_default="${3:-false}"

    if swapon --show | grep -q "$swapfile"; then
        ok "Swap já ativo em $swapfile"
        return 0
    fi

    swapoff "$swapfile" 2>/dev/null || true
    rm -f "$swapfile" 2>/dev/null || true

    local fstype
    fstype=$(stat -f -c "%T" "$fs_base" 2>/dev/null || echo "unknown")

    if [[ "$fstype" == "btrfs" ]]; then
        if $is_default; then
            btrfs subvolume delete /var/swap 2>/dev/null || true
            btrfs subvolume create /var/swap
        fi
        btrfs filesystem mkswapfile --size 16G "$swapfile" >/dev/null 2>&1 &
        spinner $!
    else
        if $is_default; then
            mkdir -p "$(dirname "$swapfile")"
        fi
        dd if=/dev/zero of="$swapfile" bs=1M count=16384 status=none &
        spinner $!
        chmod 600 "$swapfile"
        mkswap "$swapfile" >/dev/null
    fi

    grep -q "$swapfile" /etc/fstab || echo "$swapfile none swap defaults,nofail 0 0" >> /etc/fstab
    swapon "$swapfile"
    ok "Swap criado e ativado em $swapfile (16 GB)"
}

header "Verificação de Dependências"
subheader "Helpers AUR"
MISSING=()
for cmd in yay paru; do
    if ! command -v "$cmd" &>/dev/null; then
        MISSING+=("$cmd")
    fi
done
if [[ ${#MISSING[@]} -gt 0 ]]; then
    err "Faltam helpers AUR: ${MISSING[*]}"
    err "Execute primeiro o script de instalação de repositórios."
    exit 1
fi
ok "Helpers AUR encontrados (yay, paru)"

header "Instalação do bc250-smu-oc"
subheader "Pipx"
if run_as_user "pipx list 2>/dev/null | grep -q 'bc250-smu-oc'"; then
    ok "bc250-smu-oc ja instalado"
else
    info "Clonando repositório..."
    if [[ -d /tmp/bc250_smu_oc ]]; then rm -rf /tmp/bc250_smu_oc; fi
    git clone https://github.com/bc250-collective/bc250_smu_oc.git /tmp/bc250_smu_oc >/dev/null 2>&1 &
    spinner $!
    cd /tmp/bc250_smu_oc
    chown -R "$ORIGINAL_USER:$ORIGINAL_USER" .
    info "Instalando com pipx..."
    run_as_user "pipx install . >/dev/null 2>&1" &
    spinner $!
    run_as_user "pipx ensurepath >/dev/null 2>&1" || true
    cd ~; rm -rf /tmp/bc250_smu_oc
    ok "bc250-smu-oc instalado com sucesso"
fi

# ============================================================
# Função reutilizável: aplica a config otimizada do Governor GPU.
# Idempotente. Usada na etapa cyan E novamente após o Cockpit,
# para garantir que o install.sh do Cockpit não sobrescreva.
# Pressupõe que o arquivo existe; se não tiver [load-target] ou
# [frequency-range], os sed dessas seções são no-op.
#
# Normaliza também dois parâmetros recomendados pelo Cockpit em
# kernels modernos (evitam conflito direto com a SMU do driver):
#   - set-method = "kernel"  : delega ao driver via sysfs, em vez de
#                              escrever direto no PCI config 0xb8.
#   - fix-metrics = false    : não faz polling manual na SMU Queue 3
#                              (msg 0x3c), evitando timeouts.
# ============================================================
apply_governor_config() {
    local cfg="$1"
    [[ -f "$cfg" ]] || return 0

    sed -i '/^\[load-target\]/,/^$/ {
        s/^upper = .*/upper = 0.40/
        s/^lower = .*/lower = 0.20/
    }' "$cfg"

    sed -i '/^\[frequency-range\]/,/^$/ {
        s/^\(min = \)[0-9]\+\(.*\)/\1350\2/
        s/^\(max = \)[0-9]\+\(.*\)/\11900\2/
    }' "$cfg"

    # ---- Recomendações do Cockpit: set-method e fix-metrics ----
    if grep -qE '^set-method[[:space:]]*=' "$cfg"; then
        sed -i 's/^set-method[[:space:]]*=.*/set-method = "kernel"/' "$cfg"
    else
        printf '\nset-method = "kernel"\n' >> "$cfg"
    fi
    if grep -qE '^fix-metrics[[:space:]]*=' "$cfg"; then
        sed -i 's/^fix-metrics[[:space:]]*=.*/fix-metrics = false/' "$cfg"
    else
        printf 'fix-metrics = false\n' >> "$cfg"
    fi

    sed -i '/^\[\[safe-points\]\]/,$ d' "$cfg"
    cat >> "$cfg" <<'EOF'
[[safe-points]]
frequency = 350
voltage = 700

[[safe-points]]
frequency = 700
voltage = 725

[[safe-points]]
frequency = 1000
voltage = 750

[[safe-points]]
frequency = 1250
voltage = 775

[[safe-points]]
frequency = 1500
voltage = 800

[[safe-points]]
frequency = 1700
voltage = 840

[[safe-points]]
frequency = 1900
voltage = 900

[[safe-points]]
frequency = 2100
voltage = 980
EOF
}

header "Configuração do Governador GPU"
subheader "Cyan Skillfish Governor SMU"
sep "Verificando instalação do pacote"
if pacman -Qq cyan-skillfish-governor-smu &>/dev/null; then
    ok "Pacote ja instalado: $(pacman -Q cyan-skillfish-governor-smu)"
else
    info "Instalando via yay..."
    run_as_user "yay -S --noconfirm cyan-skillfish-governor-smu >/dev/null 2>&1" &
    spinner $!
    if pacman -Qq cyan-skillfish-governor-smu &>/dev/null; then
        ok "Pacote instalado com sucesso"
    else
        warn "Falha na instalação do pacote. Tentando criar configuração manual..."
    fi
fi

CONFIG_FILE="/etc/cyan-skillfish-governor-smu/config.toml"
if [[ -f "$CONFIG_FILE" ]]; then
    sep "Aplicando parâmetros otimizados"
    apply_governor_config "$CONFIG_FILE"
    ok "Parâmetros aplicados: frequência 350-1900 MHz, carga 20%-40%, set-method=kernel, fix-metrics=false"

    echo ""
    print_quadro_title "Governor GPU"
    print_quadro_line "Frequência mínima : 350 MHz"
    print_quadro_line "Frequência máxima : 1900 MHz"
    print_quadro_line "set-method        : kernel"
    print_quadro_line "fix-metrics       : false"
    print_quadro_border "+"
    echo ""
else
    warn "Arquivo de configuração nao encontrado em $CONFIG_FILE"
    warn "Criando arquivo padrao com configurações otimizadas..."
    mkdir -p "$(dirname "$CONFIG_FILE")"
    cat > "$CONFIG_FILE" <<'EOF'
[load-target]
upper = 0.40
lower = 0.20

[frequency-range]
min = 350
max = 1900
EOF
    apply_governor_config "$CONFIG_FILE"
    ok "Arquivo de configuração criado manualmente"
fi

# Aplica imediatamente se o serviço estiver ativo, para que a
# troca de set-method/fix-metrics já valha sem esperar o Cockpit.
if systemctl is-active --quiet cyan-skillfish-governor-smu.service 2>/dev/null; then
    systemctl restart cyan-skillfish-governor-smu.service >/dev/null 2>&1 || true
    ok "cyan-skillfish-governor-smu.service reiniciado (aplica novas configs)"
fi

header "Configuração de Swap"

if swapon --show --noheadings | grep -q .; then
    info "Removendo swaps anteriores..."
    while read -r name _; do
        swapoff "$name" 2>/dev/null || true
        if [[ -f "$name" ]]; then
            rm -f "$name"
        fi
    done < <(swapon --show --noheadings --show=NAME)
    awk '$3 != "swap" { print }' /etc/fstab > /etc/fstab.tmp && mv /etc/fstab.tmp /etc/fstab
    ok "Swaps anteriores removidos"
fi

echo ""
echo -e "  ${bold}${yellow}Deseja criar o swap em uma localização diferente do padrão?${reset}"
echo -e "  (padrão: /var/swap/swapfile)"
read -p "  (s/N): " resp_swap_dif

if [[ ! "$resp_swap_dif" =~ ^[Ss]$ ]]; then
    SWAPFILE="/var/swap/swapfile"
    ensure_swapfile "$SWAPFILE" "/" true
    SWAP_LOCATION_TYPE="default"
else
    echo ""
    echo "  Escolha o tipo de localização:"
    echo "    1) Criar arquivo swap em uma partição/disco"
    echo "    2) Especificar um caminho personalizado (ex: /home/john/Downloads/)"
    read -p "  Opção (1/2): " tipo_loc

    if [[ "$tipo_loc" == "2" ]]; then
        read -p "  Digite o caminho desejado: " custom_path
        if [[ ! -d "$custom_path" ]]; then
            warn "Diretório '$custom_path' não existe. Criando..."
            mkdir -p "$custom_path" || { err "Falha ao criar diretório."; exit 1; }
        fi
        SWAPFILE="$custom_path/swapfile"
        ensure_swapfile "$SWAPFILE" "$custom_path" false
        SWAP_LOCATION_TYPE="custom_path"
    else
        echo ""
        echo "  Partições disponíveis:"
        mapfile -t partes < <(lsblk -n -o NAME,SIZE,TYPE,MOUNTPOINT -l | grep -E 'disk|part' | grep -v '^loop' | awk '{print NR") /dev/"$1, $2, $3, $4}')
        if [[ ${#partes[@]} -eq 0 ]]; then
            err "Nenhuma partição encontrada."
            exit 1
        fi
        for linha in "${partes[@]}"; do
            echo "    $linha"
        done

        read -p "  Escolha o número da partição: " part_num
        if ! [[ "$part_num" =~ ^[0-9]+$ ]] || (( part_num < 1 || part_num > ${#partes[@]} )); then
            err "Número inválido. Abortando."
            exit 1
        fi

        chosen_name=$(lsblk -n -o NAME,TYPE -l | grep -E 'disk|part' | grep -v '^loop' | awk '{print $1}' | sed -n "${part_num}p")
        chosen_dev="/dev/$chosen_name"
        if [[ ! -b "$chosen_dev" ]]; then
            err "Dispositivo $chosen_dev não encontrado."
            exit 1
        fi

        mount_point=$(lsblk -n -o MOUNTPOINT "$chosen_dev" 2>/dev/null | head -1)
        if [[ -z "$mount_point" ]]; then
            mount_point="/mnt/swap_part"
            mkdir -p "$mount_point"
            mount "$chosen_dev" "$mount_point" || { err "Falha ao montar $chosen_dev"; exit 1; }
            MOUNTED_BY_SCRIPT=true
        else
            MOUNTED_BY_SCRIPT=false
            ok "Partição já montada em $mount_point"
        fi

        SWAPFILE="$mount_point/swapfile"

        # Persiste a partição no fstab ANTES de criar o swapfile
        if $MOUNTED_BY_SCRIPT && ! swapon --show | grep -q "$SWAPFILE"; then
            grep -q "^$chosen_dev" /etc/fstab || echo "$chosen_dev $mount_point auto defaults,nofail 0 0" >> /etc/fstab
        fi

        ensure_swapfile "$SWAPFILE" "$mount_point" false
        SWAP_LOCATION_TYPE="device_file"
    fi
fi

sep "Ajustando vm.swappiness"
sysctl vm.swappiness=120 >/dev/null
echo "vm.swappiness=120" > /etc/sysctl.d/99-swappiness.conf
ok "swappiness definido como 120"

# ============================================================
# Configuração do Kernel — Fase 1: apenas AGENDAR parâmetros.
# A escrita efetiva no bootloader ocorre UMA única vez em
# apply_kernel_params(), após a seção do Kyty.
# ============================================================
header "Configuração do Kernel e Initcpio"
subheader "Parâmetros do kernel (agendados)"
USB_APLICADO="não"
add_kparam "mitigations=off"
add_kparam "loglevel=0"
add_kparam "systemd.zram=0"
add_kparam "zswap.enabled=1"
add_kparam "zswap.max_pool_percent=25"
add_kparam "zswap.compressor=lz4"
add_kparam "ttm.pages_limit=3670016"
add_kparam "usbcore.autosuspend=-1"
ok "Parâmetros agendados: mitigações off, zswap on, ttm, usbcore"

MKINITCPIO_CONF="/etc/mkinitcpio.conf"
if [[ -f "$MKINITCPIO_CONF" ]]; then
    subheader "Initramfs"
    add_module() { grep -q "$1" "$MKINITCPIO_CONF" || sed -i "s/^MODULES=(\(.*\))/MODULES=(\1 $1)/" "$MKINITCPIO_CONF"; }
    add_module "lz4"
    add_module "lz4_compress"

    info "Regenerando initramfs..."
    if command -v limine-mkinitcpio &>/dev/null; then
        limine-mkinitcpio >/dev/null 2>&1 &
        spinner $!
    else
        mkinitcpio -P >/dev/null 2>&1 &
        spinner $!
    fi
    ok "Initramfs reconstruido"
fi

header "Configuração USB (autosuspend)"
subheader "Regra udev"
UDEV_RULE="/etc/udev/rules.d/99-disable-usb-autosuspend.rules"
mkdir -p /etc/udev/rules.d
if [[ -f "$UDEV_RULE" ]]; then
    ok "Regra udev já existe: $UDEV_RULE"
else
    cat > "$UDEV_RULE" <<'EOF'
# Desativa o autosuspend USB para todos os dispositivos
ACTION=="add", SUBSYSTEM=="usb", TEST=="power/control", ATTR{power/control}="on"
EOF
    ok "Regra udev criada: $UDEV_RULE"
fi

info "Recarregando regras udev e reaplicando aos dispositivos USB..."
if command -v udevadm &>/dev/null; then
    udevadm control --reload-rules >/dev/null 2>&1 || true
    udevadm trigger --subsystem-match=usb --action=add >/dev/null 2>&1 || true
    ok "Regras udev recarregadas e reaplicadas"
else
    warn "udevadm não encontrado – regra será aplicada no próximo boot"
fi

CURRENT_AUTOSUSPEND=$(cat /sys/module/usbcore/parameters/autosuspend 2>/dev/null || echo "N/A")
info "usbcore.autosuspend atual: $CURRENT_AUTOSUSPEND (após reboot deve ser -1)"
USB_APLICADO="sim"

# ============================================================
# Integração do telemetry.sh (BC250-Cockpit-Pro)
#   - Clona em /opt (permanente) em vez de /tmp (volátil)
#   - Após o install.sh, corrige qualquer referência remanescente
#     a /tmp/BC250-Cockpit-Pro nos units e reinicia os serviços
# ============================================================
header "Instalação do BC250-Cockpit-Pro (Telemetria)"

TELEMETRY_STATUS="não instalado"

TELEM_DISTRO="unknown"
TELEM_DISTRO_LIKE="unknown"
if [ -f /etc/os-release ]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    TELEM_DISTRO="$ID"
    TELEM_DISTRO_LIKE="${ID_LIKE:-$ID}"
fi
info "Distribuição detectada: $TELEM_DISTRO (like: $TELEM_DISTRO_LIKE)"

subheader "Dependências de sistema"
TELEM_DEPS_LOG="/tmp/bc250-cockpit-deps.log"
case "$TELEM_DISTRO_LIKE" in
    *arch*|*cachyos*)
        info "Instalando dependências via pacman..."
        pacman -Syu --noconfirm --needed \
            git curl base-devel python python-pip \
            qt6-base qt6-declarative qt6-svg \
            cmake ninja >"$TELEM_DEPS_LOG" 2>&1 &
        spinner $!
        for pkg in git curl base-devel python python-pip qt6-base qt6-declarative qt6-svg cmake ninja; do
            if ! pacman -Qq "$pkg" >/dev/null 2>&1; then
                warn "Pacote ausente após instalação: $pkg"
            fi
        done
        ok "Dependências processadas (log: $TELEM_DEPS_LOG)"
        ;;
    *debian*|*ubuntu*)
        info "Instalando dependências via apt..."
        ( apt-get update && apt-get install -y \
            git curl build-essential python3 python3-pip \
            qt6-base-dev qt6-declarative-dev qt6-svg-dev \
            cmake ninja-build ) >"$TELEM_DEPS_LOG" 2>&1 &
        spinner $!
        ok "Dependências processadas (log: $TELEM_DEPS_LOG)"
        ;;
    *fedora*)
        info "Instalando dependências via dnf..."
        dnf install -y \
            git curl gcc-c++ make python3 python3-pip \
            qt6-qtbase-devel qt6-qtdeclarative-devel qt6-qtsvg-devel \
            cmake ninja-build >"$TELEM_DEPS_LOG" 2>&1 &
        spinner $!
        ok "Dependências processadas (log: $TELEM_DEPS_LOG)"
        ;;
    *)
        warn "Distribuição não suportada pela seção de telemetria: $TELEM_DISTRO_LIKE"
        warn "A seção prosseguirá tentando usar pacman por padrão (Arch-like)."
        ;;
esac

subheader "Clonando BC250-Cockpit-Pro em /opt (permanente)"
COCKPIT_DIR="/opt/BC250-Cockpit-Pro"
if [[ -d "$COCKPIT_DIR" ]]; then
    info "Diretório $COCKPIT_DIR já existe — removendo para reclonar limpo"
    rm -rf "$COCKPIT_DIR"
fi
mkdir -p "$(dirname "$COCKPIT_DIR")"

git clone https://github.com/Snk-B/BC250-Cockpit-Pro.git "$COCKPIT_DIR" >/dev/null 2>&1 &
spinner $!

if [[ ! -d "$COCKPIT_DIR" ]] || [[ ! -f "$COCKPIT_DIR/install.sh" ]]; then
    err "Falha ao clonar/obter repositório BC250-Cockpit-Pro em $COCKPIT_DIR"
    err "Verifique a conexão e tente novamente."
    TELEMETRY_STATUS="falhou (clone)"
else
    ok "Repositório clonado em $COCKPIT_DIR"
    chmod +x "$COCKPIT_DIR/install.sh"

    # Drivers DKMS opcionais (INSTALL_DKMS=true ./testconf.sh)
    if [[ "${INSTALL_DKMS:-false}" == "true" ]]; then
        subheader "Drivers DKMS (opcional)"

        if [[ ! -d "$COCKPIT_DIR/bc250-vrm-dkms" ]]; then
            ( cd "$COCKPIT_DIR" && git clone https://github.com/Hexxeh/bc250-vrm-dkms.git ) >/dev/null 2>&1 &
            spinner $!
        fi
        if ( cd "$COCKPIT_DIR/bc250-vrm-dkms" && make dkms-install ) >/tmp/bc250-vrm-dkms.log 2>&1; then
            modprobe bc250_vrm 2>/dev/null || true
            ok "bc250-vrm-dkms instalado"
        else
            warn "Falha ao instalar bc250-vrm-dkms (log: /tmp/bc250-vrm-dkms.log)"
        fi

        if [[ ! -d "$COCKPIT_DIR/bc250-memory-dkms" ]]; then
            ( cd "$COCKPIT_DIR" && git clone https://github.com/Hexxeh/bc250-memory-dkms.git ) >/dev/null 2>&1 &
            spinner $!
        fi
        if ( cd "$COCKPIT_DIR/bc250-memory-dkms" && make dkms-install ) >/tmp/bc250-memory-dkms.log 2>&1; then
            modprobe bc250_memory 2>/dev/null || true
            ok "bc250-memory-dkms instalado"
        else
            warn "Falha ao instalar bc250-memory-dkms (log: /tmp/bc250-memory-dkms.log)"
        fi

        modprobe nct6687 2>/dev/null || true
    else
        info "Drivers DKMS pulados (use INSTALL_DKMS=true para instalar)"
    fi

    # ------------------------------------------------------------
    # Executar instalador oficial
    #   - desativa pipefail/errexit durante a execução para que
    #     o rc do 'yes' (SIGPIPE=141) não mascare o rc do install.sh
    #   - se rc=141 mas os units existirem, considera SUCESSO
    # ------------------------------------------------------------
    subheader "Executando install.sh oficial"
    TELEM_INSTALL_LOG="/tmp/bc250-cockpit-install.log"

    if grep -qE 'read[[:space:]]+-?p|read[[:space:]]+[a-zA-Z_]|whiptail|dialog|pacman[[:space:]]+-S[^y]*[[:space:]][^-]' "$COCKPIT_DIR/install.sh" 2>/dev/null; then
        warn "install.sh contém prompts interativos — respostas automáticas (yes) serão fornecidas"
        warn "Log ao vivo: $TELEM_INSTALL_LOG (acompanhe as perguntas nele)"
    fi

    info "Executando install.sh (log ao vivo em $TELEM_INSTALL_LOG)..."
    echo ""

    set +o pipefail
    set +e
    ( cd "$COCKPIT_DIR" && yes | bash install.sh ) >"$TELEM_INSTALL_LOG" 2>&1 &
    INSTALL_PID=$!

    tail -n +1 -f "$TELEM_INSTALL_LOG" 2>/dev/null &
    TAIL_PID=$!

    wait "$INSTALL_PID"
    INSTALL_RC=$?

    kill "$TAIL_PID" 2>/dev/null || true
    wait "$TAIL_PID" 2>/dev/null || true

    set -o pipefail
    set -e

    echo ""
    if [[ $INSTALL_RC -eq 0 ]]; then
        ok "BC250-Cockpit-Pro instalado com sucesso"
        TELEMETRY_STATUS="instalado"
    elif [[ $INSTALL_RC -eq 141 ]]; then
        if systemctl list-unit-files 2>/dev/null | grep -qE '^(bc250-web|apu-telemetry)\.service'; then
            ok "BC250-Cockpit-Pro instalado (rc=141 do yes é benigno)"
            TELEMETRY_STATUS="instalado"
        else
            err "rc=141 do yes, mas os units bc250-web/apu-telemetry não existem"
            warn "Provável falha real. Últimas linhas do log:"
            tail -20 "$TELEM_INSTALL_LOG" 2>/dev/null | while IFS= read -r line; do
                echo "    $line"
            done
            TELEMETRY_STATUS="falhou (install)"
        fi
    else
        err "Falha ao executar install.sh (rc=$INSTALL_RC)"
        warn "Últimas linhas do log ($TELEM_INSTALL_LOG):"
        tail -20 "$TELEM_INSTALL_LOG" 2>/dev/null | while IFS= read -r line; do
            echo "    $line"
        done
        TELEMETRY_STATUS="falhou (install)"
    fi

    if [[ "$TELEMETRY_STATUS" == "instalado" ]]; then
        subheader "Validando caminhos dos services (fix /tmp → /opt)"
        FIXED=0
        for unit in bc250-web.service apu-telemetry.service; do
            unit_file="/etc/systemd/system/$unit"
            if [[ -f "$unit_file" ]] && grep -q '/tmp/BC250-Cockpit-Pro' "$unit_file"; then
                sed -i 's#/tmp/BC250-Cockpit-Pro#/opt/BC250-Cockpit-Pro#g' "$unit_file"
                info "Corrigido $unit (apontava para /tmp)"
                FIXED=1
            fi
        done

        if [[ $FIXED -eq 1 ]]; then
            systemctl daemon-reload
            ok "Units corrigidos para /opt/BC250-Cockpit-Pro"
        else
            ok "Units já apontam para caminhos permanentes"
        fi

        WEB_EXEC=$(systemctl cat bc250-web.service 2>/dev/null | awk -F'=' '/^ExecStart=/{print $2; exit}' | awk '{print $2}')
        if [[ -n "${WEB_EXEC:-}" ]] && [[ ! -f "$WEB_EXEC" ]]; then
            warn "ExecStart do bc250-web.service aponta para arquivo inexistente: $WEB_EXEC"
            warn "Localizando server.py real..."
            REAL_SERVER=$(find "$COCKPIT_DIR" -name 'server.py' -type f 2>/dev/null | head -1)
            if [[ -n "$REAL_SERVER" ]]; then
                warn "Encontrado: $REAL_SERVER"
                REAL_WD=$(dirname "$REAL_SERVER")
                sed -i "s#^WorkingDirectory=.*#WorkingDirectory=$REAL_WD#" /etc/systemd/system/bc250-web.service
                sed -i "s#^ExecStart=.*#ExecStart=/usr/bin/python3 $REAL_SERVER#" /etc/systemd/system/bc250-web.service
                systemctl daemon-reload
                ok "bc250-web.service ajustado para $REAL_SERVER"
            else
                warn "server.py não encontrado em $COCKPIT_DIR — instalação incompleta"
            fi
        fi

        WEB_USER=$(systemctl cat bc250-web.service 2>/dev/null | awk -F'=' '/^User=/{print $2; exit}')
        if [[ -n "${WEB_USER:-}" ]] && id "$WEB_USER" &>/dev/null; then
            chown -R "$WEB_USER:$WEB_USER" "$COCKPIT_DIR" 2>/dev/null || true
            ok "Posse ajustada: $COCKPIT_DIR pertence a $WEB_USER"
        fi

        info "Habilitando e (re)iniciando serviços..."
        systemctl daemon-reload
        systemctl enable bc250-web.service apu-telemetry.service >/dev/null 2>&1 || true
        systemctl restart apu-telemetry.service >/dev/null 2>&1 || true
        systemctl restart bc250-web.service >/dev/null 2>&1 || true
        sleep 2

        if systemctl is-active --quiet bc250-web.service; then
            ok "bc250-web.service ativo"
        else
            warn "bc250-web.service não está ativo — verifique:"
            warn "  systemctl status bc250-web.service --no-pager -l"
            warn "  journalctl -u bc250-web.service -n 50 --no-pager"
        fi
        if systemctl is-active --quiet apu-telemetry.service; then
            ok "apu-telemetry.service ativo"
        else
            warn "apu-telemetry.service não está ativo"
        fi
    fi
fi
# ============================================================
# Fim da integração do telemetry.sh
# ============================================================

# ------------------------------------------------------------
# Garante que a config do governor (cyan) prevaleça:
# o install.sh do Cockpit pode ter sobrescrito o config.toml.
# (o restart do serviço é feito UMA única vez na seção
#  "Ativação do Governor GPU", ao final do script)
# ------------------------------------------------------------
if [[ -f /etc/cyan-skillfish-governor-smu/config.toml ]]; then
    subheader "Reaplicando config do Governor (pós-Cockpit)"
    apply_governor_config /etc/cyan-skillfish-governor-smu/config.toml
    ok "Config do Governor restaurada (350-1900 MHz, set-method=kernel, fix-metrics=false)"
fi

# ============================================================
# Instalação: KytyPS5-Native (executada incondicionalmente)
#   - Adiciona repositório [bc250-cachyos] do MastaG
#   - Instala kernel linux-cachyos-bc250 + headers
#   - AGENDA parâmetros amdgpu.* (aplicação no final)
#   - Baixa AppImage no home do usuário real
# ============================================================
header "Instalação do KytyPS5-Native"
echo "  Esta etapa irá:"
echo "    • Adicionar o repositório [bc250-cachyos] ao pacman"
echo "    • Instalar o kernel linux-cachyos-bc250"
echo "    • Agendar parâmetros adicionais do kernel (amdgpu.*)"
echo "    • Baixar o AppImage do KytyPS5-Native no seu home"
echo ""

KTY_STATUS="não instalado"

ORIGINAL_HOME=$(getent passwd "$ORIGINAL_USER" | cut -d: -f6)
if [[ -z "$ORIGINAL_HOME" ]] || [[ ! -d "$ORIGINAL_HOME" ]]; then
    err "Não foi possível determinar o home de '$ORIGINAL_USER'"
    KTY_STATUS="falhou (home)"
else
    KTY_FAILED=""

    # ---------- Etapa 1: repositório [bc250-cachyos] ----------
    subheader "Repositório [bc250-cachyos]"
    if grep -q '^\[bc250-cachyos\]' /etc/pacman.conf; then
        ok "Repositório [bc250-cachyos] já existe"
    else
        if sed -i \
          -e '/^[[:space:]]*\[bc250-cachyos\][[:space:]]*$/,/^[[:space:]]*Server[[:space:]]*=[[:space:]]*https:\/\/github\.com\/MastaG\/linux-cachyos-bc250\/releases\/download\/repo[[:space:]]*$/d' \
          -e '/^[[:space:]]*\[cachyos-v3\][[:space:]]*$/i [bc250-cachyos]\nSigLevel = Optional TrustAll\nServer = https://github.com/MastaG/linux-cachyos-bc250/releases/download/repo\n' \
          /etc/pacman.conf; then
            ok "Repositório [bc250-cachyos] adicionado"
        else
            err "Falha ao editar /etc/pacman.conf"
            KTY_FAILED="repo"
        fi
    fi

    # ---------- Etapa 2: kernel linux-cachyos-bc250 ----------
    if [[ -z "$KTY_FAILED" ]]; then
        subheader "Kernel linux-cachyos-bc250"
        info "Sincronizando base de dados do pacman..."
        if ! pacman -Sy --noconfirm >/dev/null 2>&1; then
            warn "Falha ao sincronizar pacman (continuando...)"
        fi

        if pacman -Qi linux-cachyos-bc250 &>/dev/null; then
            ok "Kernel linux-cachyos-bc250 já instalado"
        else
            info "Instalando kernel + headers..."
            if ! pacman -S --noconfirm linux-cachyos-bc250 linux-cachyos-bc250-headers >/dev/null 2>&1; then
                err "Falha ao instalar kernel linux-cachyos-bc250"
                KTY_FAILED="kernel"
            else
                ok "Kernel linux-cachyos-bc250 + headers instalados"
            fi
        fi
    fi

    # ---------- Etapa 3: AGENDAR parâmetros do Kyty ----------
    # NOTA: amdgpu.bc250_gfx_eop_events=2 é ESSENCIAL para o KytyPS5-Native
    #       (roteia as interrupções EOP da GPU para o emulador; sem ele o
    #       jogo sofre SIGSEGV em runtimeLinker.cpp durante o carregamento).
    #       Os demais parâmetros bc250_* completam o conjunto exigido pelo
    #       KytyPS5-Native e pelo correto funcionamento da GPU BC250:
    #         - gfx_queues=2       : 2 filas gráficas (necessário p/ Kyty)
    #         - mtype_rw=1         : leitura/escrita via MTYPE (coerência)
    #         - tlb_flush_type=0   : flush de TLB por GFX (comportamento padrão)
    #         - flush_by_runlist=3 : flush por runlist (3 = por IB/runlist)
    # A escrita efetiva no Limine ocorre UMA vez em apply_kernel_params().
    if [[ -z "$KTY_FAILED" ]]; then
        subheader "Parâmetros do kernel do Kyty (agendados)"
        add_kparam "amdgpu.sched_policy=2"
        add_kparam "amdgpu.vm_update_mode=0"
        add_kparam "amdgpu.cwsr_enable=0"
        add_kparam "amdgpu.bc250_cc_write_mode=3"
        add_kparam "amdgpu.bc250_gfx_eop_events=2"
        add_kparam "amdgpu.bc250_gfx_queues=2"
        add_kparam "amdgpu.bc250_mtype_rw=1"
        add_kparam "amdgpu.bc250_tlb_flush_type=0"
        add_kparam "amdgpu.bc250_flush_by_runlist=3"
        ok "Parâmetros do Kyty agendados (sched, vm, cwsr, bc250_*)"
    fi

    # ---------- Etapa 4: AppImage KytyPS5-Native ----------
    if [[ -z "$KTY_FAILED" ]]; then
        subheader "Dependências e AppImage KytyPS5-Native"
        pacman -S --noconfirm python-pillow >/dev/null 2>&1 || warn "Falha ao instalar python-pillow"

        APP_DIR="$ORIGINAL_HOME/Applications"
        if ! mkdir -p "$APP_DIR"; then
            err "Falha ao criar $APP_DIR"
            KTY_FAILED="appdir"
        fi

        if [[ -z "$KTY_FAILED" ]]; then
            chown "$ORIGINAL_USER:$ORIGINAL_USER" "$APP_DIR" 2>/dev/null || true

            API_URL="https://api.github.com/repos/MastaG/KytyPS5-Native/releases/latest"
            DOWNLOAD_URL=$(curl -sf "$API_URL" 2>/dev/null \
                | grep "browser_download_url.*KytyPS5-Native-x86_64.AppImage" \
                | cut -d '"' -f 4 | head -n 1) || DOWNLOAD_URL=""

            APPIMAGE_PATH="$APP_DIR/KytyPS5-Native-x86_64.AppImage"

            if [[ -z "$DOWNLOAD_URL" ]]; then
                err "Não foi possível obter URL do AppImage (verifique a conexão)"
                KTY_FAILED="download"
            elif [[ -f "$APPIMAGE_PATH" ]]; then
                ok "AppImage já existe em $APPIMAGE_PATH"
            else
                info "Baixando AppImage de: $DOWNLOAD_URL"
                if wget -q -O "$APPIMAGE_PATH" "$DOWNLOAD_URL"; then
                    chmod +x "$APPIMAGE_PATH"
                    chown "$ORIGINAL_USER:$ORIGINAL_USER" "$APPIMAGE_PATH"
                    ok "AppImage baixado e instalado em $APPIMAGE_PATH"
                else
                    err "Falha no download do AppImage"
                    KTY_FAILED="download"
                fi
            fi
        fi
    fi

    # ---------- Etapa 5: instalador auxiliar (--install-helper) ----------
    if [[ -z "$KTY_FAILED" ]]; then
        subheader "Instalador auxiliar (--install-helper)"
        info "Configura helper GPU (kyty-lodhw), grupo render e desativa shrinker do zswap"

        if [[ -f /root/Applications/KytyPS5-Native-x86_64.AppImage ]]; then
            warn "Removendo cópia antiga em /root/Applications/"
            rm -f /root/Applications/KytyPS5-Native-x86_64.AppImage
            rmdir /root/Applications 2>/dev/null || true
        fi

        # 'sudo -u -H' garante que $HOME seja o do usuário alvo
        if sudo -u "$ORIGINAL_USER" -H "$APPIMAGE_PATH" --install-helper; then
            ok "Instalador auxiliar executado"
            warn "Faça logout/login após o reboot para o grupo 'render' surtir efeito"
        else
            warn "Falha ao executar --install-helper"
            warn "  Você pode rodar depois: $APPIMAGE_PATH --install-helper"
        fi
    fi

    if [[ -z "$KTY_FAILED" ]]; then
        KTY_STATUS="instalado"
        echo ""
        info "KytyPS5-Native instalado em: $APPIMAGE_PATH"
        info "Iniciar:       $APPIMAGE_PATH"
        info "Diagnóstico:   $APPIMAGE_PATH --doctor"
        warn "Este emulador NÃO inclui jogos, firmware ou chaves. Use apenas mídias obtidas legalmente."
    else
        KTY_STATUS="falhou ($KTY_FAILED)"
    fi
fi
# ============================================================
# Fim da instalação do KytyPS5-Native
# ============================================================

# ============================================================
# Aplicação CONSOLIDADA dos parâmetros do kernel
#   - Um único ponto de escrita em /etc/default/limine
#   - Um único limine-update
#   - Executado independentemente do Kyty ter sido instalado
#     (garante que os parâmetros base sempre valham)
# ============================================================
header "Aplicando Parâmetros do Kernel"
subheader "Limine (aplicação consolidada)"
if apply_kernel_params "/etc/default/limine"; then
    if command -v limine-update &>/dev/null; then
        limine-update >/dev/null 2>&1 &
        spinner $!
        ok "Limine atualizado (parâmetros valem no próximo boot)"
    else
        warn "limine-update não encontrado — verifique o bootloader manualmente"
    fi
fi

header "Configuração dos CUs"
subheader "umr e bc250-cu-live-manager"
if ! command -v umr >/dev/null 2>&1; then
    info "Instalando umr via yay..."
    run_as_user "yay -S --noconfirm umr >/dev/null 2>&1" &
    spinner $!
    ok "umr instalado"
else
    ok "umr ja presente"
fi

MANAGER="./bc250-cu-live-manager.sh"
if [ ! -f "$MANAGER" ]; then
    info "Baixando script do live manager..."
    curl -sL -o "$MANAGER" "https://raw.githubusercontent.com/WinnieLV/bc250-cu-live-manager/refs/heads/main/bc250-cu-live-manager.sh" &
    spinner $!
fi
chmod +x "$MANAGER"
info "Liberando todos os CUs..."
bash "$MANAGER" --yes enable all >/dev/null 2>&1 &
spinner $!
ok "CUs liberados"

echo ""
echo "  ${bold}${yellow}ATENÇÃO: Todos os CUs foram liberados (40 CUs).${reset}"
echo "  Execute agora o FurMark (ou outro teste de estresse) por alguns segundos."
echo "  Observe se há instabilidades. Caso haja, não torne permanente."
CU_STATUS="não"
read -p "  ${cyan}?${reset}  Após o teste, digite 's' para tornar permanente ou 'n' para cancelar: " resp
if [[ "$resp" =~ ^[Ss]$ ]]; then
    info "Instalando serviço..."
    bash "$MANAGER" --yes install-service >/dev/null 2>&1 &
    spinner $!
    info "Escrevendo tabela de serviços..."
    bash "$MANAGER" --yes write-service-table >/dev/null 2>&1 &
    spinner $!
    ok "Configurado como serviço (CUs liberados)"
    CU_STATUS="sim"
else
    warn "Liberação de CUs interrompida pelo utilizador"
    echo "  ${yellow}Operação cancelada. A liberação é temporária.${reset}"
fi

# ============================================================
# Governador GPU — Ativação e persistência
#   'restart' = stop + start: recarrega o config.toml reaplicado
#   após o Cockpit e garante o serviço rodando. Em seguida,
#   pergunta ao usuário se está estável e, em caso afirmativo,
#   habilita (enable) o serviço no boot.
# ============================================================
header "Ativação do Governor GPU (cyan-skillfish-governor-smu)"

if systemctl restart cyan-skillfish-governor-smu.service 2>/dev/null; then
    ok "cyan-skillfish-governor-smu.service iniciado (config recarregada)"
    echo ""
    echo -e "  ${bold}${yellow}Verifique se o sistema está estável com o governor ativo.${reset}"
    echo "  Execute seus testes (jogos, FurMark, uso normal) e observe se há travamentos."
    echo ""
    read -p "  ${cyan}?${reset}  Está estável e deseja tornar o governor permanente (enable)? (s/N): " resp_gov
    if [[ "$resp_gov" =~ ^[Ss]$ ]]; then
        systemctl enable cyan-skillfish-governor-smu.service >/dev/null 2>&1 \
            && ok "Governor habilitado (persistente no boot)" \
            || err "Falha ao habilitar cyan-skillfish-governor-smu.service"
    else
        warn "Governor iniciado, mas NÃO habilitado — não persistirá após reboot"
    fi
else
    err "Falha ao iniciar cyan-skillfish-governor-smu.service"
    warn "  Verifique: systemctl status cyan-skillfish-governor-smu.service --no-pager -l"
fi

header "Resumo da Configuração"
print_quadro_border "+"
print_quadro_line "BC250 - Configurações Aplicadas"
print_quadro_line ""
print_quadro_line "BC250-SMU-OC          : instalado"
print_quadro_line "Governor GPU          : instalado (350-1900 MHz)"
print_quadro_line "Governor set-method   : kernel"
print_quadro_line "Governor fix-metrics  : false"
if [[ "$SWAP_LOCATION_TYPE" == "default" ]]; then
    print_quadro_line "Swap                  : 16 GB (/var/swap/swapfile)"
elif [[ "$SWAP_LOCATION_TYPE" == "custom_path" ]]; then
    print_quadro_line "Swap                  : 16 GB (${SWAPFILE})"
else
    print_quadro_line "Swap                  : partição ${chosen_dev}"
fi
print_quadro_line "Swappiness            : 120"
print_quadro_line "TTM pages limit       : 14 GB (3670016)"
print_quadro_line "Mitigações e RDSeed   : desativados"
print_quadro_line "ZSWAP                 : ativado (lz4, 25%)"
print_quadro_line "USB autosuspend       : ${USB_APLICADO} (-1 + udev)"
print_quadro_line "Kernel params (count) : ${#KERNEL_EXTRA_PARAMS[@]}"
print_quadro_line "Cockpit (Telemetria)  : ${TELEMETRY_STATUS}"
print_quadro_line "KytyPS5-Native        : ${KTY_STATUS}"
if [[ "$KTY_STATUS" == "instalado" ]]; then
    print_quadro_line "amdgpu Kyty params    : sched=2, eop_events=2"
    print_quadro_line "amdgpu BC250 params   : q=2,mtype=1,tlb=0,fl=3"
fi
print_quadro_line "CUs liberados         : ${CU_STATUS}"
print_quadro_border "+"

echo ""
if [[ "$TELEMETRY_STATUS" == "instalado" ]]; then
    info "Cockpit disponível em: http://localhost:8090"
    info "Código-fonte em: /opt/BC250-Cockpit-Pro (permanente, sobrevive a reboots)"
    info "Verifique os serviços com: systemctl status apu-telemetry.service bc250-web.service"
else
    warn "Telemetria/Cockpit não foi instalada com sucesso (${TELEMETRY_STATUS})"
    warn "Log completo: /tmp/bc250-cockpit-install.log"
    warn "Para investigar:"
    warn "  grep -inE 'error|fail|not found|denied' /tmp/bc250-cockpit-install.log"
    warn "  tail -60 /tmp/bc250-cockpit-install.log"
fi
info "Configuração da BC250 concluída com sucesso! Reinicie para aplicar todas as mudanças."

exit 0