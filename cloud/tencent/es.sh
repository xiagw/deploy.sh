#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# Elasticsearch Service（ES 集群）

ES_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_es_help() {
    echo "ES (Elasticsearch Service) 操作："
    echo "  get [format]                 - 列出 ES 集群（json/tsv/human）"
    echo "  get-detail [<实例ID>] [format] - 查看集群详情（实例ID可选，fzf 选择）"
    echo "  get-op [<实例ID>] [format]   - 列出集群操作记录（变更/重启等进度）"
    echo "  add <名称> --参数...         - 创建集群（必填参数缺失会逐项报错）"
    echo "  set [<实例ID>] [<新名称>]    - 修改集群名称"
    echo "  del [<实例ID>]               - 删除集群（需二次确认）"
    echo
    echo "add 必填参数（无默认值）："
    echo "  --zone <可用区>          - 如 ap-guangzhou-3"
    echo "  --version <版本>         - 5.6.4 / 6.4.3 / 6.8.2 / 7.5.1 / 7.10.1"
    echo "  --vpc-id <VPC ID>        - 集群所在私有网络"
    echo "  --subnet-id <子网 ID>    - 必须与 VPC 同属当前地域"
    echo "  --password <密码>        - 8-16 位，至少含大写/小写/数字/特殊字符中的两类"
    echo
    echo "add 可选参数："
    echo "  --node-num <节点数>      - 节点数量（2-50）"
    echo "  --node-type <节点规格>   - 如 ES.S1.MEDIUM8（2核4G），见 CreateInstance --detail"
    echo "  --disk-size <GB>         - 每节点磁盘容量"
    echo "  --disk-type <磁盘类型>   - 默认 CLOUD_SSD（CLOUD_SSD/CLOUD_PREMIUM/CLOUD_HSSD/CLOUD_BSSD）"
    echo "  --charge-type <计费方式> - POSTPAID_BY_HOUR（默认）| PREPAID"
    echo "  --charge-period <月>     - 仅 PREPAID 需要"
    echo
    echo "示例："
    echo "  $0 es get"
    echo "  $0 es get json | jq '.InstanceList[].InstanceId'"
    echo "  $0 es get-detail es-xxxxxxxx"
    echo "  $0 es get-op es-xxxxxxxx"
    echo "  $0 es add my-es --zone ap-guangzhou-3 --version 7.10.1 \\"
    echo "      --vpc-id vpc-xxxxxxxx --subnet-id subnet-xxxxxxxx --password 'Passw0rd!' \\"
    echo "      --node-num 3 --node-type ES.S1.MEDIUM8 --disk-size 100"
    echo "  $0 es set es-xxxxxxxx new-name"
    echo "  $0 es del es-xxxxxxxx"
    echo
    echo "注意：创建耗时 10-20 分钟；--node-type 可用值见 DescribeInstanceOperations 控制台或 'tccli es CreateInstance help --detail'。"
}

handle_es_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) es_list "$@" ;;
    get-detail) es_describe "$@" ;;
    get-op) es_operation_list "$@" ;;
    add) es_create "$@" ;;
    set) es_update "$@" ;;
    del) es_delete "$@" ;;
    help | -h | --help) show_es_help ;;
    *)
        echo "错误：未知的 ES 操作：${operation}" >&2
        show_es_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量集群（DescribeInstances 翻页参数 Offset/Limit，页大小上限 100）
