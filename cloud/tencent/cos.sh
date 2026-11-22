#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# COS（对象存储）
# 走官方 coscli（Go 单二进制），不用 tccli 的 cos 插件：后者在 0 存储桶的账号上会崩
# （list_buckets 返回 None），且输出只面向人读。

show_cos_help() {
    echo "COS (对象存储) 操作："
    echo "  get [format]                       - 列出存储桶（human/tsv/json）"
    echo "  get-obj <cos://桶[/前缀]> [-r]     - 列出对象（-r 递归）"
    echo "  add <桶名> [地域]                   - 创建存储桶"
    echo "  del [桶名] [--force]               - 删除存储桶（--force 先清空对象）"
    echo "  upload <本地路径> <cos://桶/路径>    - 上传文件/目录"
    echo "  download <cos://桶/路径> <本地路径>  - 下载文件/目录"
    echo "  sync <源> <目标>                    - 增量同步（本地 <-> COS 双向）"
    echo "  get-stat <cos://桶/对象>            - 对象元数据"
    echo "  get-du <cos://桶[/前缀]>             - 统计容量"
    echo "  signurl <cos://桶/对象> [有效秒数]   - 生成预签名 URL（默认 3600）"
    echo "  rm <cos://桶/路径> [-r]             - 删除对象（-r 递归）"
    echo
    echo "示例："
    echo "  $0 cos get"
    echo "  $0 cos add mybucket-1250000000 ap-guangzhou"
    echo "  $0 cos get-obj cos://mybucket-1250000000/logs/"
    echo "  $0 cos upload ./dist cos://mybucket-1250000000/web/"
    echo "  $0 cos sync ./dist cos://mybucket-1250000000/web/"
    echo "  $0 cos signurl cos://mybucket-1250000000/a.txt 600"
    echo
    echo "说明：coscli 从 tccli 的 profile 读取密钥，配置自动生成在"
    echo "      data/cache/tencent/cos/<profile>.yaml（权限 600）。"
}

handle_cos_commands() {
    local operation=${1:-get}
    shift || true

    case "$operation" in
    get) cos_list "$@" ;;
    get-obj) cos_list_objects "$@" ;;
    add) cos_create "$@" ;;
    del) cos_delete "$@" ;;
    upload) cos_upload "$@" ;;
    download) cos_download "$@" ;;
    sync) cos_sync "$@" ;;
    get-stat) cos_stat "$@" ;;
    get-du) cos_du "$@" ;;
    signurl) cos_signurl "$@" ;;
    rm) cos_remove "$@" ;;
    help | -h | --help) show_cos_help ;;
    *)
        echo "错误：未知的 COS 操作：$operation" >&2
        show_cos_help
        return 1
        ;;
    esac
}

# 生成/复用 coscli 配置（从 tccli profile 的 credential 派生，避免二次登录）
# 契约: stdout 只有配置文件路径
_cos_config() {
    local name=${profile:-default}
    local cfg="${SCRIPT_DATA}/cache/tencent/cos/${name}.yaml"
    local cred="${HOME}/.tccli/${name}.credential"

    if [ -s "$cfg" ]; then
        echo "$cfg"
        return 0
    fi
    if [ ! -f "$cred" ]; then
        echo "错误：找不到 profile '${name}' 的密钥文件（${cred}）。" >&2
        return 1
    fi
    if ! command -v coscli >/dev/null 2>&1; then
        echo "错误：未安装 coscli。安装：curl -fsSL -o ~/.local/bin/coscli \\" >&2
        echo "  https://github.com/tencentyun/coscli/releases/download/v1.0.9/coscli-v1.0.9-darwin-amd64 && chmod +x ~/.local/bin/coscli" >&2
        return 1
    fi

    mkdir -p "$(dirname "$cfg")"
    (
        umask 077
        {
            printf 'cos:\n  base:\n'
            printf '    secretid: %s\n' "$(jq -r '.secretId // empty' "$cred")"
            printf '    secretkey: %s\n' "$(jq -r '.secretKey // empty' "$cred")"
            printf '    sessiontoken: ""\n'
            printf '    protocol: https\n'
            printf '  buckets: []\n'
        } >"$cfg"
    )
    chmod 600 "$cfg"
    echo "$cfg"
}

