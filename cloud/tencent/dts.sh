#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# DTS（数据传输服务）：迁移/同步/订阅任务列表与生命周期操作

DTS_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_dts_help() {
    echo "DTS (数据传输服务) 操作："
    echo "  get [format]                            - 列出迁移任务（json/tsv/human）"
    echo "  get-sync [format]                       - 列出同步任务"
    echo "  get-subscribe [format]                  - 列出数据订阅任务"
    echo "  add <名称> --src-type <类型> --dst-type <类型> [选项] - 创建迁移服务（写操作，需确认）"
    echo "  del [任务ID]                            - 删除迁移/同步任务（需确认，订阅任务需先隔离）"
    echo "  start [任务ID]                          - 启动迁移/同步任务（需确认）"
    echo "  stop [任务ID]                           - 停止迁移/同步任务（需确认）"
    echo "  status [任务ID] [format]                - 查看任务状态（format=json 输出 API 原始返回）"
    echo
    echo "add 选项："
    echo "  --src-type    源数据库类型（必填，如 mysql/redis/mongodb/postgresql/sqlserver）"
    echo "  --dst-type    目标数据库类型（必填，同上）"
    echo "  --src-region  源地域（默认当前 -r 地域）"
    echo "  --dst-region  目标地域（必须等于 -r 地域，API 限制）"
    echo "  --class       实例规格 small/medium/large/xlarge/2xlarge（默认 medium）"
    echo
    echo "示例："
    echo "  $0 dts get"
    echo "  $0 dts get json | jq '.JobList[].JobId'"
    echo "  $0 dts add my-migrate --src-type mysql --dst-type mysql"
    echo "  $0 dts status dts-xxxxxxxx"
    echo "  $0 dts start dts-xxxxxxxx"
    echo "  $0 dts stop dts-xxxxxxxx"
    echo "  $0 dts del dts-xxxxxxxx"
    echo
    echo "注意：任务ID 可省略，省略时用 fzf 在迁移/同步/订阅三类任务中交互选择；"
    echo "      add 只创建迁移服务空壳，源/目标连接信息需在控制台继续配置。"
}

handle_dts_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) dts_list "$@" ;;
    get-sync) dts_sync_list "$@" ;;
    get-subscribe) dts_subscribe_list "$@" ;;
    add) dts_add "$@" ;;
    del) dts_del "$@" ;;
    start) dts_start "$@" ;;
    stop) dts_stop "$@" ;;
    status) dts_status "$@" ;;
    help | -h | --help) show_dts_help ;;
    *)
        echo "错误：未知的 DTS 操作：${operation}" >&2
        show_dts_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取某类任务全量