# 契约: stdout 为 {"InstanceList":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
es_describe_all() {
    local offset=0 page total merged='{"InstanceList":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api es DescribeInstances \
            --Offset "$offset" --Limit "$ES_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "$page" \
            '.InstanceList += $page.InstanceList | .TotalCount = $page.TotalCount' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + ES_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 集群行 jq 过滤器（8 列 TSV）
_es_list_jq() {
    cat <<'JQ'
.InstanceList[]? |
[
    .InstanceId,
    (.InstanceName // "-"),
    (if .Status == 1 then "NORMAL" elif .Status == 0 then "PROCESSING" elif .Status == 2 then "INIT" elif .Status == -1 then "STOPPED" elif .Status == -2 then "DESTROYING" elif .Status == -3 then "DESTROYED" elif .Status == -4 then "ISOLATED" else ((.Status // "-") | tostring) end),
    (.EsVersion // "-"),
    ((.NodeNum // "-") | tostring),
    (if (.EsPrivateUrl // "") != "" then .EsPrivateUrl elif (.EsVip // "") != "" then "\(.EsVip):\(.EsPort // 9200)" else "-" end),
    (if (.Deadline // "") == "" then "-" else .Deadline[0:10] end),
    (if .ChargeType == "PREPAID" then "PREPAID" elif .ChargeType == "POSTPAID_BY_HOUR" then "POSTPAID" else (.ChargeType // "-") end)
]
JQ
}

# 操作记录行 jq 过滤器（5 列 TSV）
_es_operation_jq() {
    cat <<'JQ'
.Operations[]? |
[
    ((.Id // "-") | tostring),
    (.StartTime // "-"),
    (.Type // "-"),
    (.Result // "-"),
    ((.Tasks // []) | map("\(.Name) \(((.Progress // 0) * 100 | floor))%") | join(", ") | if . == "" then "-" else . end)
]
JQ
}

_ES_LIST_HEADER="实例ID\t名称\t状态\t版本\t节点数\t内网地址\t到期时间\t计费"
_ES_LIST_HUMAN_HEADER="实例ID               名称                状态          版本      节点数  内网地址                      到期时间     计费"
_ES_LIST_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-19s  %-18s  %-12s  %-8s  %-6s  %-28s  %-11s  %s\n", $1, substr($2,1,16), $3, $4, $5, substr($6,1,26), $7, $8}'

_ES_OP_HEADER="ID\t开始时间\t类型\t结果\t详情"
_ES_OP_HUMAN_HEADER="ID      开始时间              类型                        结果        详情"
_ES_OP_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-6s  %-20s  %-26s  %-10s  %s\n", $1, $2, substr($3,1,24), $4, $5}'

# 解析实例 ID（已给出则直通，否则 fzf 选择），stdout 只有实例 ID
# 用法: id=$(_es_resolve_instance_id <当前值> <提示语>) || return 1
_es_resolve_instance_id() {
    local current=$1 prompt=$2 all candidates
    if ! all=$(es_describe_all); then
        echo "错误：无法获取 ES 集群列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(echo "$all" | jq -r '.InstanceList[] |
        "\(.InstanceId) (\(.InstanceName // "无名称")) [\(if .Status == 1 then "正常" else (.Status // "-" | tostring) end)]"')
    resolve_from_candidates "$current" "$prompt" "错误：当前地域没有 ES 集群。" "$candidates"
}

# 单个集群完整信息（用 DescribeInstances --InstanceIds 取）
# 用法: info=$(_es_instance_detail <实例ID>) || return 1
_es_instance_detail() {
    local id=$1 result
    if ! result=$(call_tencent_api es DescribeInstances \
        --InstanceIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取集群 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '.TotalCount // 0' <<<"$result")" = "0" ]; then
        echo "错误：集群 ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.InstanceList[0]' <<<"$result"
}

# 读取一个 flag 的值（缺失或下一项以 - 开头则报错）
# 用法: _es_flag_value <参数名> <剩余参数个数> <值>
_es_flag_value() {
    local name=$1 count=$2 value=$3
    if [ "$count" -lt 2 ] || [ -z "$value" ] || [[ "$value" == -* ]]; then
        echo "错误：${name} 需要一个值。" >&2
        return 1
    fi
    echo "$value"
}

# ---------- 集群 ----------

es_list() {
    local format=${1:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if ! result=$(es_describe_all); then
        echo "错误：无法获取 ES 集群列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "es" "get" \
        "$_ES_LIST_HEADER" \
        "$(_es_list_jq) | @tsv" \
        "$_ES_LIST_AKW" \
        "没有找到 ES 集群。" \
        "列出 ES 集群（地域 ${region:-未知}，共 $(jq -r '.TotalCount // 0' <<<"$result") 个）：" \
        "$_ES_LIST_HUMAN_HEADER"
}

es_describe() {
    local instance_id=$1
    local format=${2:-human}
    local id info

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_es_resolve_instance_id "$instance_id" "选择要查看的 ES 集群") || return 1
    info=$(_es_instance_detail "$id") || return 1

    case "$format" in
    json) echo "$info" | jq '.' ;;
    tsv)
        echo -e "$_ES_LIST_HEADER"
        echo "{\"InstanceList\":[$info]}" | jq -r "$(_es_list_jq) | @tsv"
        ;;
    human)
        jq -r '
            "实例ID     : \(.InstanceId)",
            "名称       : \(.InstanceName // "-")",
            "状态       : \(if .Status == 1 then "NORMAL" elif .Status == 0 then "PROCESSING" elif .Status == 2 then "INIT" elif .Status == -1 then "STOPPED" elif .Status == -2 then "DESTROYING" elif .Status == -3 then "DESTROYED" elif .Status == -4 then "ISOLATED" else ((.Status // "-") | tostring) end)",
            "版本       : \(.EsVersion // "-")",
            "规格       : \(.NodeType // "-")  x \(.NodeNum // "-") 节点",
            "磁盘       : \(.DiskType // "-") / \(.DiskSize // "-") GB",
            "CPU/内存   : \(.CpuNum // "-") 核 / \(.MemSize // "-") MB",
            "内网访问   : \(.EsPrivateUrl // "-")",
            "内网域名   : \(.EsPrivateDomain // "-")",
            "Kibana     : \(.KibanaUrl // "-")",
            "VPC/子网   : \(.VpcUid // "-") / \(.SubnetUid // "-")",
            "可用区     : \(.Zone // "-")",
            "计费方式   : \(if .ChargeType == "PREPAID" then "PREPAID" elif .ChargeType == "POSTPAID_BY_HOUR" then "POSTPAID" else (.ChargeType // "-") end)",
            "到期时间   : \(if (.Deadline // "") == "" then "-" else .Deadline end)",
            "创建时间   : \(.CreateTime // "-")",
            "标签       : \((.TagList // []) | map("\(.TagKey)=\(.TagValue)") | join(", ") | if . == "" then "-" else . end)"
        ' <<<"$info"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "es" "describe" "$info" "$format"
}

es_operation_list() {
    local instance_id=$1
    local format=${2:-human}
    local result offset=0 page total merged='{"Operations":[],"TotalCount":0}'

    if is_output_format "$instance_id"; then
        format=$instance_id
        instance_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    local id
    id=$(_es_resolve_instance_id "$instance_id" "选择要查看操作记录的 ES 集群") || return 1

    while :; do
        if ! page=$(call_tencent_api es DescribeInstanceOperations \
            --InstanceId "$id" --Offset "$offset" --Limit "$ES_PAGE_SIZE" 2>/dev/null); then
            echo "错误：无法获取集群 ${id} 的操作记录。请检查您的凭证和权限。" >&2
            return 1
        fi
        merged=$(jq -c --argjson page "$page" \
            '.Operations += $page.Operations | .TotalCount = $page.TotalCount' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + ES_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done
    result=$(jq -c '.' <<<"$merged")

    format_output "$result" "$format" "es" "get-op" \
        "$_ES_OP_HEADER" \
        "$(_es_operation_jq) | @tsv" \
        "$_ES_OP_AKW" \
        "没有找到操作记录。" \
        "列出集群 ${id} 的操作记录（共 $(jq -r '.TotalCount // 0' <<<"$result") 条）：" \
        "$_ES_OP_HUMAN_HEADER"
}

es_create() {
    local name=$1
    shift || true

    local zone="" version="" vpc_id="" subnet_id="" password=""
    local node_num="" node_type="" disk_type="CLOUD_SSD" disk_size=""
    local charge_type="" charge_period=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --zone) zone=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --version) version=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --vpc-id) vpc_id=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --subnet-id) subnet_id=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --password) password=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --node-num) node_num=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --node-type) node_type=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --disk-type) disk_type=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --disk-size) disk_size=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --charge-type) charge_type=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --charge-period) charge_period=$(_es_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        *)
            echo "错误：未知参数：${1}" >&2
            echo "用法：$0 es add <名称> --zone <可用区> --version <版本> ...（详见 '$0 es help'）" >&2
            return 1
            ;;
        esac
        shift
    done

    if [ -z "$name" ]; then
        echo "错误：缺少集群名称。" >&2
        echo "用法：$0 es add <名称> --zone <可用区> --version <版本> ...（详见 '$0 es help'）" >&2
        return 1
    fi

    local missing=()
    [ -z "$zone" ] && missing+=("--zone <可用区>")
    [ -z "$version" ] && missing+=("--version <5.6.4|6.4.3|6.8.2|7.5.1|7.10.1>")
    [ -z "$vpc_id" ] && missing+=("--vpc-id <VPC ID>")
    [ -z "$subnet_id" ] && missing+=("--subnet-id <子网 ID>")
    [ -z "$password" ] && missing+=("--password <访问密码>")
    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：缺少必填参数（API CreateInstance 要求，脚本不提供默认值）：" >&2
        printf '  %s\n' "${missing[@]}" >&2
        echo "用法：$0 es add <名称> [--参数...]（完整说明见 '$0 es help'）" >&2
        return 1
    fi

    local node_missing=()
    [ -z "$node_num" ] && node_missing+=("--node-num <节点数>")
    [ -z "$node_type" ] && node_missing+=("--node-type <节点规格>")
    [ -z "$disk_size" ] && node_missing+=("--disk-size <磁盘GB>")
    if [ ${#node_missing[@]} -gt 0 ] && [ ${#node_missing[@]} -lt 3 ]; then
        echo "错误：节点规格不完整，以下参数需要同时给出：" >&2
        printf '  %s\n' "${node_missing[@]}" >&2
        return 1
    fi

    case "$charge_type" in
    "" | POSTPAID_BY_HOUR) ;;
    PREPAID)
        if [ -z "$charge_period" ]; then
            echo "错误：--charge-type PREPAID 需要同时给出 --charge-period <月>。" >&2
            return 1
        fi
        ;;
    *)
        echo "错误：--charge-type 只能是 POSTPAID_BY_HOUR 或 PREPAID。" >&2
        return 1
        ;;
    esac

    local args=(--InstanceName "$name" --Zone "$zone" --EsVersion "$version"
        --VpcId "$vpc_id" --SubnetId "$subnet_id" --Password "$password" --DiskType "$disk_type")
    if [ ${#node_missing[@]} -eq 0 ]; then
        # NodeNum/NodeType/DiskSize 顶层字段已废弃，统一走 NodeInfoList
        args+=(--NodeInfoList "$(jq -nc --arg t "$node_type" --arg d "$disk_type" \
            --argjson n "$node_num" --argjson s "$disk_size" \
            '[{NodeNum: $n, NodeType: $t, DiskType: $d, DiskSize: $s}]')")
    fi
    if [ -n "$charge_type" ]; then
        args+=(--ChargeType "$charge_type")
        [ "$charge_type" = "PREPAID" ] && args+=(--ChargePeriod "$charge_period" --TimeUnit m)
    fi

    echo "创建 ES 集群：${name}（${version}，可用区 ${zone}，VPC ${vpc_id} / 子网 ${subnet_id}）"
    call_api_logged "es" "add" "错误：创建 ES 集群失败。" -- es CreateInstance "${args[@]}"
}

es_update() {
    local instance_id=$1
    local new_name=$2
    local id

    id=$(_es_resolve_instance_id "$instance_id" "选择要重命名的 ES 集群") || return 1
    if [ -z "$new_name" ]; then
        read -r -p "请输入新的集群名称: " new_name
    fi
    if [ -z "$new_name" ]; then
        echo "错误：新名称不能为空。" >&2
        return 1
    fi

    echo "修改 ES 集群名称 ${id} -> ${new_name}"
    call_api_logged "es" "set" "错误：修改集群名称失败。" -- \
        es UpdateInstance --InstanceId "$id" --InstanceName "$new_name"
}

es_delete() {
    local instance_id=$1
    local id info name status

    id=$(_es_resolve_instance_id "$instance_id" "选择要删除的 ES 集群") || return 1
    info=$(_es_instance_detail "$id") || return 1
    name=$(jq -r '.InstanceName // "-"' <<<"$info")
    status=$(jq -r '.Status // "-"' <<<"$info")

    confirm_action "删除 ES 集群 ${id}（${name}，状态 ${status}），集群数据不可恢复" || return 1

    echo "删除 ES 集群：${id}"
    call_api_del_logged "es" "$id" "ES集群(${name})" "错误：删除集群 ${id} 失败。" -- \
        es DeleteInstance --InstanceId "$id"
}
