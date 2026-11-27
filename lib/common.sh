# shellcheck shell=bash
# shellcheck disable=SC2034,SC1090,SC1091
# 仅兼容 bash/zsh（使用 [[ ]]、(( ))、${var:0:N} 等 bash 专属语法），不兼容 POSIX sh

# 定义日志级别常量
LOG_LEVEL_ERROR=0
LOG_LEVEL_WARNING=1
LOG_LEVEL_INFO=2
LOG_LEVEL_SUCCESS=3
LOG_LEVEL_FILE=4

# 定义颜色代码
COLOR_RED='\033[0;31m'
COLOR_YELLOW='\033[0;33m'
COLOR_GREEN='\033[0;32m'
COLOR_RESET='\033[0m'

_log() {
    local level=$1
    shift
    local message="$*"
    local level_name
    local color

    case $level in
    "$LOG_LEVEL_ERROR")
        level_name="ERROR"
        color="$COLOR_RED"
        ;;
    "$LOG_LEVEL_WARNING")
        level_name="WARNING"
        color="$COLOR_YELLOW"
        ;;
    "$LOG_LEVEL_INFO")
        level_name="INFO"
        color="$COLOR_RESET"
        ;;
    "$LOG_LEVEL_SUCCESS")
        level_name="SUCCESS"
        color="$COLOR_GREEN"
        ;;
    "$LOG_LEVEL_FILE")
        level_name="FILE"
        color="$COLOR_RESET"
        ;;
    *)
        level_name="UNKNOWN"
        color="$COLOR_RESET"
        ;;
    esac

    if [[ ${CURRENT_LOG_LEVEL:-$LOG_LEVEL_INFO} -ge $level ]]; then
        if [[ $level -eq $LOG_LEVEL_FILE ]]; then
            # 输出到日志文件，不使用颜色
            echo "[${level_name}] $(date '+%Y-%m-%d %H:%M:%S') - $message" >>"${LOG_FILE:-/tmp/tmp.log}"
        else
            # 输出到终端，使用颜色
            echo -e "${color}[${level_name}] $(date '+%Y-%m-%d %H:%M:%S')${COLOR_RESET} - $message" >&2
        fi
    fi
}

_check_commands() {
    # 检查必要的命令是否可用
    for cmd in "$@"; do
        if ! command -v "$cmd" &>/dev/null; then
            _log $LOG_LEVEL_ERROR "$cmd command not found. Please install $cmd."
            return 1
        fi
    done
}

_check_disk_space() {
    local required_space_gb=$1
    # 检查磁盘空间
    local available_space
    available_space=$(df -k . | awk 'NR==2 {print $4}')
    local required_space=$((required_space_gb * 1024 * 1024)) # 转换为 KB
    if [[ $available_space -lt $required_space ]]; then
        _log $LOG_LEVEL_ERROR "Not enough disk space. Required: ${required_space_gb}GB, Available: $((available_space / 1024 / 1024))GB"
        return 1
    fi
    _log $LOG_LEVEL_INFO "Sufficient disk space available. Required: ${required_space_gb}GB, Available: $((available_space / 1024 / 1024))GB"
}

_check_downloaded_script() {
    # 校验下载的 shell 脚本：非空 + 首行 shebang + bash 语法可解析（防 200 错误页 / 截断 / 伪装内容）
    local file="$1"
    [ -s "$file" ] || return 1
    bash -n "$file" 2>/dev/null || return 1
}

_fmt_dur() {
    # 秒 → 累计时长 H/M/S（如 0h01m05s）
    local s=$1
    printf '%dh%02dm%02ds' $((s / 3600)) $(((s / 60) % 60)) $((s % 60))
}

_now_ms() {
    # 当前时间毫秒数（整数）。bash>=5 用 EPOCHREALTIME；GNU date 支持 %3N；否则退化为整秒
    local out sec us
    if [[ -n "${EPOCHREALTIME:-}" ]]; then
        sec=${EPOCHREALTIME%.*}
        us=${EPOCHREALTIME#*.}
        us=${us:-0}
        printf '%d' "$((10#$sec * 1000 + 10#$us / 1000))"
        return
    fi
    out="$(date +%s%3N 2>/dev/null)"
    if [[ "$out" =~ ^[0-9]+$ ]]; then
        printf '%s' "$out"
        return
    fi
    printf '%d' "$((SECONDS * 1000))"
}

dry_run_note() {
    # dry-run 辅助（--dry）：打印将要执行的命令，不执行。
    # 用法: dry_run_note "<完整命令>"
    # 非 dry-run 下为空操作；dry-run 下输出统一前缀 [dry-run] 的 note。
    ${G_DRY_RUN:-false} || return 0
    _msg note "[dry-run] $*"
}

dry_run_skip() {
    # dry-run 守卫：dry-run 下打印将要执行的整段说明并返回 0（跳过真实执行），
    # 非 dry-run 下返回 1（继续执行）。用于收掉 "if G_DRY_RUN; then <note>; return 0; fi" 的块。
    # 用法: dry_run_skip "跳过原因/描述" && return 0
    ${G_DRY_RUN:-false} || return 1
    _msg note "[dry-run] $*"
    return 0
}

# 阶段横幅状态（_stage_start_ms 由 deploy.sh 在脚本开始时初始化；_stage_num 为 common 模块私有）
_stage_start_ms=0
_stage_num=0
## 当前阶段名与阶段起始时间：stage_done 据此把本阶段耗时写入 stage_event
_stage_label=""
_stage_start_stage_ms=0

_t() {
    # 双语结构化字符串：_t "中文" "English"
    # Only for framework sentences we own; technical content stays single-language.
    # Output language: zh|en. Priority: CLI --lang (_msg_lang_val) > ENV_LANG (deploy.env) > zh
    # _msg_lang_val 由 deploy.sh parse_args 直接赋值（模块加载晚于参数解析，勿在此初始化）
    if [ "${_msg_lang_val:-${ENV_LANG:-zh}}" = zh ]; then
        printf '%s' "$1"
    else
        printf '%s' "$2"
    fi
}

_display_width() {
    # 计算字符串在终端中的显示宽度（CJK/emoji 等多字节字符按 2 列计），用于阶段横幅对齐补位
    local s="$1" i bytes w=0
    for ((i = 0; i < ${#s}; i++)); do
        bytes=$(printf '%s' "${s:i:1}" | wc -c | tr -d '[:space:]')
        w=$((w + (bytes > 1 ? 2 : 1)))
    done
    printf '%d' "$w"
}

_msg() {
    local level="${1:-none}" prefix color_on color_off='\033[0m' msg timestamp rule
    case "$level" in
    anchor)
        ## 流程锚点: 唯一带时间戳的位置（BEGIN/END/里程碑）
        color_on='\033[1;37m'
        timestamp="$(date +%T)"
        ;;
    stage)
        ## 阶段横幅: 序号自动递增，右侧为从脚本开始（_stage_start_ms 锚点）到当前的累计耗时。
        ## 注意: 是"累计"不是"距上一阶段"。原始语义如此，勿改成阶段差值——差值会让快速阶段显示 +0s，
        ## 且各阶段差值不直观。累计值单调递增，任何阶段都能直接看出脚本已运行多久。
        ((++_stage_num))
        local cum_ms
        cum_ms=$(( $(_now_ms) - _stage_start_ms ))
        shift
        msg="$*"
        _stage_label="$msg"
        _stage_start_stage_ms="$(_now_ms)"
        if [ "${silent_mode:-0}" -eq 0 ]; then
            local left="▶ STAGE ${_stage_num} · ${msg:0:40}"
            local pad=$((58 - $(_display_width "$left")))
            ((pad < 1)) && pad=1
            printf '\033[1;36m%s\033[0m\033[0;36m%*s\033[0m\n' "$left" "$pad" "$(_fmt_dur "$((cum_ms / 1000))")"
        fi
        return 0
        ;;
    none) return 0 ;;
    note) prefix='⋯ '; color_on='\033[2m' ;;
    task) prefix='· '; color_on='' ;;
    ok) prefix='✓ '; color_on='\033[0;32m' ;;
    warn) prefix='! '; color_on='\033[0;33m' ;;
    error) prefix='✗ '; color_on='\033[0;31m' ;;
    question) color_on='\033[0;35m' ;;
    log)
        timestamp="$(date +%F\ %T)"
        msg="$2"
        shift 2
        if [ -d "$(dirname "${msg}")" ]; then
            echo "$timestamp - $*" | tee -a "$msg"
        else
            echo "$timestamp - $*"
        fi
        return
        ;;
    *) return 0 ;;
    esac

    if [[ "$level" == anchor ]]; then
        [ "$#" -gt 1 ] && shift
        msg="[$timestamp] $*"
    else
        [ "$#" -gt 1 ] && shift
        msg="$*"
    fi
    if [ "${silent_mode:-0}" -eq 0 ]; then
        printf "%b%s%s%b\n" "$color_on" "$prefix" "$msg" "$color_off"
    else
        return 0
    fi
}

