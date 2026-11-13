#!/usr/bin/env bash
# Mirror deb.sury.org PHP repository (successor of ppa:ondrej/php) and push it to Alibaba Cloud OSS.
#
# Usage: ./mirror-php.sh [OPTIONS]
#   -n, --dry-run        只列索引文件，验证连通性与过滤器；不写盘、不上传
#   -s, --src <url>      rsync 源，默认 rsync://rsync.sury.org/repositories/php/
#   -l, --local <dir>    本地落地目录，默认 /srv/mirror/sury
#   -o, --oss <url>      OSS 目标前缀，默认 oss://php-mirror/php
#   -D, --dists <list>   只同步这些发行版，逗号分隔，默认 jammy,noble
#   -h, --help           显示帮助
#
# 前置条件:
#   1. 已安装 rsync、ossutil、flock(util-linux)，且 ossutil 已配置凭证（ossutil config）。
#   2. 同步机若为阿里云 ECS，请把 ossutil 的 endpoint 配成同地域内网地址：
#      上传不计流量费，且比公网快得多。
#
# 说明:
#   - 本脚本只搬字节，不重签 Release，客户端沿用 deb.sury.org 原有 key。
#   - 上传顺序固定为 pool 先、dists 后，保证客户端看到新索引时包已就位。
#   - rsync 的 --delete 不会删除被过滤器排除的其它发行版，历史目录需手工清理。
#   - 实测从中国大陆直连 rsync.sury.org 单连接仅 ~20KB/s，首次全量可能要数小时；
#     建议在海外 VPS 或阿里云国际站机器上跑同步，再推到 OSS。

set -euo pipefail

G_NAME="mirror-php"
G_SRC="rsync://rsync.sury.org/repositories/php/"
G_LOCAL="/srv/mirror/sury"
G_OSS="oss://php-mirror/php"
G_DISTS_RAW="jammy,noble"
arg_dry_run=0

log() {
    # 时间戳前缀写 stdout 并追加到日志，cron 下可再整体重定向
    printf '%s %s\n' "$(date '+%F %T')" "$*" | tee -a "${G_LOG}"
}

die() {
    # 统一错误出口，退出码 1
    printf '%s ERROR: %s\n' "$(date '+%F %T')" "$*" >&2
    exit 1
}

usage() {
    cat <<'EOF'
Mirror deb.sury.org PHP repo to Alibaba Cloud OSS.

Usage: mirror-php.sh [OPTIONS]
  -n, --dry-run        只列索引文件，验证连通性与过滤器
  -s, --src <url>      rsync 源，默认 rsync://rsync.sury.org/repositories/php/
  -l, --local <dir>    本地落地目录，默认 /srv/mirror/sury
  -o, --oss <url>      OSS 目标前缀，默认 oss://php-mirror/php
  -D, --dists <list>   发行版列表，逗号分隔，默认 jammy,noble
  -h, --help           显示本帮助
EOF
}

parse_args() {
    # 只解析命令行，不校验取值；未知参数直接报错退出
    while [ "$#" -gt 0 ]; do
        case "${1}" in
            -n|--dry-run) arg_dry_run=1 ;;
            -s|--src) G_SRC="${2:?--src 需要参数}"; shift ;;
            -l|--local) G_LOCAL="${2:?--local 需要参数}"; shift ;;
            -o|--oss) G_OSS="${2:?--oss 需要参数}"; shift ;;
            -D|--dists) G_DISTS_RAW="${2:?--dists 需要参数}"; shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知参数: ${1}（--help 查看用法）" ;;
        esac
        shift
    done
}

init_env() {
    # 把用户输入归一化成后续函数直接可用的全局变量与 rsync 过滤器
    G_SRC="${G_SRC%/}/"
    G_LOCAL="${G_LOCAL%/}"
    G_OSS="${G_OSS%/}"

    G_DISTS_RAW="${G_DISTS_RAW// /}"
    [ -n "${G_DISTS_RAW}" ] || die "--dists 不能为空"
    IFS=',' read -r -a G_DISTS <<< "${G_DISTS_RAW}"
    [ "${#G_DISTS[@]}" -gt 0 ] || die "--dists 不能为空"

    if [ "${arg_dry_run}" -eq 1 ]; then
        # 演练模式不落任何文件
        G_LOG="/dev/null"
        G_LOCK=""
    else
        mkdir -p "${G_LOCAL}" "$(dirname "${G_LOCAL}")"
        G_LOG="$(dirname "${G_LOCAL}")/${G_NAME}.log"
        if [ -w /run/lock ]; then
            G_LOCK="/run/lock/${G_NAME}.lock"
        else
            G_LOCK="$(dirname "${G_LOCAL}")/${G_NAME}.lock"
        fi
    fi

    # 过滤器顺序即优先级：先放行需要的 dists，再掐掉 dists 下其它发行版。
    # G_FILTER_INDEX 只含索引，供 dry-run 列目录；G_FILTER 额外含 pool 与根文件。
    G_FILTER_INDEX=( "--include=/dists/" )
    G_FILTER=( "--include=/dists/" )
    for d in "${G_DISTS[@]}"; do
        G_FILTER_INDEX+=( "--include=/dists/${d}/***" )
        G_FILTER+=( "--include=/dists/${d}/***" )
    done
    G_FILTER_INDEX+=( "--exclude=/dists/*" "--exclude=/*" )
    G_FILTER+=( "--exclude=/dists/*" )
    G_FILTER+=( "--include=/pool/***" )
    G_FILTER+=( "--include=/apt.gpg" )
    G_FILTER+=( "--include=/README.txt" )
    G_FILTER+=( "--include=/ls-lR.xz" )
    G_FILTER+=( "--exclude=/*" )
}