# 调用 coscli（自动带 secret 配置文件路径）
# 用法: _cos_cli <coscli 子命令与参数...>
_cos_cli() {
    local cfg
    if ! cfg=$(_cos_config); then
        return 1
    fi
    coscli --config-path "$cfg" "$@"
}

# 把 coscli 的 `|` 分隔文本表转成 TSV（跳过表头/分隔线/汇总行）
_cos_table_to_tsv() {
    awk -F'|' '
        /^[-+| ]+$/ {next}
        /BUCKET NAME|^ *KEY|TOTAL BUCKETS/ {next}
        /^ *$/ {next}
        {
            line = ""
            for (i = 1; i <= NF; i++) {
                v = $i
                gsub(/^[ \t]+|[ \t]+$/, "", v)
                line = line (i > 1 ? "\t" : "") v
            }
            if (line ~ /[^ \t]/) print line
        }'
}

cos_list() {
    local format=${1:-human}
    local raw rows

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：$format（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! raw=$(_cos_cli ls 2>&1); then
        echo "错误：无法列出存储桶。" >&2
        echo "$raw" >&2
        return 1
    fi

    rows=$(printf '%s\n' "$raw" | _cos_table_to_tsv)

    case "$format" in
    tsv)
        echo -e "Bucket\tRegion\tCreateDate"
        printf '%s' "$rows"
        ;;
    json)
        printf '%s\n' "$rows" | jq -R -s '
            split("\n") | map(select(length > 0) | split("\t")
            | {Bucket: .[0], Region: .[1], CreateDate: .[2]})'
        ;;
    human)
        echo "列出存储桶（profile ${profile:-default}）："
        if [ -z "$rows" ]; then
            echo "没有找到存储桶。"
        else
            echo "存储桶                                            地域            创建时间"
            printf '%s\n' "$rows" | awk 'BEGIN {FS="\t"} NF == 0 {next} {printf "%-48s  %-14s  %s\n", $1, $2, $3}'
        fi
        ;;
    esac

    log_result "${profile:-}" "global" "cos" "get" "$rows" "$format"
}

cos_list_objects() {
    local uri=$1
    local -a extra
    shift || true
    extra=("$@")

    if [ -z "$uri" ]; then
        echo "错误：需要 cos://桶名[/前缀]。" >&2
        echo "用法：$0 cos get-obj cos://<桶>[/前缀] [-r]" >&2
        return 1
    fi
    if ! [[ "$uri" == cos://* ]]; then
        echo "错误：路径必须以 cos:// 开头。" >&2
        return 1
    fi

    _cos_cli ls "$uri" --limit 1000 "${extra[@]}"
}

cos_create() {
    local bucket=$1
    local bucket_region=${2:-${region:-ap-guangzhou}}

    if [ -z "$bucket" ]; then
        echo "错误：需要提供桶名（含 appid 后缀，如 mybucket-1250000000）。" >&2
        echo "用法：$0 cos add <桶名> [地域]" >&2
        return 1
    fi

    echo "创建存储桶：${bucket}（${bucket_region}）"
    if _cos_cli mb "cos://${bucket}" -e "cos.${bucket_region}.myqcloud.com"; then
        log_result "${profile:-}" "$bucket_region" "cos" "add" "created ${bucket}"
        return 0
    fi
    echo "错误：创建存储桶失败。" >&2
    return 1
}

cos_delete() {
    local bucket=$1
    local force=false
    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --force) force=true ;;
        *) echo "错误：未知参数：$1" >&2; return 1 ;;
        esac
        shift
    done

    if [ -z "$bucket" ]; then
        bucket=$(resolve_from_candidates "" "选择要删除的存储桶" "错误：没有找到存储桶。" \
            "$(_list_bucket_names)") || return 1
    fi

    local -a flags=()
    if [ "$force" = true ]; then
        confirm_action "删除存储桶 ${bucket} 及其中全部对象（不可恢复）" || return 1
        flags=(-f)
    else
        confirm_action "删除存储桶 ${bucket}（桶必须为空，否则失败）" || return 1
    fi

    echo "删除存储桶：${bucket}"
    if _cos_cli rb "cos://${bucket}" "${flags[@]}"; then
        log_delete_operation "${profile:-}" "global" "cos" "$bucket" "存储桶" "成功"
        return 0
    fi
    echo "错误：删除存储桶失败（桶非空需加 --force）。" >&2
    log_delete_operation "${profile:-}" "global" "cos" "$bucket" "存储桶" "失败"
    return 1
}

