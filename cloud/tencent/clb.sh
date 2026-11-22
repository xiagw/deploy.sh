#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# CLB（传统型负载均衡）

CLB_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_clb_help() {
    echo "CLB (负载均衡) 操作："
    echo "  get [format]                             - 列出当前地域 CLB（json/tsv/human）"
    echo "  get-detail [<CLB ID>] [format]             - 查看 CLB 详情（ID 可选，fzf 选择；首参为格式时视作省略 ID）"
    echo "  get-listener [<CLB ID>] [format]         - 列出 CLB 监听器（同上）"
    echo "  add <名称> <类型 公网|内网> [VPC ID]     - 创建 CLB（内网需 VPC，子网自动 fzf 选择）"
    echo "  set [<CLB ID>] [<新名称>]                - 修改 CLB 名称（均可选，fzf 选择/交互输入）"
    echo "  del [<CLB ID>]                           - 删除 CLB（确认）"
    echo
    echo "说明："
    echo "  公网 CLB 的 VIP 由平台自动分配，CreateLoadBalancer 没有 EIP 参数；网络计费默认按流量后付费。"
    echo "  内网 CLB 必须指定 VPC 与子网，VPC 未给出时 fzf 选择。"
    echo
    echo "示例："
    echo "  $0 clb get"
    echo "  $0 clb get json | jq '.LoadBalancerSet[].LoadBalancerId'"
    echo "  $0 clb get-detail lb-xxxxxxxx"
    echo "  $0 clb get-listener lb-xxxxxxxx"
    echo "  $0 clb get-listener lb-xxxxxxxx tsv"
    echo "  $0 clb add my-clb 公网"
    echo "  $0 clb add my-internal-clb 内网 vpc-xxxxxxxx"
    echo "  $0 clb set lb-xxxxxxxx new-name"
    echo "  $0 clb del lb-xxxxxxxx"
    echo
    echo "注意：无参数时通过 fzf 交互选择。"
}

handle_clb_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) clb_list "$@" ;;
    get-detail) clb_describe "$@" ;;
    get-listener) clb_listener_list "$@" ;;
    add) clb_create "$@" ;;
    set) clb_update "$@" ;;
    del) clb_delete "$@" ;;
    help | -h | --help) show_clb_help ;;
    *)
        echo "错误：未知的 CLB 操作：${operation}" >&2
        show_clb_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量 CLB（DescribeLoadBalancers 单页上限 100）
