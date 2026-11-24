#!/usr/bin/env bash
# MaxMind GeoIP2 Database Update Script
# 获取 MaxMind GeoIP2 数据库的最新版本，并将其下载到当前目录中。
#
# 该脚本需要以下环境变量：
# - MAXMIND_UID: MaxMind 用户 ID（Account ID）
# - MAXMIND_LICENSE_KEY: MaxMind 许可证密钥
#
# 该脚本将检查当前目录中是否存在 MaxMind 数据库文件，并与 MaxMind 服务器上的最新版本进行比较。
#
# 如果本地数据库是最新的，则脚本将退出而不进行任何操作。
#
# 如果本地数据库不是最新的，则脚本将下载最新版本的数据库文件，并验证其 SHA256 校验和。
#
# 解压下载的数据库文件，并将 .mmdb 文件移动到 nginx 目录中。
#
# 默认更新的三个库：GeoLite2-ASN、GeoLite2-Country、GeoLite2-City。
#
# Usage: ./maxmind.sh [options]
# See --help for more information.

set -Eeuo pipefail

G_NAME="$(basename "$0")"
G_BASE_URL="https://download.maxmind.com/geoip/databases"
## 仓库内置默认配置：<repo>/data/maxmind.env，与 deploy.sh 的 data/ 约定一致
G_SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
G_DEFAULT_CONFIG="$(cd -- "${G_SCRIPT_DIR}/.." && pwd)/data/maxmind.env"
G_TMP_DIR=""
G_DB_DIR=""
G_DB_DIR_SET=""
G_CONFIG_FILE=""
G_FORCE=""
G_EDITIONS=()
G_REMOTE_MODIFIED=""
G_REMOTE_FILENAME=""

## 日志输出到 stderr，避免污染 stdout 中的路径输出
log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2
}

die() {
    log "ERROR: $*"
    exit 1
}

usage() {
    cat <<EOF
Usage: ${G_NAME} [options]

环境变量（必须）：
  MAXMIND_UID         MaxMind Account ID
  MAXMIND_LICENSE_KEY MaxMind License Key

环境变量（可选）：
  MAXMIND_EDITIONS    数据库版本列表，空格或逗号分隔
  MAXMIND_DB_DIR      .mmdb 目标目录，默认当前目录

Options:
  -c, --config FILE   从 env 文件读取 MAXMIND_* 配置
  -e, --edition NAME  数据库版本，可重复或逗号分隔
                      默认 GeoLite2-ASN,GeoLite2-Country,GeoLite2-City
  -d, --dir DIR       .mmdb 目标目录，默认当前目录
  -f, --force         忽略本地版本检查，强制重新下载
  -h, --help          显示本帮助

配置文件：
  默认按顺序查找，命中即用：
    1. -c FILE 指定的文件
    2. <repo>/data/maxmind.env
    3. ./maxmind.env
  优先级：命令行参数 > 已导出的环境变量 > 配置文件。

  MAXMIND_UID=123456
  MAXMIND_LICENSE_KEY=xxxxxxxx
  MAXMIND_DB_DIR=/etc/nginx/geoip
  MAXMIND_EDITIONS=GeoLite2-ASN,GeoLite2-Country,GeoLite2-City

示例：
  ${G_NAME} -c /etc/maxmind.env
  ${G_NAME} -d /etc/nginx/geoip
  ${G_NAME} -e GeoLite2-City -e GeoLite2-ASN -d /etc/nginx/geoip
EOF
}

cleanup() {
    trap - ERR EXIT
    [[ -n "${G_TMP_DIR}" ]] && rm -rf "${G_TMP_DIR}"
}

## 追加 edition，支持 "A,B" 与重复 -e；非法名称直接拒绝
add_edition() {
    local raw="$1" item
    local -a parts=()
    raw="${raw// /,}"
    IFS=',' read -r -a parts <<<"${raw}"
    for item in "${parts[@]}"; do
        item="${item// /}"
        [[ -n "${item}" ]] || continue
        [[ "${item}" =~ ^[A-Za-z0-9_-]+$ ]] || die "invalid edition name: ${item}"
        G_EDITIONS+=("${item}")
    done
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e | --edition)
                add_edition "${2:?missing edition name}"
                shift 2
                ;;
            -d | --dir)
                G_DB_DIR="${2:?missing target dir}"
                G_DB_DIR_SET=1
                shift 2
                ;;
            -c | --config)
                G_CONFIG_FILE="${2:?missing config file}"
                shift 2
                ;;
            -f | --force)
                G_FORCE=1
                shift
                ;;
            -h | --help)
                usage
                exit 0
                ;;
            *)
                usage
                die "unknown option: $1"
                ;;
        esac
    done
}