check_deps() {
    # dry-run 不写盘不上传，因此不要求 ossutil 与 flock
    command -v rsync >/dev/null 2>&1 || die "缺少 rsync"
    if [ "${arg_dry_run}" -eq 0 ]; then
        command -v ossutil >/dev/null 2>&1 || die "缺少 ossutil，或尚未 ossutil config"
        command -v flock >/dev/null 2>&1 || die "缺少 flock（util-linux 包）"
    fi
}

acquire_lock() {
    # 用 fd 9 持锁，进程退出自动释放；拿不到锁说明上一轮仍在跑
    exec 9>"${G_LOCK}"
    flock -n 9 || die "已有同步任务在运行（${G_LOCK}）"
}

sync_repo() {
    # 一次拉全 pool 与指定 dists；-L 把 dists/*/Contents-*.gz 的符号链接展开成实体文件，
    # 因为 OSS 没有符号链接。先拉 pool 只是为上传顺序服务，本地拉取顺序无所谓。
    if [ "${arg_dry_run}" -eq 1 ]; then
        log "演练: 列取 ${G_SRC} 索引"
        rsync -r --list-only "${G_FILTER_INDEX[@]}" "${G_SRC}" \
            | awk 'NR<=5 {print} END {print "  共 " NR " 项（含目录）"}'
        return 0
    fi
    log "同步: ${G_SRC} -> ${G_LOCAL}/"
    local -a opts=( -a -L --delete --partial --info=stats2 --contimeout=30 --timeout=180 )
    if [ -t 1 ]; then
        opts+=( --info=progress2 )
    fi
    rsync "${opts[@]}" "${G_FILTER[@]}" "${G_SRC}" "${G_LOCAL}/"
}

verify_local() {
    # 上传前确认关键索引存在，避免把空目录或半截数据推到 OSS
    [ -d "${G_LOCAL}/pool" ] || die "本地缺 pool 目录: ${G_LOCAL}/pool"
    for d in "${G_DISTS[@]}"; do
        [ -f "${G_LOCAL}/dists/${d}/Release" ] || die "本地缺索引: dists/${d}/Release"
    done
    log "本地体积: $(du -sh "${G_LOCAL}" | awk '{print $1}')"
}

oss_sync() {
    # 目录增量同步；--delete 清理远端已下架的包与过期索引
    local src="${1}"
    local dst="${2}"
    log "上传: ${src} -> ${dst}"
    ossutil sync "${src}" "${dst}" --delete
}

push_oss() {
    # 顺序不可颠倒：pool 传完再传 dists，否则客户端会拿到指向缺失包的索引
    oss_sync "${G_LOCAL}/pool/" "${G_OSS}/pool/"
    oss_sync "${G_LOCAL}/dists/" "${G_OSS}/dists/"
    log "上传: ${G_LOCAL}/apt.gpg -> ${G_OSS}/apt.gpg"
    ossutil cp -f "${G_LOCAL}/apt.gpg" "${G_OSS}/apt.gpg"
}

report() {
    # 打印客户端可直接粘贴的 sources 行，省去手工拼 URL
    log "同步完成"
    log "sources.list 示例: deb [signed-by=/etc/apt/keyrings/sury.gpg] <OSS域名> ${G_DISTS[0]} main"
    log "key 地址: <OSS域名>/apt.gpg"
}

main() {
    # 入口：解析参数 -> 准备环境 -> 持锁 -> 拉取 -> 校验 -> 上传
    parse_args "$@"
    init_env
    check_deps
    if [ "${arg_dry_run}" -eq 1 ]; then
        log "开始 ${G_NAME} (dry-run)"
    else
        log "开始 ${G_NAME}"
        acquire_lock
    fi
    sync_repo
    if [ "${arg_dry_run}" -eq 1 ]; then
        log "演练结束：连接与过滤器正常"
        return 0
    fi
    verify_local
    push_oss
    report
}

main "$@"