# 契约: stdout 为 {"LoadBalancerSet":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
_clb_describe_all() {
    local offset=0 merged='{"LoadBalancerSet":[],"TotalCount":0}' page total

    while :; do
        if ! page=$(call_tencent_api clb DescribeLoadBalancers --Offset "$offset" --Limit "$CLB_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "$page" \
            '.LoadBalancerSet += ($page.LoadBalancerSet // []) | .TotalCount = ($page.TotalCount // 0)' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + CLB_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 查询单个 CLB（stdout 只有该实例 JSON 对象）
# 用法: info=$(_clb_get_info <CLB ID>) || return 1
_clb_get_info() {
    local id=$1 result count

    if ! result=$(call_tencent_api clb DescribeLoadBalancers \
        --LoadBalancerIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取 CLB ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    count=$(jq -r '.TotalCount // 0' <<<"$result")
    if [ "$count" = "0" ]; then
        echo "错误：CLB ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.LoadBalancerSet[0]' <<<"$result"
}

# 解析 CLB ID（已给出则直通，否则 fzf 选择），stdout 只有 ID
_clb_resolve_id() {
    local current=$1 prompt=$2 all candidates

    if ! all=$(_clb_describe_all); then
        echo "错误：无法获取 CLB 列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(jq -r '.LoadBalancerSet[]? | "\(.LoadBalancerId) (\(.LoadBalancerName // "无名称")) [\(if .LoadBalancerType == "OPEN" then "公网" else "内网" end)]"' <<<"$all")
    resolve_from_candidates "$current" "$prompt" "错误：当前地域没有 CLB 实例。" "$candidates"
}

# 类型/状态文本映射（列表、详情共用）
_CLB_TYPE_JQ='(if .LoadBalancerType == "OPEN" then "公网" elif .LoadBalancerType == "INTERNAL" then "内网" else (.LoadBalancerType // "-") end)'
_CLB_STATUS_JQ='(if .Status == 1 then "运行中" elif .Status == 0 then "创建中" else ((.Status // "-") | tostring) end)'

_CLB_LIST_HEADER="负载均衡ID\t名称\t类型\tVIP\t状态\t地域\t创建时间"
_CLB_LIST_AKW='BEGIN {FS="\t"; printf "%-21s  %-20s  %-6s  %-18s  %-9s  %-13s  %s\n", "负载均衡ID", "名称", "类型", "VIP", "状态", "地域", "创建时间"} NF == 0 {next} {printf "%-21s  %-20s  %-6s  %-18s  %-9s  %-13s  %s\n", $1, $2, $3, $4, $5, $6, $7}'

# 构造列表/详情共用的 jq 过滤器
# 说明: format_output 内部只调 `jq -r <filter>`，无法追加 --arg，故把地域直接拼进过滤器
_clb_list_jq() {
    printf '.LoadBalancerSet[]? | [.LoadBalancerId, (.LoadBalancerName // "-"), %s, ((.LoadBalancerVips // []) | join(",") | if . == "" then "-" else . end), %s, "%s", (.CreateTime // "-")] | @tsv' \
        "$_CLB_TYPE_JQ" "$_CLB_STATUS_JQ" "${region:-未知}"
}

# ---------- 命令 ----------

clb_list() {
    local format=${1:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if ! result=$(_clb_describe_all); then
        echo "错误：无法获取 CLB 列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "clb" "get" \
        "$_CLB_LIST_HEADER" "$(_clb_list_jq)" "$_CLB_LIST_AKW" \
        "没有找到 CLB 实例。" "列出 CLB 实例（地域 ${region:-未知}）：" "-"
}

clb_describe() {
    local lb_id=$1
    local format=${2:-human}

    if is_output_format "$lb_id"; then
        format=$lb_id
        lb_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    local id info
    id=$(_clb_resolve_id "$lb_id" "选择要查看的 CLB 实例") || return 1
    info=$(_clb_get_info "$id") || return 1

    case "$format" in
    json) echo "$info" | jq '.' ;;
    tsv)
        echo -e "$_CLB_LIST_HEADER"
        jq -nc --argjson i "$info" '{LoadBalancerSet: [$i]}' | jq -r "$(_clb_list_jq)"
        ;;
    human)
        jq -r '
            "负载均衡ID : " + (.LoadBalancerId // "-"),
            "名称       : " + (.LoadBalancerName // "-"),
            "类型       : " + '"${_CLB_TYPE_JQ}"',
            "状态       : " + '"${_CLB_STATUS_JQ}"',
            "VIP        : " + ((.LoadBalancerVips // []) | join(", ") | if . == "" then "-" else . end),
            "IP 版本    : " + (.AddressIPVersion // "-"),
            "域名       : " + ((.LoadBalancerDomain // "") | if . == "" then (.Domain // "-") else . end),
            "VPC/子网   : " + ((.VpcId // "") | if . == "" then "-" else . end) + " / " + ((.SubnetId // "") | if . == "" then "-" else . end),
            "主可用区   : " + (.MasterZone.Zone // "-"),
            "项目ID     : " + ((.ProjectId // "-") | tostring),
            "计费方式   : " + (.ChargeType // "-"),
            "网络计费   : " + (.NetworkAttributes.InternetChargeType // "-") + " / " + ((.NetworkAttributes.InternetMaxBandwidthOut // 0) | tostring) + " Mbps",
            "创建时间   : " + (.CreateTime // "-"),
            "到期时间   : " + (if (.ExpireTime // "") == "" then "-" else .ExpireTime end)
        ' <<<"$info"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "clb" "describe" "$info" "$format"
}

clb_listener_list() {
    local lb_id=$1
    local format=${2:-human}

    if is_output_format "$lb_id"; then
        format=$lb_id
        lb_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    local id result
    id=$(_clb_resolve_id "$lb_id" "选择要查看监听器的 CLB 实例") || return 1

    if ! result=$(call_tencent_api clb DescribeListeners --LoadBalancerId "$id" 2>/dev/null); then
        echo "错误：无法获取 CLB ${id} 的监听器列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "clb" "get-listener" \
        "监听器ID\t名称\t协议\t端口\t调度算法\t健康检查\t创建时间" \
        '.Listeners[]? | [.ListenerId, (.ListenerName // "-"), .Protocol, ((.Port // 0) | tostring), (.Scheduler // "-"), (if (.HealthCheck.HealthSwitch // 0) == 1 then "开" else "关" end), (.CreateTime // "-")] | @tsv' \
        'BEGIN {FS="\t"; printf "%-22s  %-18s  %-8s  %-8s  %-10s  %-8s  %s\n", "监听器ID", "名称", "协议", "端口", "调度算法", "健康检查", "创建时间"} NF == 0 {next} {printf "%-22s  %-18s  %-8s  %-8s  %-10s  %-8s  %s\n", $1, $2, $3, $4, $5, $6, $7}' \
        "CLB ${id} 没有监听器。" "CLB ${id} 的监听器：" "-"
}

clb_create() {
    local name=$1
    local type=$2
    local vpc_id=$3
    local lb_type="" subnet_id="" args=()

    case "$type" in
    公网 | OPEN | open) lb_type=OPEN ;;
    内网 | INTERNAL | internal) lb_type=INTERNAL ;;
    "")
        echo "错误：需要提供类型（公网|内网）。" >&2
        echo "用法：$0 clb add <名称> <类型 公网|内网> [VPC ID]" >&2
        return 1
        ;;
    *)
        echo "错误：不支持的类型：${type}（可选 公网|内网）。" >&2
        return 1
        ;;
    esac

    if [ -z "$name" ]; then
        echo "错误：需要提供 CLB 名称。" >&2
        echo "用法：$0 clb add <名称> <类型 公网|内网> [VPC ID]" >&2
        return 1
    fi

    if [ "$lb_type" = "INTERNAL" ]; then
        if [ -z "$vpc_id" ]; then
            vpc_id=$(resolve_resource_id "" "选择 CLB 所属 VPC" "错误：当前地域没有 VPC。" \
                '.VpcSet[]? | "\(.VpcId) (\(.VpcName // .VpcId)) [\(.CidrBlock)]"' \
                -- vpc DescribeVpcs) || return 1
        fi
        if [[ "$vpc_id" != vpc-* ]]; then
            echo "错误：VPC ID 应以 vpc- 开头：${vpc_id}" >&2
            return 1
        fi

        subnet_id=$(resolve_resource_id "" "选择 CLB 所属子网" "错误：VPC ${vpc_id} 下没有子网。" \
            '.SubnetSet[]? | "\(.SubnetId) (\(.SubnetName // .SubnetId)) [\(.CidrBlock)]"' \
            -- vpc DescribeSubnets --Filters "$(jq -nc --arg v "$vpc_id" '[{Name:"vpc-id",Values:[$v]}]')") || return 1

        args+=(--VpcId "$vpc_id" --SubnetId "$subnet_id")
    elif [ -n "$vpc_id" ]; then
        if [[ "$vpc_id" != vpc-* ]]; then
            echo "错误：VPC ID 应以 vpc- 开头：${vpc_id}" >&2
            return 1
        fi
        args+=(--VpcId "$vpc_id")
    fi

    local desc="公网（VIP 自动分配，按流量后付费）"
    [ "$lb_type" = "INTERNAL" ] && desc="内网（VPC ${vpc_id}，子网 ${subnet_id}）"

    confirm_action "创建 CLB ${name}，类型 ${desc}，按量计费" || return 1

    echo "创建 CLB：${name}（类型 ${type}）"
    call_api_logged "clb" "add" "错误：创建 CLB 失败。" -- \
        clb CreateLoadBalancer \
        --LoadBalancerType "$lb_type" \
        --Forward 1 \
        --LoadBalancerName "$name" \
        "${args[@]}"
}

clb_update() {
    local lb_id=$1 new_name=$2
    local id info name

    id=$(_clb_resolve_id "$lb_id" "选择要修改的 CLB 实例") || return 1

    if [ -z "$new_name" ]; then
        read -r -p "请输入新的 CLB 名称: " new_name
        if [ -z "$new_name" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    info=$(_clb_get_info "$id") || return 1
    name=$(jq -r '.LoadBalancerName // "-"' <<<"$info")

    confirm_action "将 CLB ${id}（${name}）重命名为 ${new_name}" || return 1

    echo "修改 CLB 名称：${id} -> ${new_name}"
    call_api_logged "clb" "set" "错误：修改 CLB 名称失败。" -- \
        clb ModifyLoadBalancerAttributes --LoadBalancerId "$id" --LoadBalancerName "$new_name"
}

clb_delete() {
    local lb_id=$1
    local id info name

    id=$(_clb_resolve_id "$lb_id" "选择要删除的 CLB 实例") || return 1
    info=$(_clb_get_info "$id") || return 1
    name=$(jq -r '.LoadBalancerName // "-"' <<<"$info")

    confirm_action "删除 CLB ${id}（${name}，$(jq -r "$_CLB_TYPE_JQ" <<<"$info")），删除后监听器与后端绑定一并失效" || return 1

    echo "删除 CLB：${id}"
    call_api_del_logged "clb" "$id" "CLB(${name})" "错误：删除 CLB 失败。" -- \
        clb DeleteLoadBalancer --LoadBalancerIds "$(jq -nc --arg i "$id" '[$i]')"
}