stage_done() {
    # 阶段结论：每个 stage_* 结束时恰好输出一条绿色完成行，规则集中在这里
    # $1 结果码（0=成功）；$2 中文结论；$3 英文结论
    # 失败不打（由调用方或内部 error 行承担）；干跑不打——干跑只报计划，不宣称完成
    # 阶段内部的过程信息一律用 _msg task/note，禁止用 _msg ok，否则一个阶段出现多条绿线
    # 无论成败都把本阶段耗时写入 stage_event（失败也需要有记录，才能回答"慢在哪一段"）
    local rc="${1}" zh="${2}" en="${3}" dur_s=0
    if declare -F _db_stage_event >/dev/null 2>&1; then
        [[ "${_stage_start_stage_ms:-0}" -gt 0 ]] && dur_s=$(( ($(_now_ms) - _stage_start_stage_ms) / 1000 ))
        _db_stage_event "${_stage_label:-unknown}" "${rc}" "${dur_s}"
    fi
    [[ "${rc}" -eq 0 ]] || return 0
    [[ "${G_DRY_RUN:-false}" == true ]] && return 0
    _msg ok "$(_t "${zh}" "${en}")"
}

_check_root() {
    # use_sudo 语义（勿改勿加兜底）：root → 空串（直接执行）；非 root 有 sudo 权限 → sudo
    # 警告：调用点一律用 $use_sudo，禁止写成 ${use_sudo:-sudo} —— CI/容器以 root 运行且无 sudo，
    #       sudo 兜底必炸（曾因 _install_aws 用 ${use_sudo:-sudo} 导致 "sudo: command not found"）。
    #       同理 root 分支不可 unset use_sudo（unset 与空串都会被 :- 兜底误判）
    ${already_check_root:-false} && return 0
    case "$(id -u)" in
    0)
        use_sudo=""
        ;;
    *)
        if sudo -l &>/dev/null; then
            use_sudo=sudo
            echo "Not root but has sudo privileges."
        else
            _msg error "Permission denied: $USER lacks sudo privileges"
            echo "Action required: Configure sudo access via visudo"
            return 1
        fi
        ;;
    esac

    if _set_package_manager; then
        already_check_root=true
        return 0
    fi

    _msg error "Failed to detect package manager."
    return 1
}

_check_distribution() {
    if [ -r /etc/os-release ]; then
        . /etc/os-release
        # lsb_dist="${ID,,}"
        lsb_dist="$(echo "${ID:-}" | tr '[:upper:]' '[:lower:]')"
    else
        lsb_dist=$(
            case "$OSTYPE" in
            solaris*) echo "solaris" ;;
            darwin*) echo "macos" ;;
            linux*) echo "linux" ;;
            bsd*) echo "bsd" ;;
            msys*) echo "windows" ;;
            cygwin*) echo "alsowindows" ;;
            *) echo "unknown" ;;
            esac
        )
    fi
    lsb_dist="${lsb_dist:-unknown}"
    _msg task "distribution: ${lsb_dist}${VERSION_ID:+ ${VERSION_ID}}, arch: $(uname -m)"
}

_check_cmd() {
    if [[ "$1" == install ]]; then
        shift
        local updated=0
        for c in "$@"; do
            if ! command -v "$c" &>/dev/null; then
                _check_root
                if [[ $updated -eq 0 && "${apt_update:-0}" -eq 1 ]]; then
                    ${cmd_pkg-} update -yqq
                    updated=1
                fi
                pkg=$c
                [[ "$c" == strings ]] && pkg=binutils
                $cmd_pkg install -y "$pkg"
            fi
        done
    else
        command -v "$@"
    fi
}

_set_package_manager() {
    for pkg_manager in apt apt-get yum dnf microdnf pacman apk brew; do
        if command -v "$pkg_manager" &>/dev/null; then
            case $pkg_manager in
            apt | apt-get)
                cmd_pkg="$use_sudo apt-get"
                cmd_pkg_install="$cmd_pkg install -yqq"
                apt_update=1
                ;;
            yum | dnf | microdnf)
                cmd_pkg="$use_sudo $pkg_manager"
                cmd_pkg_install="$cmd_pkg install -y"
                ;;
            pacman)
                cmd_pkg="$use_sudo pacman"
                cmd_pkg_install="$cmd_pkg -S --noconfirm"
                ;;
            apk)
                cmd_pkg="$use_sudo apk"
                cmd_pkg_install="$cmd_pkg add --no-cache"
                ;;
            brew)
                cmd_pkg="brew"
                cmd_pkg_install="$cmd_pkg install"
                ;;
            esac
            return 0
        fi
    done
    _msg error "No supported package manager found."
    return 1
}

_install_packages() {
    [ "$#" -eq 0 ] && return 0
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install packages: $*"
        return 0
    fi
    if ! _check_root >/dev/null; then
        _msg error "_install_packages: package manager initialization failed."
        return 1
    fi
    _set_mirror os
    # Set non-interactive installation environment variables
    if [[ "${cmd_pkg:-}" == *"apt-get"* ]]; then
        export DEBIAN_FRONTEND=noninteractive
        export DEBCONF_NONINTERACTIVE_SEEN=true
    fi

    if [[ "${apt_update:-0}" -eq 1 ]]; then
        $cmd_pkg update -yqq
        apt_update=0
    fi
    if [[ -z "${cmd_pkg_install:-}" ]]; then
        _msg error "_install_packages: cmd_pkg_install is not set."
        return 1
    fi
    $cmd_pkg_install "${@}"
}

_check_timezone() {
    ## 时区 UTC 改 CST
    local time_zone='Asia/Shanghai'
    _msg task "Check timezone $time_zone."
    if timedatectl show --property=Timezone --value | grep -q "^$time_zone$"; then
        _msg task "Timezone is already set to $time_zone."
    else
        _msg task "Setting timezone to $time_zone."
        $use_sudo timedatectl set-timezone "$time_zone"
    fi
}

_get_yes_no() {
    local read_yes_no
    read -rp "${1:-Confirm the action?} [y/N] " -n 1 read_yes_no
    [[ ${read_yes_no,,} == y ]] && return 0 || return 1
}

_get_random_password() {
    # 去除易混淆字符（0/O/o、1/I/l）后的字符集
    local chars='ABCDEFGHJKMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789'
    local bits=${1:-14} password_rand="" raw gen
    # 依次尝试各种随机源，直到有一个产出足够长度的密码
    for gen in openssl dd head od; do
        case $gen in
        openssl)
            command -v openssl >/dev/null 2>&1 || continue
            raw=$(openssl rand -base64 128 2>/dev/null)
            ;;
        dd)
            raw=$(LC_ALL=C dd if=/dev/urandom bs=1 count=128 2>/dev/null | LC_ALL=C base64)
            ;;
        head)
            raw=$(LC_ALL=C head -c 128 /dev/urandom | LC_ALL=C base64)
            ;;
        od)
            raw=$(LC_ALL=C od -An -N 128 -t x1 /dev/urandom)
            ;;
        esac
        [ -n "$raw" ] || continue
        password_rand=$(printf '%s' "$raw" | LC_ALL=C tr -dc "$chars" | head -c "$bits")
        [ "${#password_rand}" -ge "$bits" ] && break
    done

    # 兜底：shell 内建 RANDOM + 时间戳摘要（几乎任何环境都可用）
    if [ "${#password_rand}" -lt "$bits" ]; then
        local cmd_hash seed="" i=0
        cmd_hash=$(command -v sha256sum || command -v md5sum || command -v shasum || command -v md5)
        if [ -n "$cmd_hash" ]; then
            while [ "${#seed}" -lt 256 ] && [ "$i" -lt 8 ]; do
                seed+="$RANDOM$(date +%s)$RANDOM"
                i=$((i + 1))
            done
            password_rand=$(printf '%s' "$seed" | "$cmd_hash" | LC_ALL=C base64 | LC_ALL=C tr -dc "$chars" | head -c "$bits")
        fi
    fi

    if [ "${#password_rand}" -ge "$bits" ]; then
        printf '%s' "$password_rand"
    else
        echo "Failed to generate random password" >&2
        return 1
    fi
}

