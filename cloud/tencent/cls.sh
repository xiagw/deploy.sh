#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# CLS（日志服务）：日志集/日志主题列表、日志检索、主题创建删除

CLS_PAGE_SIZE=100
CLS_SEARCH_PAGE_SIZE=1000

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_cls_help() {
    echo "CLS (日志服务) 操作："
    echo "  get [format]                              - 列出日志集（LogsetId/名称/主题数/创建时间/地域）"
    echo "  get-topic [日志集ID] [format]             - 列出日志主题（TopicId/名称/存储天数/分区数）"
    echo "  search <主题ID> <查询语句> [起始] [结束]   - 检索日志（时间用 epoch 秒，默认最近 1 小时）"
    echo "  add-topic <日志集ID> <主题名> [存储天数]   - 创建日志主题（写操作，需确认）"
    echo "  del-topic [主题ID]                        - 删除日志主题（需确认，主题内日志一并删除）"
    echo
    echo "示例："
    echo "  $0 cls get"
    echo "  $0 cls get json | jq '.Logsets[].LogsetId'"
    echo "  $0 cls get-topic"
    echo "  $0 cls get-topic 8b7e0b1c-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
    echo "  $0 cls search 9c1f2a3b-xxxx-xxxx-xxxx-xxxxxxxxxxxx '*'"
    echo "  $0 cls search 9c1f2a3b-xxxx-xxxx-xxxx-xxxxxxxxxxxx 'level:ERROR' 1758000000 1758086400"
    echo "  $0 cls add-topic 8b7e0b1c-xxxx-xxxx-xxxx-xxxxxxxxxxxx app-log 30"
    echo "  $0 cls del-topic 9c1f2a3b-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
    echo
    echo "注意：CLS 按地域分集群，-r 必须显式指定地域；日志集接口不返回地域字段，表中地域即请求地域。"
    echo "      search 的命中条数写到 stderr，stdout 只有 JSON（可直接管道给 jq）。"
}

handle_cls_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) cls_list "$@" ;;
    get-topic) cls_topic_list "$@" ;;
    search) cls_search "$@" ;;
    add-topic) cls_topic_add "$@" ;;
    del-topic) cls_topic_del "$@" ;;
    help | -h | --help) show_cls_help ;;
    *)
        echo "错误：未知的 CLS 操作：${operation}" >&2
        show_cls_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取日志集全量，并把请求地域写入每条记录（接口不返回地域）