## 加载 env 文件；已导出的环境变量优先于文件中的同名变量
load_config() {
    local file="$1"
    local env_uid="${MAXMIND_UID:-}" env_key="${MAXMIND_LICENSE_KEY:-}"
    local env_dir="${MAXMIND_DB_DIR:-}" env_editions="${MAXMIND_EDITIONS:-}"

    [[ -f "${file}" ]] || die "config file not found: ${file}"
    # shellcheck disable=SC1090
    . "${file}"

    if [[ -n "${env_uid}" ]]; then
        MAXMIND_UID="${env_uid}"
    fi
    if [[ -n "${env_key}" ]]; then
        MAXMIND_LICENSE_KEY="${env_key}"
    fi
    if [[ -n "${env_dir}" ]]; then
        MAXMIND_DB_DIR="${env_dir}"
    fi
    if [[ -n "${env_editions}" ]]; then
        MAXMIND_EDITIONS="${env_editions}"
    fi
    log "loaded config: ${file}"
}

## 配置与环境变量就绪后补齐缺省值；命令行优先
apply_defaults() {
    if [[ -z "${G_DB_DIR_SET}" ]]; then
        G_DB_DIR="${MAXMIND_DB_DIR:-.}"
    fi
    if [[ ${#G_EDITIONS[@]} -eq 0 ]]; then
        add_edition "${MAXMIND_EDITIONS:-GeoLite2-ASN,GeoLite2-Country,GeoLite2-City}"
    fi
}

require_env() {
    [[ -n "${MAXMIND_UID:-}" ]] || die "MAXMIND_UID is not set"
    [[ -n "${MAXMIND_LICENSE_KEY:-}" ]] || die "MAXMIND_LICENSE_KEY is not set"
}

## 取最后一个重定向响应的头块，输出指定字段（小写比较）的值；缺失时返回空
header_value() {
    local headers_file="$1" name="$2"
    awk -v name="${name}" '
        BEGIN { RS = ""; FS = "\n" }
        { block = $0 }
        END {
            n = split(block, lines, "\n")
            for (i = 1; i <= n; i++) {
                if (tolower(lines[i]) ~ "^" name ":") {
                    sub("^[^:]*:[ ]*", "", lines[i])
                    sub("\r$", "", lines[i])
                    print lines[i]
                    exit
                }
            }
        }
    ' "${headers_file}"
}

## 把 RFC 1123 时间转成 YYYYMMDD，兼容 GNU date 与 BSD date
http_date_to_date() {
    local value="$1"
    if command -v gdate >/dev/null 2>&1; then
        gdate -u -d "${value}" +%Y%m%d
    elif date -u -d "${value}" +%Y%m%d >/dev/null 2>&1; then
        date -u -d "${value}" +%Y%m%d
    else
        date -u -j -f '%a, %d %b %Y %T GMT' "${value}" +%Y%m%d
    fi
}

## HEAD 请求取最新版本的 Last-Modified 和文件名；不消耗下载次数
fetch_remote_meta() {
    local edition="$1" work_dir="$2"
    local url="${G_BASE_URL}/${edition}/download?suffix=tar.gz"
    local status code
    status=$(curl -sSIL --retry 3 --retry-delay 2 \
        -u "${MAXMIND_UID}:${MAXMIND_LICENSE_KEY}" \
        -D "${work_dir}/headers" -o /dev/null -w '%{http_code}' "${url}") ||
        die "${edition}: request failed: ${url}"
    code="${status##* }"

    case "${code}" in
        200) ;;
        401) die "${edition}: authentication failed (401), check MAXMIND_UID / MAXMIND_LICENSE_KEY" ;;
        403) die "${edition}: access denied (403), license key may lack this edition" ;;
        404) die "${edition}: edition not found (404)" ;;
        429) die "${edition}: download limit exceeded (429), try again later" ;;
        *) die "${edition}: unexpected HTTP status ${code}: ${url}" ;;
    esac

    G_REMOTE_MODIFIED=$(header_value "${work_dir}/headers" "last-modified")
    G_REMOTE_FILENAME=$(header_value "${work_dir}/headers" "content-disposition" |
        sed -n 's/.*filename="\([^"]*\)".*/\1/p')

    [[ -n "${G_REMOTE_MODIFIED}" ]] || die "${edition}: no Last-Modified header in response"
    if [[ -z "${G_REMOTE_FILENAME}" ]]; then
        G_REMOTE_FILENAME="${edition}_$(http_date_to_date "${G_REMOTE_MODIFIED}").tar.gz"
    fi
}

## 本地时间戳文件与远端 Last-Modified 一致且 mmdb 存在，视为已是最新
is_up_to_date() {
    local edition="$1"
    local stamp="${G_DB_DIR}/${edition}.last-modified"
    local db="${G_DB_DIR}/${edition}.mmdb"
    [[ -z "${G_FORCE}" ]] || return 1
    [[ -f "${db}" && -f "${stamp}" ]] || return 1
    [[ "$(cat "${stamp}")" == "${G_REMOTE_MODIFIED}" ]] || return 1
    return 0
}