_get_current_ip() {
    _check_distribution >/dev/null
    case "$lsb_dist" in
    macos)
        ip4_current=$(curl -x '' -4 --connect-timeout 10 -fsSL 4.ipw.cn)
        c=0
        while [ -z "$ip6_current" ]; do
            ((++c))
            case $c in
            1) ip6_current=$(curl -x '' -6 --connect-timeout 10 -fsSL 6.ipw.cn | tail -n 1) ;;
            2) ip6_current=$(ifconfig en0 | awk '/inet6.*temporary/ {print $2}' | head -n 1) ;;
            *) break ;;
            esac
        done
        ;;
    *)
        if grep -i -q 'ID="openwrt2"' /etc/os-release; then
            . /lib/functions/network.sh
            network_flush_cache
            network_find_wan NET_IF
            network_get_ipaddr NET_ADDR "${NET_IF}"
            ip4_current="${NET_ADDR}"
            network_find_wan6 NET_IF
            network_get_ipaddr6 NET_ADDR "${NET_IF}"
            ip6_current="${NET_ADDR}"
        else
            ip4_current=$(ip -4 addr list scope global "${wan_device:-pppoe-wan}" | awk '/inet/ {print $2}' | head -n 1)
            ip6_current=$(ip -6 addr list scope global "${wan_device:-pppoe-wan}" | awk '/inet6/ {print $2}' | head -n 1)
        fi
        ;;
    esac
    _msg ok "get current IPv4: $ip4_current"
    _msg ok "get current IPv6: $ip6_current"
}

_install_jmeter() {
    if [ "$1" != "upgrade" ] && command -v jmeter >/dev/null; then
        return
    fi
    _msg ok "Installing JMeter..."
    local ver_jmeter='5.4.1'
    local temp_file
    temp_file=$(mktemp)

    ## 6. Asia, 31. Hong_Kong, 70. Shanghai
    if ! command -v java >/dev/null; then
        _msg ok "Installing Java..."
        export DEBIAN_FRONTEND=noninteractive
        export DEBCONF_NONINTERACTIVE_SEEN=true
        export TZ=Asia/Shanghai

        # Set timezone
        echo "tzdata tzdata/Areas select Asia" | $use_sudo debconf-set-selections
        echo "tzdata tzdata/Zones/Asia select Shanghai" | $use_sudo debconf-set-selections

        # Update and install Java
        $use_sudo apt-get update -qq
        $use_sudo apt-get install -qq tzdata openjdk-17-jdk

        unset DEBIAN_FRONTEND DEBCONF_NONINTERACTIVE_SEEN TZ
    fi

    # Download and install JMeter
    local url="https://archive.apache.org/dist/jmeter/binaries/apache-jmeter-${ver_jmeter}.zip"
    curl -sSL -o "$temp_file" "$url"
    $use_sudo unzip -q "$temp_file" -d /usr/local/
    $use_sudo ln -sf "/usr/local/apache-jmeter-${ver_jmeter}" /usr/local/jmeter
    rm -f "$temp_file"

    # Add JMeter to PATH
    echo "export PATH=\$PATH:/usr/local/jmeter/bin" | $use_sudo tee -a /etc/profile.d/jmeter.sh
    source /etc/profile.d/jmeter.sh
}

_install_k6() {
    # 安装或升级 k6（性能测试工具，单二进制）
    if [ "$1" != "upgrade" ] && command -v k6 >/dev/null; then
        return
    fi
    _msg ok "Installing k6"
    local temp_file
    temp_file="$(mktemp)"

    local os arch
    case "$OSTYPE" in
    darwin*) os="darwin" ;;
    linux*) os="linux" ;;
    *) _msg error "Unsupported operating system: $OSTYPE" && return 1 ;;
    esac
    arch="$(uname -m | tr '[:upper:]' '[:lower:]')"
    case "$arch" in
    x86_64 | x64 | amd64) arch="amd64" ;;
    aarch64 | arm64) arch="arm64" ;;
    *) _msg warn "Unknown architecture: $arch, using amd64" && arch="amd64" ;;
    esac

    local ver url
    ver="$(curl -fsSL https://api.github.com/repos/grafana/k6/releases/latest |
        grep -o '"tag_name": *"[^"]*"' | sed 's/.*": *"//;s/"//')"
    if [ -z "$ver" ]; then
        _msg error "Failed to fetch k6 latest version"
        rm -f "$temp_file"
        return 1
    fi
    url="https://github.com/grafana/k6/releases/download/${ver}/k6-${ver}-${os}-${arch}.tar.gz"

    if curl -fsSLo "$temp_file" "$url"; then
        _msg ok "Extracting k6"
        tar -C "$(dirname "$temp_file")" -xzf "$temp_file" k6
        $use_sudo install -m 0755 "$(dirname "$temp_file")/k6" /usr/local/bin/k6
        _msg ok "k6 installed successfully"
    else
        _msg error "failed to download and install k6"
        rm -f "$temp_file"
        return 1
    fi
    rm -f "$temp_file"
}

_install_wg() {
    if [ "$1" != "upgrade" ] && command -v wg >/dev/null; then
        return
    fi
    if [ -z "${cmd_pkg_install:-}" ]; then
        _msg error "_install_wg: cmd_pkg_install is not set. Run _check_root first."
        return 1
    fi
    # 包名按官方文档 wireguard.com/install：
    #   Ubuntu/Debian(apt) : `apt install wireguard`（meta 包：内核模块 + 工具）
    #   CentOS/RHEL<9(elrepo): kmod-wireguard + wireguard-tools
    #   Fedora/Arch/Alpine/brew 等 : 内核>=5.6 已内置 wireguard，仅 wireguard-tools（无 wireguard 包）
    case "${lsb_dist-}" in
    centos | alinux | openEuler)
        $cmd_pkg install -y epel-release elrepo-release
        $cmd_pkg install -y yum-plugin-elrepo
        $cmd_pkg install -y kmod-wireguard wireguard-tools
        ;;
    debian | ubuntu)
        $cmd_pkg_install wireguard
        ;;
    *)
        $cmd_pkg_install wireguard-tools
        ;;
    esac
    $use_sudo modprobe wireguard
}

_install_ossutil() {
    # 如果已安装且不是升级则直接返回
    if [ "$1" != "upgrade" ] && command -v ossutil >/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install ossutil (download + install to /usr/local/bin)"
        return 0
    fi

    # 确定版本和命令
    local ver=2 cmd=/usr/local/bin/ossutil
    if [[ "${2:-2}" = 1 || "${2:-2}" = v1 ]]; then
        local ver='' cmd=/usr/local/bin/ossutil1
    fi

    # 获取系统类型
    _check_distribution
    local os=${lsb_dist/ubuntu/linux}
    os=${os/centos/linux}
    os=${os/macos/mac}

    # 下载安装到临时目录，避免污染当前目录
    local url_doc="https://help.aliyun.com/zh/oss/developer-reference/install-ossutil$ver"
    local url_down temp_dir bin_path
    url_down=$(curl -fsSL "$url_doc" | grep -oE 'href="[^\"]+"' | grep -o "https.*ossutil.*${os}-amd64\.zip")
    temp_dir=$(mktemp -d)
    if [ -z "$url_down" ] || ! (cd "$temp_dir" && curl -fLo ossu.zip "$url_down" && unzip -qq -o -j ossu.zip); then
        _msg error "Failed to download/extract ossutil"
        rm -rf "$temp_dir"
        return 1
    fi
    bin_path=$(find "$temp_dir" -maxdepth 1 -type f -name 'ossutil*' -print -quit)
    if [ -z "$bin_path" ]; then
        _msg error "ossutil binary not found in archive"
        rm -rf "$temp_dir"
        return 1
    fi
    _msg ok "Installing to $cmd"
    $use_sudo install -m 0755 "$bin_path" "$cmd"

    # 创建版本软链接
    _msg ok "Creating symlink /usr/local/bin/oss${ver:-1} to $cmd"
    $use_sudo ln -sf "$cmd" "/usr/local/bin/oss${ver:-1}"

    # 清理并显示版本
    _msg ok "Showing version"
    if [[ "${ver:-2}" = 2 ]]; then
        $cmd version
    else
        $cmd --version
    fi
    rm -rf "$temp_dir"
}