# 用法: result=$(_dts_fetch migration|sync|subscribe)
# 契约: stdout 为 {"TotalCount":N,"JobList":[...]}（订阅为 "Items"）；失败返回 1 且不污染 stdout
_dts_fetch() {
    local kind=$1
    local action key offset=0 page merged total

    case "$kind" in
    migration)
        action=DescribeMigrationJobs
        key=JobList
        ;;
    sync)
        action=DescribeSyncJobs
        key=JobList
        ;;
    subscribe)
        action=DescribeSubscribeJobs
        key=Items
        ;;
    *)
        echo "错误：未知的 DTS 任务类型：${kind}" >&2
        return 1
        ;;
    esac

    merged=$(jq -nc --arg k "$key" '{TotalCount: 0} + {($k): []}')
    while :; do
        if ! page=$(call_tencent_api dts "$action" --Offset "$offset" --Limit "$DTS_PAGE_SIZE"); then
            return 1
        fi
        merged=$(jq -c --arg k "$key" --argjson p "$page" \
            '.[$k] += ($p[$k] // []) | .TotalCount = ($p.TotalCount // 0)' <<<"$merged")
        total=$(jq -r '.TotalCount' <<<"$merged")
        offset=$((offset + DTS_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 任务行 jq 过滤器（7 列 TSV：任务ID 名称 类型 状态 源 目标 创建时间）
_dts_jq_filter() {
    case "$1" in
    migration)
        cat <<'JQ'
.JobList[]? | [
    .JobId,
    (.JobName // "-"),
    "迁移",
    (.Status // "-"),
    "\(.SrcInfo.DatabaseType // "-")@\(.SrcInfo.Region // "-")",
    "\(.DstInfo.DatabaseType // "-")@\(.DstInfo.Region // "-")",
    (.CreateTime // "-")
] | @tsv
JQ
        ;;
    sync)
        cat <<'JQ'
.JobList[]? | [
    .JobId,
    (.JobName // "-"),
    "同步",
    (.Status // "-"),
    "\(.SrcDatabaseType // "-")@\(.SrcRegion // "-")",
    "\(.DstDatabaseType // "-")@\(.DstRegion // "-")",
    (.CreateTime // "-")
] | @tsv
JQ
        ;;
    subscribe)
        cat <<'JQ'
.Items[]? | [
    .SubscribeId,
    (.SubscribeName // "-"),
    "订阅",
    (.Status // "-"),
    "\(.Product // "-")@\(.InstanceId // "-")",
    (.Topic // "-"),
    (.CreateTime // "-")
] | @tsv
JQ
        ;;
    esac
}

# 单任务详情归一化 jq 过滤器（各类型字段名不同，统一成同一组键）
_dts_summary_jq() {
    case "$1" in
    migration)
        cat <<'JQ'
{
    Kind: "迁移",
    JobId: .JobId,
    JobName: (.JobName // "-"),
    Status: (.Status // "-"),
    RunMode: (.RunMode // "-"),
    Source: "\(.SrcInfo.DatabaseType // "-")@\(.SrcInfo.Region // "-")",
    Target: "\(.DstInfo.DatabaseType // "-")@\(.DstInfo.Region // "-")",
    CreateTime: (.CreateTime // "-"),
    BriefMsg: (.BriefMsg // "")
}
JQ
        ;;
    sync)
        cat <<'JQ'
{
    Kind: "同步",
    JobId: .JobId,
    JobName: (.JobName // "-"),
    Status: (.Status // "-"),
    RunMode: (.RunMode // "-"),
    Source: "\(.SrcDatabaseType // "-")@\(.SrcRegion // "-")",
    Target: "\(.DstDatabaseType // "-")@\(.DstRegion // "-")",
    CreateTime: (.CreateTime // "-"),
    BriefMsg: ""
}
JQ
        ;;
    subscribe)
        cat <<'JQ'
{
    Kind: "订阅",
    JobId: .SubscribeId,
    JobName: (.SubscribeName // "-"),
    Status: (.Status // "-"),
    RunMode: ((.PayType // 0) | tostring),
    Source: "\(.Product // "-")@\(.InstanceId // "-")",
    Target: (.Topic // "-"),
    CreateTime: (.CreateTime // "-"),
    BriefMsg: ""
}
JQ
        ;;
    esac
}

_DTS_TABLE_HEADER="任务ID\t名称\t类型\t状态\t源\t目标\t创建时间"
_DTS_HUMAN_HEADER="任务ID                          名称                类型  状态        源                    目标                  创建时间"
_DTS_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-30s  %-18s  %-4s  %-10s  %-21s  %-20s  %s\n", substr($1,1,28), substr($2,1,16), $3, $4, substr($5,1,19), substr($6,1,18), $7}'

# 统一列表输出
# 用法: _dts_print_list <kind> <operation> <format> <title> <empty_message>
_dts_print_list() {
    local kind=$1 operation=$2 format=$3 title=$4 empty_message=$5
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_dts_fetch "$kind"); then
        echo "错误：无法获取 DTS 任务列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "dts" "$operation" \
        "$_DTS_TABLE_HEADER" \
        "$(_dts_jq_filter "$kind")" \
        "$_DTS_AKW" \
        "$empty_message" \
        "$title" \
        "$_DTS_HUMAN_HEADER"
}

# 判定任务类型（不带 ID 前缀猜测，直接用带过滤条件的接口查）
# 用法: kind=$(_dts_kind_of <任务ID>) || return 1
_dts_kind_of() {
    local id=$1 result

    if result=$(call_tencent_api dts DescribeMigrationJobs --JobId "$id" --Offset 0 --Limit 1 2>/dev/null) &&
        [ "$(jq -r '.TotalCount // 0' <<<"$result")" -gt 0 ]; then
        echo migration
        return 0
    fi
    if result=$(call_tencent_api dts DescribeSyncJobs --JobId "$id" --Offset 0 --Limit 1 2>/dev/null) &&
        [ "$(jq -r '.TotalCount // 0' <<<"$result")" -gt 0 ]; then
        echo sync
        return 0
    fi
    if result=$(call_tencent_api dts DescribeSubscribeJobs --SubscribeId "$id" --Offset 0 --Limit 1 2>/dev/null) &&
        [ "$(jq -r '.TotalCount // 0' <<<"$result")" -gt 0 ]; then
        echo subscribe
        return 0
    fi

    return 1
}

# 解析任务 ID（已给出则直通，否则在迁移/同步/订阅合并列表中 fzf 选择），stdout 只有任务 ID
_dts_resolve_job_id() {
    local current=$1 prompt=$2
    local mig sync sub combined candidates

    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi

    if ! mig=$(_dts_fetch migration); then
        echo "错误：无法获取 DTS 迁移任务列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    sync=$(_dts_fetch sync) || sync='{"TotalCount":0,"JobList":[]}'
    sub=$(_dts_fetch subscribe) || sub='{"TotalCount":0,"Items":[]}'

    combined=$(
        {
            jq -r '.JobList[]? | "\(.JobId) (\(.JobName // "-")) [迁移 \(.Status // "-")]"' <<<"$mig"
            jq -r '.JobList[]? | "\(.JobId) (\(.JobName // "-")) [同步 \(.Status // "-")]"' <<<"$sync"
            jq -r '.Items[]? | "\(.SubscribeId) (\(.SubscribeName // "-")) [订阅 \(.Status // "-")]"' <<<"$sub"
        } | sed '/^$/d'
    )

    candidates=$combined
    resolve_from_candidates "" "$prompt" "错误：当前地域没有 DTS 任务（迁移/同步/订阅）。" "$candidates"
}

# ---------- 命令 ----------

dts_list() {
    _dts_print_list migration "get" "${1:-human}" \
        "DTS 迁移任务（地域 ${region:-未知}）：" \
        "没有找到 DTS 迁移任务。"
}

dts_sync_list() {
    _dts_print_list sync "get-sync" "${1:-human}" \
        "DTS 同步任务（地域 ${region:-未知}）：" \
        "没有找到 DTS 同步任务。"
}

dts_subscribe_list() {
    _dts_print_list subscribe "get-subscribe" "${1:-human}" \
        "DTS 订阅任务（地域 ${region:-未知}）：" \
        "没有找到 DTS 订阅任务。"
}

# 创建迁移服务：必填参数缺失时一次性列出
dts_add() {
    local name=$1
    shift || true
    local src_type="" dst_type=""
    local src_region=${region:-} dst_region=${region:-}
    local instance_class=medium

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --src-type)
            src_type=${2:-}
            shift || true
            ;;
        --dst-type)
            dst_type=${2:-}
            shift || true
            ;;
        --src-region)
            src_region=${2:-$src_region}
            shift || true
            ;;
        --dst-region)
            dst_region=${2:-$dst_region}
            shift || true
            ;;
        --class)
            instance_class=${2:-$instance_class}
            shift || true
            ;;
        *)
            echo "错误：未知参数：${1}" >&2
            return 1
            ;;
        esac
        shift
    done

    if [ -z "$name" ] || [ -z "$src_type" ] || [ -z "$dst_type" ]; then
        echo "错误：创建迁移服务缺少必填参数。" >&2
        echo "必填：任务名称、--src-type（源数据库类型）、--dst-type（目标数据库类型）。" >&2
        echo "用法：$0 dts add <名称> --src-type mysql --dst-type mysql [--src-region ap-guangzhou] [--dst-region ap-guangzhou] [--class medium]" >&2
        return 1
    fi
    if [ -n "${region:-}" ] && [ "$dst_region" != "$region" ]; then
        echo "错误：--dst-region ${dst_region} 必须等于请求地域 ${region}（API 限制），请改用 -r ${dst_region} 重试。" >&2
        return 1
    fi

    confirm_action "创建 DTS 迁移服务 ${name}（${src_type}@${src_region} -> ${dst_type}@${dst_region}，规格 ${instance_class}），实例按规格计费" || return 1

    echo "创建 DTS 迁移服务：${name}"
    call_api_logged "dts" "add" "错误：创建迁移服务失败。" -- \
        dts CreateMigrationService \
        --SrcDatabaseType "$src_type" \
        --DstDatabaseType "$dst_type" \
        --SrcRegion "$src_region" \
        --DstRegion "$dst_region" \
        --InstanceClass "$instance_class" \
        --JobName "$name"
}

# 启动/停止共用：按任务类型分发到迁移或同步接口
# 用法: _dts_change <start|stop> [任务ID]
_dts_change() {
    local verb=$1 job_arg=$2
    local id kind action label

    if [ "$verb" = "start" ]; then
        label=启动
    else
        label=停止
    fi

    id=$(_dts_resolve_job_id "$job_arg" "选择要${label}的 DTS 任务") || return 1
    if ! kind=$(_dts_kind_of "$id"); then
        echo "错误：任务 ${id} 不在当前地域的迁移/同步/订阅列表中。" >&2
        return 1
    fi

    case "${kind}:${verb}" in
    migration:start)
        action=StartMigrateJob
        ;;
    migration:stop)
        action=StopMigrateJob
        ;;
    sync:start)
        action=StartSyncJob
        ;;
    sync:stop)
        action=StopSyncJob
        ;;
    *)
        echo "错误：订阅任务 ${id} 不支持 ${verb}（订阅走 StartSubscribe/ResumeSubscribe，本工具未封装）。" >&2
        return 1
        ;;
    esac

    confirm_action "${label} DTS ${kind} 任务 ${id}" || return 1

    echo "${label} DTS ${kind} 任务：${id}"
    call_api_logged "dts" "$verb" "错误：${label}任务 ${id} 失败。" -- dts "$action" --JobId "$id"
}

dts_start() {
    _dts_change start "$1"
}

dts_stop() {
    _dts_change stop "$1"
}

# 删除任务：订阅任务不能直接删除，需先隔离
dts_del() {
    local job_arg=$1
    local id kind action

    id=$(_dts_resolve_job_id "$job_arg" "选择要删除的 DTS 任务") || return 1
    if ! kind=$(_dts_kind_of "$id"); then
        echo "错误：任务 ${id} 不在当前地域的迁移/同步/订阅列表中。" >&2
        return 1
    fi

    case "$kind" in
    migration) action=DestroyMigrateJob ;;
    sync) action=DestroySyncJob ;;
    *)
        echo "错误：订阅任务 ${id} 不能直接删除，需先隔离（IsolateSubscribe）后由系统回收。" >&2
        return 1
        ;;
    esac

    confirm_action "删除 DTS ${kind} 任务 ${id}，任务配置不可恢复" || return 1

    echo "删除 DTS ${kind} 任务：${id}"
    call_api_del_logged "dts" "$id" "DTS任务(${kind})" "错误：删除任务 ${id} 失败。" -- \
        dts "$action" --JobId "$id"
}

# 查看任务状态：json 输出 API 原始返回，其余输出归一化键值
dts_status() {
    local job_arg=$1
    local format=${2:-human}
    local id kind result summary

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_dts_resolve_job_id "$job_arg" "选择要查看状态的 DTS 任务") || return 1
    if ! kind=$(_dts_kind_of "$id"); then
        echo "错误：任务 ${id} 不在当前地域的迁移/同步/订阅列表中。" >&2
        return 1
    fi

    case "$kind" in
    migration)
        if ! result=$(call_tencent_api dts DescribeMigrationDetail --JobId "$id"); then
            echo "错误：获取迁移任务 ${id} 详情失败。" >&2
            return 1
        fi
        summary=$(jq -c "$(_dts_summary_jq migration)" <<<"$result")
        ;;
    sync)
        if ! result=$(call_tencent_api dts DescribeSyncJobs --JobId "$id" --Offset 0 --Limit 1); then
            echo "错误：获取同步任务 ${id} 详情失败。" >&2
            return 1
        fi
        summary=$(jq -c "$(_dts_summary_jq sync)" <<<"$(jq -c '.JobList[0] // empty' <<<"$result")")
        ;;
    subscribe)
        if ! result=$(call_tencent_api dts DescribeSubscribeDetail --SubscribeId "$id"); then
            echo "错误：获取订阅任务 ${id} 详情失败。" >&2
            return 1
        fi
        summary=$(jq -c "$(_dts_summary_jq subscribe)" <<<"$result")
        ;;
    esac

    if [ -z "$summary" ] || [ "$summary" = "null" ]; then
        echo "错误：任务 ${id} 详情为空。" >&2
        return 1
    fi

    if [ "$format" = "json" ]; then
        echo "$result"
    else
        jq -r '
            "任务ID     : \(.JobId)",
            "名称       : \(.JobName)",
            "类型       : \(.Kind)",
            "状态       : \(.Status)",
            "计费/模式  : \(.RunMode)",
            "源         : \(.Source)",
            "目标       : \(.Target)",
            "创建时间   : \(.CreateTime)",
            "错误信息   : \(if .BriefMsg == "" then "-" else .BriefMsg end)"
        ' <<<"$summary"
    fi

    log_result "${profile:-}" "${region:-}" "dts" "status" "$summary" "$format"
}