sha256_of() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "${file}" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "${file}" | awk '{print $1}'
    else
        openssl dgst -sha256 -r "${file}" | awk '{print $1}'
    fi
}

## 下载 archive 与同名 .sha256 文件，逐个字节校验后再解压
download_and_verify() {
    local edition="$1" work_dir="$2"
    local base="${G_BASE_URL}/${edition}/download"
    local archive="${work_dir}/${G_REMOTE_FILENAME}"
    local checksum="${archive}.sha256"
    local expected actual

    log "${edition}: downloading ${G_REMOTE_FILENAME}"
    curl -fsSL --retry 3 --retry-delay 2 \
        -u "${MAXMIND_UID}:${MAXMIND_LICENSE_KEY}" \
        -o "${archive}" "${base}?suffix=tar.gz" ||
        die "${edition}: download failed"

    curl -fsSL --retry 3 --retry-delay 2 \
        -u "${MAXMIND_UID}:${MAXMIND_LICENSE_KEY}" \
        -o "${checksum}" "${base}?suffix=tar.gz.sha256" ||
        die "${edition}: checksum download failed"

    expected=$(awk 'NR == 1 { print $1 }' "${checksum}")
    [[ "${expected}" =~ ^[0-9a-fA-F]{64}$ ]] || die "${edition}: malformed checksum file"
    actual=$(sha256_of "${archive}")
    [[ "${actual}" == "${expected}" ]] ||
        die "${edition}: sha256 mismatch: expected ${expected}, got ${actual}"

    log "${edition}: sha256 verified: ${actual}"
    printf '%s\n' "${archive}"
}

## 解压 tar.gz，返回其中唯一的 .mmdb 路径
extract_mmdb() {
    local edition="$1" archive="$2" work_dir="$3"
    local extract_dir="${work_dir}/extract" mmdb
    mkdir -p "${extract_dir}"
    tar -xzf "${archive}" -C "${extract_dir}" || die "${edition}: extract failed"
    mmdb=$(find "${extract_dir}" -type f -name '*.mmdb' -print -quit)
    [[ -n "${mmdb}" ]] || die "${edition}: no .mmdb found in archive"

    if command -v mmdblookup >/dev/null 2>&1; then
        mmdblookup --file "${mmdb}" --verify >/dev/null 2>&1 ||
            die "${edition}: mmdb verification failed"
    fi
    printf '%s\n' "${mmdb}"
}

## 同目录临时文件 + mv，避免 nginx 读到半截数据库
install_mmdb() {
    local edition="$1" src="$2"
    local target="${G_DB_DIR}/${edition}.mmdb"
    local tmp_target="${G_DB_DIR}/.${edition}.mmdb.tmp.$$"

    mkdir -p "${G_DB_DIR}"
    cp -f "${src}" "${tmp_target}"
    chmod 0644 "${tmp_target}"
    mv -f "${tmp_target}" "${target}"
    printf '%s\n' "${G_REMOTE_MODIFIED}" >"${G_DB_DIR}/${edition}.last-modified"
    printf '%s\n' "${target}"
}

## 单个 edition 的完整流程；成功时 stdout 输出最终 .mmdb 路径
update_edition() {
    local edition="$1" work_dir archive mmdb target
    work_dir="${G_TMP_DIR}/${edition}"
    mkdir -p "${work_dir}"

    fetch_remote_meta "${edition}" "${work_dir}" || return 1
    log "${edition}: remote build ${G_REMOTE_MODIFIED} (${G_REMOTE_FILENAME})"

    if is_up_to_date "${edition}"; then
        log "${edition}: up to date"
        printf '%s\n' "${G_DB_DIR}/${edition}.mmdb"
        return 0
    fi

    archive=$(download_and_verify "${edition}" "${work_dir}") || return 1
    mmdb=$(extract_mmdb "${edition}" "${archive}" "${work_dir}") || return 1
    target=$(install_mmdb "${edition}" "${mmdb}") || return 1

    log "${edition}: installed ${target}"
    printf '%s\n' "${target}"
}

main() {
    parse_args "$@"
    if [[ -n "${G_CONFIG_FILE}" ]]; then
        load_config "${G_CONFIG_FILE}"
    elif [[ -f "${G_DEFAULT_CONFIG}" ]]; then
        load_config "${G_DEFAULT_CONFIG}"
    elif [[ -f ./maxmind.env ]]; then
        load_config ./maxmind.env
    fi
    apply_defaults
    require_env
    G_TMP_DIR=$(mktemp -d)
    trap cleanup EXIT ERR

    local edition failed=0
    for edition in "${G_EDITIONS[@]}"; do
        # 每个 edition 独立子 shell，单个失败不影响其余库；错误信息保留在 stderr
        if ! (trap - ERR EXIT; update_edition "${edition}"); then
            failed=1
        fi
    done
    [[ ${failed} -eq 0 ]] || die "one or more editions failed"
}

main "$@"