_install_aliyun_cli() {
    if [ "$1" != "upgrade" ] && command -v aliyun >/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install aliyun CLI (aliyuncli.alicdn.com/install.sh)"
        return 0
    fi
    _check_distribution

    _msg ok "Installing/Upgrading Alibaba Cloud CLI using official installer script"

    # Prefer official one-line installer (recommended by Alibaba Cloud)
    # 下载到临时目录并做内容校验（防 200 错误页 / 截断 / 伪装内容），再在临时目录内执行（官方脚本会 curl -O 污染当前目录）
    local temp_dir temp_file
    temp_dir=$(mktemp -d)
    temp_file="$temp_dir/install.sh"
    if curl -fsSL https://aliyuncli.alicdn.com/install.sh -o "$temp_file" 2>/dev/null; then
        if _check_downloaded_script "$temp_file"; then
            if (cd "$temp_dir" && bash install.sh); then
                _msg ok "Alibaba Cloud CLI installed/updated via official installer"
                rm -rf "$temp_dir"
                return 0
            fi
            _msg warn "Official installer failed or is not usable; falling back to direct CDN download"
        else
            _msg warn "Official installer content invalid (empty or not a shell script); falling back to direct CDN download"
        fi
    else
        _msg warn "Official installer download failed; falling back to direct CDN download"
    fi
    rm -rf "$temp_dir"

    # Fallback: construct CDN URL based on OS and ARCH
    local os=${lsb_dist/ubuntu/linux}
    os=${os/centos/linux}
    local arch
    arch=$(uname -m)
    local arch_name
    case "$arch" in
    x86_64 | amd64) arch_name="amd64" ;;
    aarch64 | arm64) arch_name="arm64" ;;
    *) arch_name="amd64" ;;
    esac

    local url_down
    if [[ "$os" == "macos" ]]; then
        url_down="https://aliyuncli.alicdn.com/aliyun-cli-macosx-latest-universal.tgz"
    elif [[ "$os" == "linux" ]]; then
        url_down="https://aliyuncli.alicdn.com/aliyun-cli-linux-latest-${arch_name}.tgz"
    else
        local url="https://help.aliyun.com/zh/cli/install-cli-on-${os}"
        url_down=$(curl -fsSL "$url" | grep -oE 'href="[^" ]+"' | grep -o "https.*aliyun-cli.*${os}.*\.tgz" || true)
    fi

    if [ -z "$url_down" ]; then
        url_down="https://aliyuncli.alicdn.com/aliyun-cli-linux-latest-amd64.tgz"
    fi

    # Download, extract, and install
    local temp_dir
    temp_dir=$(mktemp -d)
    if ! curl -fLo "$temp_dir/aly.tgz" "$url_down"; then
        _msg error "Failed to download aliyun cli from $url_down"
        rm -rf "$temp_dir"
        return 1
    fi

    tar -xzf "$temp_dir/aly.tgz" -C "$temp_dir"

    local extracted="$temp_dir/aliyun"
    if [ ! -f "$extracted" ]; then
        extracted=$(find "$temp_dir" -type f -name aliyun -print -quit || true)
    fi

    if [ -z "$extracted" ]; then
        _msg error "Failed to find aliyun binary in the archive"
        rm -rf "$temp_dir"
        return 1
    fi

    local cmd=/usr/local/bin/aliyun
    _msg ok "Installing to $cmd"
    $use_sudo install -m 0755 "$extracted" "$cmd"
    _msg ok "Showing version"
    "$cmd" version | head -n 1
    rm -rf "$temp_dir"
}

_install_flarectl() {
    if [ "$1" != "upgrade" ] && command -v flarectl >/dev/null; then
        return
    fi
    _msg ok "Installing flarectl"
    local temp_file
    temp_file="$(mktemp)"

    # 检查系统类型
    _check_distribution
    local os
    case "$OSTYPE" in
    darwin*) os="darwin" ;;
    linux*) os="linux" ;;
    *) _msg error "Unsupported operating system: $OSTYPE" && return 1 ;;
    esac

    # 标准化架构名称
    local arch
    arch=$(uname -m | tr '[:upper:]' '[:lower:]')
    case "$arch" in
    x86_64 | x64 | amd64) arch="amd64" ;;
    aarch64 | arm64) arch="arm64" ;;
    *)
        if [ "$arch" != "amd64" ]; then
            _msg warn "Unknown architecture: $arch, using amd64"
            arch="amd64"
        fi
        ;;
    esac

    local ver
    ver="$(
        curl -sS https://api.github.com/repos/cloudflare/cloudflare-go/releases |
            jq -r '[.[] | select(.assets[].browser_download_url | contains("/flarectl_"))] | .[0] | .tag_name'
    )"
    local url="https://github.com/cloudflare/cloudflare-go/releases/download/${ver}/flarectl_${ver#v}_${os}_${arch}.tar.gz"

    if curl -fsSLo "$temp_file" "$url"; then
        _msg ok "Extracting flarectl"
        tar -C "$(dirname "$temp_file")" -xzf "$temp_file" flarectl
        _msg ok "Installing to /usr/local/bin/flarectl"
        $use_sudo install -m 0755 "$(dirname "$temp_file")/flarectl" /usr/local/bin/flarectl
        _msg ok "flarectl installed successfully"
        _msg ok "Showing version"
        flarectl -version
    else
        _msg error "failed to download and install flarectl"
        return 1
    fi
    rm -f "$temp_file" "$(dirname "$temp_file")/flarectl"
}

_install_kubectl() {
    if [ "$1" != "upgrade" ] && command -v kubectl >/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install kubectl (dl.k8s.io/release/stable.txt)"
        return 0
    fi
    _msg ok "Installing kubectl..."
    local os arch
    case "$OSTYPE" in
    darwin*) os="darwin" ;;
    linux*) os="linux" ;;
    *) _msg error "Unsupported operating system: $OSTYPE" && return 1 ;;
    esac
    case "$(uname -m | tr '[:upper:]' '[:lower:]')" in
    x86_64 | x64 | amd64) arch="amd64" ;;
    aarch64 | arm64) arch="arm64" ;;
    *) arch="amd64" ;;
    esac
    local ver cmd temp_dir
    ver=$(curl -sL https://dl.k8s.io/release/stable.txt)
    cmd=/usr/local/bin/kubectl
    temp_dir=$(mktemp -d)
    curl -fsSL --retry 3 --retry-delay 2 -o "$temp_dir/kubectl" "https://dl.k8s.io/release/${ver}/bin/${os}/${arch}/kubectl" || {
        _msg error "Failed to download kubectl"
        rm -rf "$temp_dir"
        return 1
    }
    curl -fsSL --retry 3 --retry-delay 2 -o "$temp_dir/kubectl.sha256" "https://dl.k8s.io/release/${ver}/bin/${os}/${arch}/kubectl.sha256"
    local shasum_cmd shasum_flag=''
    if command -v sha256sum >/dev/null 2>&1; then
        shasum_cmd=sha256sum
    elif command -v shasum >/dev/null 2>&1; then
        shasum_cmd=shasum
        shasum_flag='-a 256'
    else
        _msg error "sha256sum/shasum not found"
        rm -rf "$temp_dir"
        return 1
    fi
    local expected actual
    expected=$(tr -d '[:space:]' <"$temp_dir/kubectl.sha256")
    actual=$($shasum_cmd ${shasum_flag:+"$shasum_flag"} "$temp_dir/kubectl" | awk '{print $1}')
    if [ -n "$expected" ] && [ "$expected" = "$actual" ]; then
        _msg ok "Installing to $cmd"
        $use_sudo install -m 0755 "$temp_dir/kubectl" "$cmd"
        _msg ok "Showing version"
        "$cmd" version --client
    else
        _msg error "kubectl checksum mismatch"
        rm -rf "$temp_dir"
        return 1
    fi
    rm -rf "$temp_dir"
}