# 契约: stdout 为 {"TotalCount":N,"Region":"ap-guangzhou","Logsets":[...]}；失败返回 1 且不污染 stdout
_cls_fetch_logsets() {
    local offset=0 page merged='{"TotalCount":0,"Logsets":[]}' total

    while :; do
        if ! page=$(call_tencent_api cls DescribeLogsets --Offset "$offset" --Limit "$CLS_PAGE_SIZE"); then
            return 1
        fi
        merged=$(jq -c --argjson p "$page" \
            '.Logsets += ($p.Logsets // []) | .TotalCount = ($p.TotalCount // 0)' <<<"$merged")
        total=$(jq -r '.TotalCount' <<<"$merged")
        offset=$((offset + CLS_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    jq -c --arg r "${region:-未知}" '.Region = $r | .Logsets |= map(. + {Region: $r})' <<<"$merged"
}

# 分页拉取日志主题全量（可按日志集过滤）
# 用法: result=$(_cls_fetch_topics [日志集ID])
# 契约: stdout 为 {"TotalCount":N,"Topics":[...]}；失败返回 1 且不污染 stdout
_cls_fetch_topics() {
    local logset_id=${1:-}
    local offset=0 page merged='{"TotalCount":0,"Topics":[]}' total api_args

    while :; do
        api_args=(--Offset "$offset" --Limit "$CLS_PAGE_SIZE")
        [ -n "$logset_id" ] && api_args+=(--Filters "$(jq -nc --arg id "$logset_id" '[{Key: "logsetId", Values: [$id]}]')")
        if ! page=$(call_tencent_api cls DescribeTopics "${api_args[@]}"); then
            return 1
        fi
        merged=$(jq -c --argjson p "$page" \
            '.Topics += ($p.Topics // []) | .TotalCount = ($p.TotalCount // 0)' <<<"$merged")
        total=$(jq -r '.TotalCount' <<<"$merged")
        offset=$((offset + CLS_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 解析日志集 ID（已给出则直通，否则 fzf 选择），stdout 只有日志集 ID
_cls_resolve_logset_id() {
    local current=$1 prompt=$2 all candidates

    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(_cls_fetch_logsets); then
        echo "错误：无法获取日志集列表。请检查凭证/权限，以及该账号是否已开通 CLS。" >&2
        return 1
    fi

    candidates=$(jq -r '.Logsets[]? | "\(.LogsetId) (\(.LogsetName // "-")) [\(.TopicCount // 0) 主题]"' <<<"$all")
    resolve_from_candidates "" "$prompt" "错误：当前地域没有日志集。" "$candidates"
}

# 解析日志主题 ID（已给出则直通，否则 fzf 选择），stdout 只有主题 ID
_cls_resolve_topic_id() {
    local current=$1 prompt=$2 all candidates

    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(_cls_fetch_topics); then
        echo "错误：无法获取日志主题列表。请检查凭证/权限，以及该账号是否已开通 CLS。" >&2
        return 1
    fi

    candidates=$(jq -r '.Topics[]? | "\(.TopicId) (\(.TopicName // "-")) [日志集 \(.LogsetId // "-")]"' <<<"$all")
    resolve_from_candidates "" "$prompt" "错误：当前地域没有日志主题。" "$candidates"
}

_CLS_LOGSET_HEADER="日志集ID\t名称\t主题数\t创建时间\t地域"
_CLS_LOGSET_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-40s  %-20s  %-6s  %-20s  %s\n", $1, substr($2,1,18), $3, $4, $5}'
_CLS_LOGSET_HUMAN_HEADER="日志集ID                                 名称                  主题数  创建时间               地域"

_CLS_TOPIC_HEADER="主题ID\t名称\t日志集ID\t存储天数\t分区数\t创建时间"
_CLS_TOPIC_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-40s  %-20s  %-40s  %-8s  %-6s  %s\n", $1, substr($2,1,18), $3, $4, $5, $6}'
_CLS_TOPIC_HUMAN_HEADER="主题ID                                   名称                  日志集ID                                 存储天数  分区数  创建时间"

# ---------- 命令 ----------

cls_list() {
    local format=${1:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_cls_fetch_logsets); then
        echo "错误：无法获取日志集列表（地域 ${region:-未知}）。" >&2
        echo "若提示 CLS service is unregistered，需先在控制台开通日志服务。" >&2
        return 1
    fi

    format_output "$result" "$format" "cls" "get" \
        "$_CLS_LOGSET_HEADER" \
        '.Logsets[]? | [.LogsetId, (.LogsetName // "-"), ((.TopicCount // 0) | tostring), (.CreateTime // "-"), (.Region // "-")] | @tsv' \
        "$_CLS_LOGSET_AKW" \
        "没有找到日志集。" \
        "列出日志集（地域 ${region:-未知}，共 $(jq -r '.TotalCount' <<<"$result") 个）：" \
        "$_CLS_LOGSET_HUMAN_HEADER"
}

# 列出日志主题：未指定日志集时 fzf 选择
cls_topic_list() {
    local logset_id=${1:-}
    local format=${2:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    logset_id=$(_cls_resolve_logset_id "$logset_id" "选择要查看主题的日志集") || return 1
    if ! result=$(_cls_fetch_topics "$logset_id"); then
        echo "错误：无法获取日志主题列表（日志集 ${logset_id}）。" >&2
        return 1
    fi

    format_output "$result" "$format" "cls" "get-topic" \
        "$_CLS_TOPIC_HEADER" \
        '.Topics[]? | [.TopicId, (.TopicName // "-"), (.LogsetId // "-"), ((.Period // 0) | tostring), ((.PartitionCount // 0) | tostring), (.CreateTime // "-")] | @tsv' \
        "$_CLS_TOPIC_AKW" \
        "日志集 ${logset_id} 下没有日志主题。" \
        "列出日志主题（日志集 ${logset_id}，共 $(jq -r '.TotalCount' <<<"$result") 个）：" \
        "$_CLS_TOPIC_HUMAN_HEADER"
}

# 检索日志：输入时间为 epoch 秒，API 的 From/To 是毫秒，故内部乘 1000
# 输出: 命中条数写 stderr，stdout 只有合并后的 JSON（含 Results）
cls_search() {
    local topic_id=$1
    local query=${2:-*}
    local now from to offset=0 page merged count

    if [ -z "$topic_id" ]; then
        echo "错误：需要提供日志主题ID。" >&2
        echo "用法：$0 cls search <主题ID> <查询语句> [起始epoch秒] [结束epoch秒]" >&2
        return 1
    fi

    now=$(date +%s)
    from=${3:-$((now - 3600))}
    to=${4:-$now}
    if ! [[ "$from" =~ ^[0-9]+$ ]] || ! [[ "$to" =~ ^[0-9]+$ ]]; then
        echo "错误：起始/结束时间必须是 epoch 秒（整数）。" >&2
        return 1
    fi
    if [ "$from" -ge "$to" ]; then
        echo "错误：起始时间 ${from} 必须小于结束时间 ${to}。" >&2
        return 1
    fi

    merged='{"Results":[]}'
    while :; do
        if ! page=$(call_tencent_api cls SearchLog \
            --TopicId "$topic_id" \
            --QueryString "$query" \
            --From "$((from * 1000))" \
            --To "$((to * 1000))" \
            --Sort desc \
            --Offset "$offset" \
            --Limit "$CLS_SEARCH_PAGE_SIZE"); then
            echo "错误：日志检索失败（主题 ${topic_id}）。" >&2
            return 1
        fi
        merged=$(jq -c --argjson p "$page" '.Results += ($p.Results // [])' <<<"$merged")
        count=$(jq -r '(.Results // []) | length' <<<"$page")
        offset=$((offset + CLS_SEARCH_PAGE_SIZE))

        [ "$(jq -r '.ListOver // false' <<<"$page")" = "true" ] && break
        [ "$count" -eq 0 ] && break
        [ "$count" -lt "$CLS_SEARCH_PAGE_SIZE" ] && break
    done

    count=$(jq -r '.Results | length' <<<"$merged")
    echo "共命中 ${count} 条（主题 ${topic_id}，查询 '${query}'，时间 [${from}, ${to})）。" >&2
    jq '.' <<<"$merged"
    log_result "${profile:-}" "${region:-}" "cls" "search" "$merged" "json"
}

# 创建日志主题：只需参数正确；Period 为存储天数
cls_topic_add() {
    local logset_id=${1:-}
    local topic_name=$2
    local period=${3:-}
    local api_args

    if [ -z "$topic_name" ]; then
        echo "错误：需要提供主题名称。" >&2
        echo "用法：$0 cls add-topic <日志集ID> <主题名> [存储天数]" >&2
        return 1
    fi
    if [ -n "$period" ]; then
        if ! [[ "$period" =~ ^[0-9]+$ ]] || [ "$period" -lt 1 ] || [ "$period" -gt 3600 ]; then
            echo "错误：存储天数必须是 1-3600 的整数（3640 表示永久）。" >&2
            return 1
        fi
    fi

    logset_id=$(_cls_resolve_logset_id "$logset_id" "选择要创建主题的日志集") || return 1

    confirm_action "在日志集 ${logset_id} 创建日志主题 ${topic_name}（存储 ${period:-默认} 天），按存储量计费" || return 1

    api_args=(--LogsetId "$logset_id" --TopicName "$topic_name")
    [ -n "$period" ] && api_args+=(--Period "$period")

    echo "创建日志主题：${topic_name}"
    call_api_logged "cls" "add-topic" "错误：创建日志主题失败。" -- cls CreateTopic "${api_args[@]}"
}

# 删除日志主题：主题内数据一并删除
cls_topic_del() {
    local topic_id

    topic_id=$(_cls_resolve_topic_id "$1" "选择要删除的日志主题") || return 1

    confirm_action "删除日志主题 ${topic_id}，主题内日志数据一并删除且不可恢复" || return 1

    echo "删除日志主题：${topic_id}"
    call_api_del_logged "cls" "$topic_id" "CLS日志主题" "错误：删除日志主题 ${topic_id} 失败。" -- \
        cls DeleteTopic --TopicId "$topic_id"
}