# 桶名候选行（供 fzf 选择）
_list_bucket_names() {
    _cos_cli ls 2>/dev/null | _cos_table_to_tsv | awk -F'\t' 'NF >= 2 {print $1 " (" $2 ")"}'
}

cos_upload() {
    local src=$1 dst=$2
    local -a flags
    if [ -z "$src" ] || [ -z "$dst" ]; then
        echo "错误：需要本地路径与 cos:// 目标。" >&2
        echo "用法：$0 cos upload <本地文件|目录> cos://<桶>/<路径>" >&2
        return 1
    fi
    [ -d "$src" ] && flags=(-r)

    echo "上传：${src} -> ${dst}"
    _cos_cli cp "$src" "$dst" "${flags[@]}"
}

cos_download() {
    local src=$1 dst=$2
    local -a flags
    if [ -z "$src" ] || [ -z "$dst" ]; then
        echo "错误：需要 cos:// 源与本地目标。" >&2
        echo "用法：$0 cos download cos://<桶>/<路径> <本地路径>" >&2
        return 1
    fi
    [[ "$dst" == */ ]] && flags=(-r)

    echo "下载：${src} -> ${dst}"
    _cos_cli cp "$src" "$dst" "${flags[@]}"
}

cos_sync() {
    local src=$1 dst=$2
    if [ -z "$src" ] || [ -z "$dst" ]; then
        echo "错误：需要源与目标（其一为 cos:// 路径）。" >&2
        echo "用法：$0 cos sync <本地目录> cos://<桶>/<路径>" >&2
        return 1
    fi
    echo "同步：${src} -> ${dst}"
    _cos_cli sync "$src" "$dst"
}

cos_stat() {
    local uri=$1
    if [ -z "$uri" ]; then
        echo "错误：需要 cos://桶/对象。" >&2
        return 1
    fi
    _cos_cli stat "$uri"
}

cos_du() {
    local uri=$1
    if [ -z "$uri" ]; then
        echo "错误：需要 cos://桶[/前缀]。" >&2
        return 1
    fi
    _cos_cli du "$uri"
}

cos_signurl() {
    local uri=$1
    local expire=${2:-3600}
    if [ -z "$uri" ]; then
        echo "错误：需要 cos://桶/对象。" >&2
        return 1
    fi
    _cos_cli signurl "$uri" -t "$expire"
}

cos_remove() {
    local uri=$1
    local recursive=false
    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
        -r | --recursive) recursive=true ;;
        *) echo "错误：未知参数：$1" >&2; return 1 ;;
        esac
        shift
    done

    if [ -z "$uri" ]; then
        echo "错误：需要 cos://桶/路径。" >&2
        return 1
    fi

    confirm_action "删除对象 ${uri}$([ "$recursive" = true ] && echo '（递归）')，不可恢复" || return 1

    local -a flags=(-f)
    [ "$recursive" = true ] && flags+=(-r)
    echo "删除对象：${uri}"
    if _cos_cli rm "$uri" "${flags[@]}"; then
        log_delete_operation "${profile:-}" "global" "cos" "$uri" "对象" "成功"
        return 0
    fi
    log_delete_operation "${profile:-}" "global" "cos" "$uri" "对象" "失败"
    return 1
}