_install_shellcheck() {
    local flag="$1"
    if [ "$flag" != "upgrade" ] && command -v shellcheck >/dev/null; then
        return
    fi
    _msg ok "Installing shellcheck..."
    if command -v brew >/dev/null; then
        brew install shellcheck
        return
    fi

    if _check_root >/dev/null; then
        case "${cmd_pkg:-}" in
        *apt-get*)
            $cmd_pkg update -yqq
            $cmd_pkg_install shellcheck && return 0
            ;;
        *yum* | *dnf*)
            $cmd_pkg install -y shellcheck && return 0
            ;;
        *pacman*)
            $cmd_pkg_install shellcheck && return 0
            ;;
        *apk*)
            $cmd_pkg_install shellcheck && return 0
            ;;
        esac
    fi

    _msg ok "Installing shellcheck from GitHub release..."
    local temp_file download_url os arch release_info tar_dir
    temp_file=$(mktemp)
    os=$(uname | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m)
    case "$arch" in
    x86_64 | amd64) arch="x86_64" ;;
    aarch64 | arm64) arch="aarch64" ;;
    *) arch="x86_64" ;;
    esac
    release_info=$(curl -fsSL https://api.github.com/repos/koalaman/shellcheck/releases/latest) || true
    download_url=$(printf '%s' "$release_info" | grep -Eo "https://[^\"]+shellcheck-[0-9.]+\.${os}\.${arch}\.tar\.xz" | head -n 1) || true
    if [ -z "$download_url" ]; then
        _msg error "Failed to determine shellcheck download URL"
        rm -f "$temp_file"
        return 1
    fi
    curl -fsSL -o "$temp_file" "$download_url"
    tar_dir=$(mktemp -d)
    tar -xJf "$temp_file" -C "$tar_dir"
    $use_sudo install -m 0755 "$tar_dir"/*/shellcheck /usr/local/bin/shellcheck
    rm -rf "$temp_file" "$tar_dir"
    _msg ok "Showing version"
    shellcheck --version
}

_install_shfmt() {
    local flag="$1"
    if [ "$flag" != "upgrade" ] && command -v shfmt >/dev/null; then
        return
    fi
    _msg ok "Installing shfmt..."
    if command -v brew >/dev/null; then
        brew install shfmt
        return
    fi

    if _check_root >/dev/null; then
        case "${cmd_pkg:-}" in
        *apt-get*)
            $cmd_pkg update -yqq
            $cmd_pkg_install shfmt && return 0
            ;;
        *yum* | *dnf*)
            $cmd_pkg install -y shfmt && return 0
            ;;
        *pacman*)
            $cmd_pkg_install shfmt && return 0
            ;;
        *apk*)
            $cmd_pkg_install shfmt && return 0
            ;;
        esac
    fi

    _msg ok "Installing shfmt from GitHub release..."
    local temp_file download_url os arch release_info tar_dir
    temp_file=$(mktemp)
    os=$(uname | tr '[:upper:]' '[:lower:]')
    arch=$(uname -m)
    case "$arch" in
    x86_64 | amd64) arch="amd64" ;;
    aarch64 | arm64) arch="arm64" ;;
    *) arch="amd64" ;;
    esac
    release_info=$(curl -fsSL https://api.github.com/repos/mvdan/sh/releases/latest) || true
    download_url=$(printf '%s' "$release_info" | grep -Eo "https://[^\"]+shfmt_[0-9.]+_${os}_${arch}\.tar\.gz" | head -n 1) || true
    if [ -z "$download_url" ]; then
        _msg error "Failed to determine shfmt download URL"
        rm -f "$temp_file"
        return 1
    fi
    curl -fsSL -o "$temp_file" "$download_url"
    tar_dir=$(mktemp -d)
    tar -xzf "$temp_file" -C "$tar_dir"
    $use_sudo install -m 0755 "$tar_dir"/shfmt /usr/local/bin/shfmt
    rm -rf "$temp_file" "$tar_dir"
    _msg ok "Showing version"
    shfmt --version
}

_install_helm() {
    if [ "$1" != "upgrade" ] && command -v helm >/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install helm (get-helm-3)"
        return 0
    fi
    _msg ok "Installing helm..."
    local temp_file
    temp_file="$(mktemp)"
    local cmd=/usr/local/bin/helm
    curl -fsSLo "$temp_file" https://raw.githubusercontent.com/helm/helm/master/scripts/get-helm-3
    if ! _check_downloaded_script "$temp_file"; then
        _msg error "Failed to download or invalid helm install script"
        rm -f "$temp_file"
        return 1
    fi
    export HELM_INSTALL_DIR=/usr/local/bin
    $use_sudo bash "$temp_file"
    rm -f "$temp_file"
    _msg ok "Showing version"
    "$cmd" version
}

_install_tencent_cli() {
    local flag="$1"
    if [ "$flag" != "upgrade" ] && command -v tccli >/dev/null; then
        return
    fi
    _msg ok "install tencent cli..."
    _set_mirror python
    python3 -m pip install tccli
    _msg ok "Showing version"
    if ! command -v tccli >/dev/null; then
        _msg warn "tccli command not found in PATH after installation"
        return 1
    fi
    tccli --version
}

_install_pipx() {
    local flag="${1:-}"
    if [ "$flag" != "upgrade" ]; then
        command -v pipx >/dev/null 2>&1 && return
    fi

    _msg ok "Installing pipx..."
    _set_mirror python

    if _check_root >/dev/null && [[ "${cmd_pkg:-}" == *"apt-get"* ]]; then
        _msg ok "Installing pipx via apt-get..."
        $cmd_pkg update -yqq
        if $cmd_pkg_install pipx; then
            _msg ok "pipx is installed successfully via apt-get"
            return 0
        fi
    fi

    _msg error "failed to install pipx"
    return 1
}

_install_terraform() {
    if [ "$1" != "upgrade" ] && command -v terraform >/dev/null; then
        return
    fi
    _msg ok "Installing terraform..."
    if ! command -v apt-get >/dev/null; then
        _msg error "_install_terraform: only Debian/Ubuntu (apt-get) is supported"
        return 1
    fi
    $use_sudo apt-get update -qq && $use_sudo apt-get install -yqq gnupg software-properties-common curl
    curl -fsSL --retry 3 --retry-delay 2 https://apt.releases.hashicorp.com/gpg |
        gpg --dearmor |
        $use_sudo tee /usr/share/keyrings/hashicorp-archive-keyring.gpg >/dev/null 2>&1
    echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" |
        $use_sudo tee /etc/apt/sources.list.d/hashicorp.list >/dev/null 2>&1
    $use_sudo apt-get update -qq
    $use_sudo apt-get install -yqq terraform >/dev/null
    # terraform version
    _msg ok "terraform installed successfully!"
    _msg ok "Showing version"
    terraform version
}

_install_aws() {
    if [ "$1" != "upgrade" ] && command -v aws >/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install aws cli + eksctl"
        return 0
    fi
    _msg ok "Installing aws cli..."
    local temp_dir
    temp_dir=$(mktemp -d)
    case "$OSTYPE" in
    darwin*)
        curl -fsSLo "$temp_dir/AWSCLIV2.pkg" "https://awscli.amazonaws.com/AWSCLIV2.pkg"
        $use_sudo installer -pkg "$temp_dir/AWSCLIV2.pkg" -target /
        ;;
    linux*)
        curl -fsSLo "$temp_dir/aws.zip" "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip"
        unzip -qq "$temp_dir/aws.zip" -d "$temp_dir"
        $use_sudo "$temp_dir/aws/install" --bin-dir /usr/local/bin/ --install-dir /usr/local/ --update
        ;;
    *)
        _msg error "Unsupported operating system: $OSTYPE"
        rm -rf "$temp_dir"
        return 1
        ;;
    esac
    ## install eksctl / 安装 eksctl
    local cmd=/usr/local/bin/eksctl
    curl -fsSL --retry 3 --retry-delay 2 "https://github.com/weaveworks/eksctl/releases/latest/download/eksctl_$(uname -s)_amd64.tar.gz" | tar xz -C "$temp_dir"
    _msg ok "Installing to $cmd"
    $use_sudo install -m 0755 "$temp_dir/eksctl" "$cmd"
    rm -rf "$temp_dir"
    _msg ok "Showing version"
    "$cmd" version
}

_install_python_gitlab() {
    local flag="$1"
    if [ "$flag" != "upgrade" ]; then
        command -v gitlab >/dev/null && return
        if command -v pipx >/dev/null 2>&1 && pipx list 2>/dev/null | grep -q "package python-gitlab"; then
            return
        fi
        if python3 -m pip show --quiet python-gitlab >/dev/null 2>&1; then
            return
        fi
    fi
    _msg ok "Installing python3 gitlab api..."
    _set_mirror python
    _install_pipx
    if pipx install --force --python python3 --include-deps python-gitlab; then
        _msg ok "python-gitlab is installed successfully via pipx"
        return 0
    fi
    _msg error "failed to install python-gitlab"
    return 1
}


_install_glab() {
    ## 安装 glab（GitLab 官方 CLI，单二进制，驱动 GitLab pipeline/API；替代 python-gitlab）
    local flag="${1:-}"
    if [[ "$flag" != "upgrade" ]] && command -v glab >/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install glab (gitlab-org/cli release)"
        return 0
    fi
    _msg ok "Installing glab (GitLab CLI)..."

    ## GitLab CLI 官方发布包: 仅提供 deb/rpm/apk 及部分 tar.gz；Debian/Ubuntu 用 deb，macOS 用 brew/mise 不覆盖
    local os arch pkg_url
    case "$OSTYPE" in
    darwin*)
        if command -v brew >/dev/null 2>&1; then
            brew install glab >/dev/null && return 0
        fi
        _msg error "glab: macOS 请用 brew/mise 安装"
        return 1
        ;;
    linux*) os="linux" ;;
    *) _msg error "glab: unsupported OS $OSTYPE" && return 1 ;;
    esac
    case "$(uname -m | tr '[:upper:]' '[:lower:]')" in
    x86_64 | x64 | amd64) arch="amd64" ;;
    aarch64 | arm64) arch="arm64" ;;
    *) _msg error "glab: unsupported arch $(uname -m)" && return 1 ;;
    esac

    ## 拉取最新版本号（gitlab-org/cli releases API；latest 端点匿名 404，用列表取首个）
    local ver
    ver=$(curl -s --max-time 15 "https://gitlab.com/api/v4/projects/gitlab-org%2Fcli/releases?per_page=5" \
        | grep -o '"tag_name":"[^"]*"' | head -1 | sed 's/.*:"//;s/"//' 2>/dev/null)
    [ -n "$ver" ] || { _msg error "glab: failed to fetch latest version" && return 1; }
    ## 去掉 tag 前缀 v，下载路径/文件名均不含 v（如 v1.116.0 -> 1.116.0）
    local ver_nov="${ver#v}"
    local ver_esc="${ver_nov//./%2E}"
    ## 官方 tar.gz URL（deb 包在 CI 上下载内容不可靠，统一用单二进制包）
    pkg_url="https://gitlab.com/api/v4/projects/gitlab-org%2Fcli/packages/generic/glab/${ver_esc}/glab_${ver_esc}_${os}_${arch}%2Etar%2Egz"

    local temp_file temp_dir
    temp_file="$(mktemp)"
    temp_dir="$(mktemp -d)"
    if ! curl -fsSL --retry 3 --retry-delay 2 -o "$temp_file" "$pkg_url"; then
        _msg error "glab: download failed: $pkg_url"
        rm -rf "$temp_file" "$temp_dir"
        return 1
    fi
    if ! tar -xzf "$temp_file" -C "$temp_dir"; then
        _msg error "glab: tarball corrupted (not a valid tar.gz)"
        rm -rf "$temp_file" "$temp_dir"
        return 1
    fi
    rm -f "$temp_file"
    if ! $use_sudo install -m 0755 "$temp_dir/bin/glab" /usr/local/bin/glab; then
        _msg error "glab: install to /usr/local/bin failed"
        rm -rf "$temp_dir"
        return 1
    fi
    rm -rf "$temp_dir"
    _msg ok "glab installed successfully"
    glab --version
    return 0
}

_install_python_element() {
    local flag="$1"
    ## TODO: matrix-nio 是纯库无 CLI，pipx install 恒失败
    # matrix-nio 是一个库，不提供命令行工具，所以只需要检查包是否安装
    if [ "$flag" != "upgrade" ] && python3 -m pip show --quiet matrix-nio >/dev/null 2>&1; then
        return
    fi
    _msg ok "Installing python3 element api..."
    _set_mirror python
    _install_pipx
    if pipx install --force --python python3 --include-deps matrix-nio; then
        _msg ok "matrix-nio is installed successfully via pipx"
        return 0
    fi
    _msg error "failed to install matrix-nio"
    return 1
}

_install_docker() {
    if [ "$1" != "upgrade" ] && command -v docker &>/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install docker (curl -fsSLo - https://get.docker.com)"
        return 0
    fi
    _msg ok "Installing docker"
    local temp_file
    temp_file=$(mktemp)
    curl -fsSLo "$temp_file" https://get.docker.com
    if ! _check_downloaded_script "$temp_file"; then
        _msg error "Failed to download or invalid docker install script"
        rm -f "$temp_file"
        return 1
    fi
    if "${IS_CHINA:-false}"; then
        $use_sudo bash "$temp_file" --mirror Aliyun
    else
        $use_sudo bash "$temp_file"
    fi

    _msg ok "Showing version"
    docker --version
    rm -f "$temp_file"
}

_install_podman() {
    if [ "$1" != "upgrade" ] && command -v podman &>/dev/null; then
        return
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] install podman (apt-get install podman)"
        return 0
    fi
    _msg ok "Installing podman"
    $use_sudo apt-get update -qq
    $use_sudo apt-get install -yqq podman >/dev/null
    _msg ok "Showing version"
    podman --version
}

_notify_wecom() {
    local wecom_key="$1"
    local wecom_msg="${2:-wecom_msg undefined}"
    local wecom_api="https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=${wecom_key}"
    local escaped
    # 只转义双引号与真实换行；不转义反斜杠——否则外部调用方传字面 \n（原版靠 JSON 解析成换行）会被双重转义成字面文本
    escaped=${wecom_msg//\"/\\\"}
    escaped=${escaped//$'\n'/\\n}
    local payload="{\"msgtype\": \"text\", \"text\": {\"content\": \"${escaped}\"}}"
    curl -fsSL -X POST -H 'Content-Type: application/json' \
        -d "$payload" "$wecom_api"
    echo
}

_set_mirror() {
    if "${IS_CHINA:-false}"; then
        echo "Running in China, setting mirrors for $1"
    else
        return 0
    fi
    _check_root || return
    local mirror_url f
    case ${1:-none} in
    os)
        mirror_url="mirrors.ustc.edu.cn"
        for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.sources /etc/apk/repositories; do
            [ -f "$f" ] || continue
            $use_sudo sed -i -e "s@deb.debian.org@${mirror_url}@g" -e "s@archive.ubuntu.com@${mirror_url}@g" -e "s@dl-cdn.alpinelinux.org@${mirror_url}@g" "$f"
        done
        ;;
    composer)
        mirror_url="https://mirrors.aliyun.com/composer/"
        composer config -g repo.packagist composer "$mirror_url"
        mkdir -p /var/www/.composer /.composer
        chown -R 1000:1000 /var/www/.composer /.composer /tmp/cache /tmp/config.json /tmp/auth.json
        ;;
    node)
        # mirror_url=https://mirrors.ustc.edu.cn/node/
        # mirror_url=http://mirrors.cloud.tencent.com/npm/
        # mirror_url=https://mirrors.huaweicloud.com/repository/npm/
        mirror_url=https://registry.npmmirror.com/
        yarn config set registry $mirror_url
        npm config set registry $mirror_url
        ;;
    python)
        mirror_url=https://pypi.tuna.tsinghua.edu.cn/simple
        python3 -m pip config set global.index-url $mirror_url
        ;;
    *)
        echo "Nothing to do."
        ;;
    esac
}

get_oom_score() {
    ## 取 OOM score 最高的 15 个进程
    printf "%-8s %-19s %s\n" "OOMScore" "PID" "Command"
    while read -r score pid cmd; do
        printf "%2d      %5d       %s\n" "$score" "$pid" "$cmd"
    done < <(
        for proc in /proc/[0-9]*; do
            [ -r "$proc/oom_score" ] || continue
            score=$(cat "$proc/oom_score")
            printf '%s %s %s\n' "$score" "${proc##*/}" "$(tr '\0' ' ' <"$proc"/cmdline | head -c 50)"
        done | sort -k1,1nr | head -n 15
    )
    echo
    dmesg -T 2>/dev/null | grep -Ei 'error|crash|segmentation|fault|panic' || true
}

clean_snap() {
    ## 清理 snap 旧版本
    ## CLOSE ALL SNAPS BEFORE RUNNING THIS
    while read -r snapname revision; do
        sudo snap remove "$snapname" --revision="$revision"
    done < <(LANG=en_US.UTF-8 snap list --all | awk '/disabled/{print $1, $3}')
}

clean_runtime() {
    ## 清理 thinkphp runtime/log
    while read -r line; do
        echo "$line"
        sudo rm -rf "$line"/log/*
        ## fix thinkphp runtime perm
        sudo chown -R 33:33 "$line"
    done < <(find . -type d -iname runtime)
}

get_github_latest_download() {
    # 获取 GitHub 仓库的最新发布版本下载链接
    local repo="$1"
    local source_only="false" # 是否只获取源码包
    local arch="amd64"        # 架构，默认amd64
    local os="linux"          # 操作系统，默认linux

    # 解析命名参数
    shift
    while [ $# -gt 0 ]; do
        case "$1" in
        source_only=*) source_only="${1#*=}" ;;
        arch=*) arch="${1#*=}" ;;
        os=*) os="${1#*=}" ;;
        *) _msg warn "Unknown parameter: $1" ;;
        esac
        shift
    done

    # 标准化操作系统名称（使用 tr 替代 ${var,,}）
    os=$(echo "$os" | tr '[:upper:]' '[:lower:]')
    case "$os" in
    mac* | darwin*) os="darwin" ;;
    win*) os="windows" ;;
    linux*) os="linux" ;;
    freebsd*) os="freebsd" ;;
    openbsd*) os="openbsd" ;;
    *) _msg warn "Unknown OS: $os, using linux" && os="linux" ;;
    esac

    # 标准化架构名称
    arch=$(echo "$arch" | tr '[:upper:]' '[:lower:]')
    case "$arch" in
    x86_64 | x64 | amd64) arch="amd64" ;; # 把 amd64 也放在这里
    64) arch="64" ;;
    x86 | 386) arch="386" ;;
    aarch64 | arm64) arch="arm64" ;; # 把 arm64 也放在这里
    armv*) ;;                        # 保持原样 armv6/armv7 等
    *)
        if [ "$arch" != "amd64" ]; then
            _msg warn "Unknown architecture: $arch, using amd64"
            arch="amd64"
        fi
        ;;
    esac

    local api_url="https://api.github.com/repos/$repo/releases/latest"
    local latest_ver
    local download_url

    # 获取最新版本信息并处理可能的错误
    local release_info
    release_info=$(curl -sS -H "Accept: application/vnd.github.v3+json" "$api_url") || true
    if [ -z "$release_info" ]; then
        _msg warn "Failed to fetch release info from GitHub API"
        echo "https://github.com/$repo/archive/refs/heads/master.tar.gz"
        return
    fi

    # 使用 grep 和 sed 来提取版本号，避免 JSON 解析问题
    latest_ver=$(echo "$release_info" | grep -o '"tag_name": *"[^"]*"' | sed 's/.*": *"//;s/"//') || true
    if [ -z "$latest_ver" ]; then
        _msg warn "Failed to parse release version"
        echo "https://github.com/$repo/archive/refs/heads/master.tar.gz"
        return
    fi

    if [ "$source_only" = "false" ]; then
        # 构建操作系统名称的搜索模式
        local os_pattern
        case "$os" in
        darwin) os_pattern="darwin\|mac\|macos" ;;
        windows) os_pattern="windows\|win" ;;
        linux) os_pattern="linux" ;;
        freebsd) os_pattern="freebsd" ;;
        openbsd) os_pattern="openbsd" ;;
        *) os_pattern="$os" ;;
        esac

        # 使用 grep 和 sed 来提取下载链接，避免 JSON 解析问题
        # 使用不区分大小写的匹配和扩展的操作系统名称模式
        pattern="\"browser_download_url\": *\"[^\"]*\(${os_pattern}\)[^\"]*${arch}[^\"]*\""
        download_url=$(echo "$release_info" | grep -io "$pattern" |
            sed 's/.*": *"//;s/"//' | head -n 1) || true
        if [ -n "$download_url" ]; then
            echo "$download_url"
            return
        fi

        # 如果没找到，尝试反向顺序（架构在前，系统在后）的匹配
        pattern="\"browser_download_url\": *\"[^\"]*${arch}[^\"]*\(${os_pattern}\)[^\"]*\""
        download_url=$(echo "$release_info" | grep -io "$pattern" |
            sed 's/.*": *"//;s/"//' | head -n 1) || true
        if [ -n "$download_url" ]; then
            echo "$download_url"
            return
        fi
    fi

    # 如果没有二进制包或指定只要源码包，返回源码包链接
    echo "https://github.com/$repo/archive/refs/tags/${latest_ver}.tar.gz"
}

_install_acme_official() {
    # 安装或升级 acme.sh with official
    local force=${1:-}
    local cmd_acme="$HOME/.acme.sh/acme.sh"
    if [ "$force" != "upgrade" ] && [ -x "$cmd_acme" ]; then
        return
    fi

    _msg ok "Installing acme.sh..."
    if "${IS_CHINA:-false}"; then
        local temp_dir
        temp_dir=$(mktemp -d)
        if ! git clone --depth 1 https://gitee.com/neilpang/acme.sh.git "$temp_dir"; then
            _msg error "Failed to clone acme.sh from gitee"
            rm -rf "$temp_dir"
            return 1
        fi
        cd "$temp_dir" || {
            rm -rf "$temp_dir"
            return 1
        }
        if ! ./acme.sh --install --accountemail deploy@deploy.sh; then
            _msg error "acme.sh install failed"
            cd - >/dev/null || true
            rm -rf "$temp_dir"
            return 1
        fi
        cd - >/dev/null || true
        rm -rf "$temp_dir"
    else
        local acme_script
        acme_script=$(mktemp)
        curl -fsSL https://get.acme.sh -o "$acme_script"
        if ! _check_downloaded_script "$acme_script"; then
            _msg error "Failed to download or invalid acme.sh installer"
            rm -f "$acme_script"
            return 1
        fi
        bash "$acme_script" email=deploy@deploy.sh
        rm -f "$acme_script"
    fi
    _msg ok "Showing version"
    "$cmd_acme" --version
}

_install_acme_github() {
    # 安装或升级 acme.sh via source code on github
    local force=${1:-}
    if [ "$force" != "upgrade" ] && command -v acme.sh >/dev/null; then
        return
    fi
    _msg ok "Installing acme.sh..."
    local temp_dir
    temp_dir=$(mktemp -d)
    local download_url
    download_url=$(get_github_latest_download "acmesh-official/acme.sh" source_only=true)

    if ! curl -fsSL "$download_url" | tar xz -C "$temp_dir" --strip-components=1; then
        _msg error "Failed to download and extract acme.sh"
        rm -rf "$temp_dir"
        return 1
    fi
    if [ ! -x "$temp_dir/acme.sh" ]; then
        _msg error "acme.sh script not found in release archive"
        rm -rf "$temp_dir"
        return 1
    fi
    cd "$temp_dir" || return 1
    if ! ./acme.sh --install --accountemail deploy@deploy.sh; then
        _msg error "acme.sh install failed"
        cd - >/dev/null || return 1
        rm -rf "$temp_dir"
        return 1
    fi
    cd - >/dev/null || return 1
    rm -rf "$temp_dir"

    # 显示版本
    _msg ok "Showing version"
    "$HOME/.acme.sh/acme.sh" --version
}

_compress_pdf_with_gs() {
    # 压缩 PDF 文件的内部函数
    local input_pdf="$1"
    local output_pdf="$2"
    local quality="${3:-ebook}"
    local compatibility="${4:-1.4}"
    local start_time
    start_time=$(date +%s)

    # 验证兼容性级别参数
    case "$compatibility" in
    1.4 | 1.5 | 1.6 | 1.7) ;;
    *)
        _msg warn "Invalid compatibility level: $compatibility, using 1.4"
        compatibility="1.4"
        ;;
    esac

    # 设置压缩质量参数
    local resolution
    local image_downsample
    local color_image_quality
    local gray_image_quality
    local mono_image_quality

    case "$quality" in
    screen-hq)         # 新增：高质量图片的 screen 模式
        resolution=150 # 提高分辨率到150dpi
        image_downsample=150
        color_image_quality=60 # 提高图片质量到60%
        gray_image_quality=60
        mono_image_quality=60
        ;;
    screen) # 最大压缩率
        resolution=72
        image_downsample=72
        color_image_quality=25
        gray_image_quality=25
        mono_image_quality=25
        ;;
    ebook) # 平衡模式
        resolution=150
        image_downsample=150
        color_image_quality=60
        gray_image_quality=60
        mono_image_quality=60
        ;;
    printer) # 较好质量
        resolution=300
        image_downsample=300
        color_image_quality=90
        gray_image_quality=90
        mono_image_quality=90
        ;;
    prepress) # 最佳质量
        resolution=600
        image_downsample=600
        color_image_quality=100
        gray_image_quality=100
        mono_image_quality=100
        ;;
    *)
        _msg warn "Invalid quality level: $quality, using ebook"
        resolution=150
        image_downsample=150
        color_image_quality=60
        gray_image_quality=60
        mono_image_quality=60
        ;;
    esac

    gs -sDEVICE=pdfwrite \
        -dCompatibilityLevel="$compatibility" \
        -dPDFSETTINGS=/"${quality/screen-hq/screen}" \
        -dNOPAUSE -dQUIET -dBATCH \
        -dDownsampleColorImages=true \
        -dColorImageDownsampleType=/Bicubic \
        -dColorImageResolution="$resolution" \
        -dDownsampleGrayImages=true \
        -dGrayImageDownsampleType=/Bicubic \
        -dGrayImageResolution="$resolution" \
        -dDownsampleMonoImages=true \
        -dMonoImageDownsampleType=/Bicubic \
        -dMonoImageResolution="$resolution" \
        -dColorImageDownsampleThreshold=1.0 \
        -dGrayImageDownsampleThreshold=1.0 \
        -dMonoImageDownsampleThreshold=1.0 \
        -dCompressPages=true \
        -dUseFlateCompression=true \
        -dEmbedAllFonts=true \
        -dSubsetFonts=true \
        -dDetectDuplicateImages=true \
        -dOptimize=true \
        -dAutoFilterColorImages=true \
        -dAutoFilterGrayImages=true \
        -dColorImageFilter=/DCTEncode \
        -dGrayImageFilter=/DCTEncode \
        -dColorConversionStrategy=/sRGB \
        -dCompatibilityLevel="$compatibility" \
        -dProcessColorModel=/DeviceRGB \
        -dConvertCMYKImagesToRGB=true \
        -dCompressFonts=true \
        -dPrinted=false \
        -dCannotEmbedFontPolicy=/Warning \
        -sOutputFile="$output_pdf" \
        "$input_pdf"

    local ret=$?
    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - start_time))

    # 格式化持续时间
    local hours=$((duration / 3600))
    local minutes=$(((duration % 3600) / 60))
    local seconds=$((duration % 60))
    local time_str=""
    [ $hours -gt 0 ] && time_str="${hours}h"
    [ $minutes -gt 0 ] && time_str="${time_str}${minutes}m"
    [ $seconds -gt 0 ] && time_str="${time_str}${seconds}s"
    [ -z "$time_str" ] && time_str="0s"

    if [ $ret -eq 0 ]; then
        local original_size
        local compressed_size
        original_size=$(du -h "$input_pdf" | cut -f1)
        compressed_size=$(du -h "$output_pdf" | cut -f1)
        local original_bytes
        local compressed_bytes
        original_bytes=$(stat -f%z "$input_pdf" 2>/dev/null || stat -c%s "$input_pdf")
        compressed_bytes=$(stat -f%z "$output_pdf" 2>/dev/null || stat -c%s "$output_pdf")
        local compression_ratio
        if [ "$original_bytes" -gt 0 ]; then
            compression_ratio=$(awk "BEGIN {printf \"%.2f\", ($compressed_bytes/$original_bytes)*100}")
        else
            compression_ratio="0.00"
        fi

        _msg ok "PDF compression completed:"
        echo "Time taken: $time_str"
        echo "Original size: $original_size"
        echo "Compressed size: $compressed_size"
        echo "Compression ratio: ${compression_ratio}%"
        echo "Output file: $output_pdf"
        return 0
    else
        _msg error "PDF compression failed"
        echo "Time taken: $time_str"
        return 1
    fi
}

_compress_document() {
    local input_file="$1"
    local output_file="${2:-}"
    local quality="${3:-ebook}"
    local compatibility="${4:-1.4}" # 新增参数
    local use_china_mirror="${5:-false}"

    # 检查输入文件是否存在
    if [ ! -f "$input_file" ]; then
        _msg error "Input file does not exist: $input_file"
        return 1
    fi

    # 检查必要的命令
    if ! _check_commands gs libreoffice; then
        echo "Installing required packages..."
        _install_packages ghostscript libreoffice
    fi

    # 获取文件扩展名
    local ext="${input_file##*.}"
    ext=$(echo "$ext" | tr '[:upper:]' '[:lower:]')

    case "$ext" in
    pdf)
        # 如果没有指定输出文件，则使用原文件名加上 _compressed 后缀
        if [ -z "$output_file" ]; then
            output_file="${input_file%.*}_compressed.pdf"
        fi
        _compress_pdf_with_gs "$input_file" "$output_file" "$quality" "$compatibility"
        ;;

    ppt | pptx)
        # 如果没有指定输出文件，则使用原文件名加上 _compressed 后缀
        if [ -z "$output_file" ]; then
            output_file="${input_file%.*}_compressed.pdf"
        fi

        # 创建临时目录
        local temp_dir
        temp_dir=$(mktemp -d)

        # 使用 LibreOffice 转换为 PDF
        echo "Converting PPT to PDF..."
        libreoffice --headless --convert-to pdf --outdir "$temp_dir" "$input_file"
        local ret="$?"

        if [ "$ret" -eq 0 ]; then
            local temp_pdf
            temp_pdf="$temp_dir/$(basename "${input_file%.*}").pdf"

            # 使用抽取的函数压缩 PDF
            echo "Compressing converted PDF..."
            if ! _compress_pdf_with_gs "$temp_pdf" "$output_file" "$quality" "$compatibility"; then
                rm -rf "$temp_dir"
                return 1
            fi
        else
            _msg error "PPT to PDF conversion failed"
            rm -rf "$temp_dir"
            return 1
        fi

        # 清理临时文件
        rm -rf "$temp_dir"
        ;;

    *)
        _msg error "Unsupported file format: $ext"
        echo "Supported formats: pdf, ppt, pptx"
        return 1
        ;;
    esac
}

_install_k9s() {
    if [ "$1" != "upgrade" ] && command -v k9s >/dev/null; then
        return
    fi
    _msg ok "Installing k9s..."

    # 获取最新版本下载链接
    local download_url
    download_url=$(get_github_latest_download "derailed/k9s" || return 1)
    if [[ "$download_url" != *.deb ]]; then
        _msg error "Failed to get k9s DEB download URL"
        return 1
    fi

    # 创建临时文件
    local temp_file
    temp_file=$(mktemp)

    # 下载deb包
    echo "Downloading k9s..."
    if ! curl -fsSL -o "$temp_file" "$download_url"; then
        _msg error "Failed to download k9s"
        rm -f "$temp_file"
        return 1
    fi

    # 安装deb包
    echo "Installing k9s package..."
    if ! $use_sudo dpkg -i "$temp_file"; then
        _msg error "Failed to install k9s package"
        rm -f "$temp_file"
        return 1
    fi

    # 清理临时文件
    rm -f "$temp_file"

    # 显示版本信息
    _msg ok "Showing version"
    k9s version

    _msg ok "k9s installed successfully!"
}
