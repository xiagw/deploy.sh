#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# 云数据库 MongoDB（副本集 / 分片集群）

MONGODB_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_mongodb_help() {
    echo "MongoDB (云数据库 MongoDB) 操作："
    echo "  get [format]                 - 列出实例（json/tsv/human）"
    echo "  get-detail [<实例ID>] [format] - 查看实例详情（实例ID可选，fzf 选择）"
    echo "  add <名称> --参数...         - 创建包年包月实例（必填参数缺失会逐项报错）"
    echo "  set [<实例ID>] [<新名称>]    - 重命名实例"
    echo "  del [<实例ID>]               - 销毁实例（需二次确认）"
    echo
    echo "add 必填参数（无默认值）："
    echo "  --zone <可用区>                - 如 ap-guangzhou-3"
    echo "  --version <Mongo版本>          - MONGO_44_WT/MONGO_50_WT/MONGO_60_WT/MONGO_70_WT/MONGO_80_WT"
    echo "  --memory <GB>                  - 每节点内存，单位 GB"
    echo "  --volume <GB>                  - 每节点磁盘，单位 GB"
    echo "  --node-num <节点数>            - 每个副本集/分片的节点数（范围见 DescribeSpecInfo）"
    echo "  --replicate-set-num <数量>     - 副本集数量（副本集只能为 1）或分片数量"
    echo "  --machine-code <规格类型>      - GE.LD.T2（本地盘通用II）/ EX.LD.T2（本地盘独享II）/ GE.CD.T1（云盘通用I）"
    echo "  --cluster-type <REPLSET|SHARD> - 架构类型：REPLSET 副本集 / SHARD 分片集群"
    echo "  --period <月>                  - 购买时长：1-12、24、36"
    echo
    echo "add 可选参数："
    echo "  --vpc-id <VPC ID>  --subnet-id <子网 ID>  --password <密码>  --goods-num <购买数量，默认 1>"
    echo "  分片集群（--cluster-type SHARD）另需 --mongos-cpu / --mongos-memory / --mongos-node-num"
    echo
    echo "示例："
    echo "  $0 mongodb get"
    echo "  $0 mongodb get json | jq '.InstanceDetails[].InstanceId'"
    echo "  $0 mongodb get-detail cmgo-xxxxxxxx"
    echo "  $0 mongodb add my-mongo --zone ap-guangzhou-3 --version MONGO_70_WT \\"
    echo "      --memory 4 --volume 100 --node-num 3 --replicate-set-num 1 \\"
    echo "      --machine-code GE.CD.T1 --cluster-type REPLSET --period 1"
    echo "  $0 mongodb set cmgo-xxxxxxxx new-name"
    echo "  $0 mongodb del cmgo-xxxxxxxx"
    echo
    echo "注意：创建耗时 5-10 分钟；无参数时通过 fzf 交互选择实例。"
}

handle_mongodb_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) mongodb_list "$@" ;;
    get-detail) mongodb_describe "$@" ;;
    add) mongodb_create "$@" ;;
    set) mongodb_update "$@" ;;
    del) mongodb_delete "$@" ;;
    help | -h | --help) show_mongodb_help ;;
    *)
        echo "错误：未知的 MongoDB 操作：${operation}" >&2
        show_mongodb_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量实例（DescribeDBInstances 单页上限 100，翻页参数 Offset/Limit）
# 契约: stdout 为 {"InstanceDetails":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
mongodb_describe_all() {
    local offset=0 page total merged='{"InstanceDetails":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api mongodb DescribeDBInstances \
            --Offset "$offset" --Limit "$MONGODB_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "$page" \
            '.InstanceDetails += $page.InstanceDetails | .TotalCount = $page.TotalCount' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + MONGODB_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 实例行 jq 过滤器（9 列 TSV）
_mongodb_list_jq() {
    cat <<'JQ'
def ts: if . == null then "-" elif type == "number" then (if . == 0 then "-" else (todate[0:10]) end) elif type == "string" then (if (test("^0001") or . == "") then "-" else .[0:10] end) else "-" end;
.InstanceDetails[]? |
[
    .InstanceId,
    (.InstanceName // "-"),
    (if .Status == 2 then "RUNNING" elif .Status == 1 then "PROCESSING" elif .Status == 0 then "INIT" elif (.Status == -2 or .Status == -3) then "ISOLATED" else ((.Status // "-") | tostring) end),
    ((.MongoVersion // "-") | sub("^MONGO_"; "") | sub("_WT$"; "") | (if length == 2 then (.[0:1] + "." + .[1:]) else . end)),
    ((.CpuNum // "-") | tostring),
    ((.Memory // "-") | tostring),
    (if (.Vip // "") == "" then "-" else "\(.Vip):\(.Vport)" end),
    (.DeadLine | ts),
    (if .PayMode == 1 then "PREPAID" elif .PayMode == 0 then "POSTPAID" else "-" end)
]
JQ
}

_MONGODB_LIST_HEADER="实例ID\t名称\t状态\t版本\tCPU\t内存(MB)\t内网地址\t到期时间\t计费"
_MONGODB_LIST_HUMAN_HEADER="实例ID                 名称                状态          版本     CPU    内存(MB)   内网地址                到期时间     计费"
_MONGODB_LIST_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-21s  %-18s  %-12s  %-7s  %-5s  %-9s  %-22s  %-11s  %s\n", $1, substr($2,1,16), $3, $4, $5, $6, $7, $8, $9}'

# 解析实例 ID（已给出则直通，否则 fzf 选择），stdout 只有实例 ID
# 用法: id=$(_mongodb_resolve_instance_id <当前值> <提示语>) || return 1
_mongodb_resolve_instance_id() {
    local current=$1 prompt=$2 all candidates
    if ! all=$(mongodb_describe_all); then
        echo "错误：无法获取 MongoDB 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(echo "$all" | jq -r '.InstanceDetails[] |
        "\(.InstanceId) (\(.InstanceName // "无名称")) [\(if .Status == 2 then "运行中" else (.Status | tostring) end)]"')
    resolve_from_candidates "$current" "$prompt" "错误：当前地域没有 MongoDB 实例。" "$candidates"
}

# 单个实例完整信息（describe 无独立 API，用 DescribeDBInstances --InstanceIds 取）
# 用法: info=$(_mongodb_instance_detail <实例ID>) || return 1
_mongodb_instance_detail() {
    local id=$1 result
    if ! result=$(call_tencent_api mongodb DescribeDBInstances \
        --InstanceIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取实例 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '.TotalCount // 0' <<<"$result")" = "0" ]; then
        echo "错误：实例 ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.InstanceDetails[0]' <<<"$result"
}

# ---------- 实例 ----------

mongodb_list() {
    local format=${1:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if ! result=$(mongodb_describe_all); then
        echo "错误：无法获取 MongoDB 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "mongodb" "get" \
        "$_MONGODB_LIST_HEADER" \
        "$(_mongodb_list_jq) | @tsv" \
        "$_MONGODB_LIST_AKW" \
        "没有找到 MongoDB 实例。" \
        "列出 MongoDB 实例（地域 ${region:-未知}，共 $(jq -r '.TotalCount // 0' <<<"$result") 个）：" \
        "$_MONGODB_LIST_HUMAN_HEADER"
}

mongodb_describe() {
    local instance_id=$1
    local format=${2:-human}
    local id info

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_mongodb_resolve_instance_id "$instance_id" "选择要查看的 MongoDB 实例") || return 1
    info=$(_mongodb_instance_detail "$id") || return 1

    case "$format" in
    json) echo "$info" | jq '.' ;;
    tsv)
        echo -e "$_MONGODB_LIST_HEADER"
        echo "{\"InstanceDetails\":[$info]}" | jq -r "$(_mongodb_list_jq) | @tsv"
        ;;
    human)
        jq -r '
            "实例ID     : \(.InstanceId)",
            "名称       : \(.InstanceName // "-")",
            "状态       : \(if .Status == 2 then "RUNNING" elif .Status == 1 then "PROCESSING" elif .Status == 0 then "INIT" elif (.Status == -2 or .Status == -3) then "ISOLATED" else ((.Status // "-") | tostring) end)",
            "架构       : \(if .ClusterType == 0 then "REPLSET" elif .ClusterType == 1 then "SHARD" else (.ClusterType // "-") end)",
            "版本       : \((.MongoVersion // "-") | sub("^MONGO_"; "") | sub("_WT$"; ""))",
            "规格       : \((.CpuNum // "-")) 核 / \((.Memory // "-")) MB 内存 / \((.Volume // "-")) MB 磁盘",
            "已用磁盘   : \((.UsedVolume // "-")) MB",
            "内网地址   : \(if (.Vip // "") == "" then "-" else "\(.Vip):\(.Vport)" end)",
            "VPC/子网   : \((.VpcId // "-")) / \((.SubnetId // "-"))",
            "可用区     : \((.Zone // "-")) / \((.ZoneList // []) | join(", ") | if . == "" then "-" else . end)",
            "机器类型   : \((.MachineType // "-"))",
            "节点数     : 从 \((.SecondaryNum // "-")) / 分片 \((.ReplicationSetNum // "-"))",
            "计费方式   : \(if .PayMode == 1 then "PREPAID" elif .PayMode == 0 then "POSTPAID" else "-" end)",
            "创建时间   : \((.CreateTime // "-") | tostring)",
            "到期时间   : \((.DeadLine // "-") | tostring)"
        ' <<<"$info"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "mongodb" "describe" "$info" "$format"
}

# 读取一个 flag 的值（缺失或下一项以 - 开头则报错）
# 用法: _mongodb_flag_value <参数名> <参数个数> <后续参数...>
_mongodb_flag_value() {
    local name=$1 count=$2 value=$3
    if [ "$count" -lt 2 ] || [ -z "$value" ] || [[ "$value" == -* ]]; then
        echo "错误：${name} 需要一个值。" >&2
        return 1
    fi
    echo "$value"
}

mongodb_create() {
    local name=$1
    shift || true

    local zone="" version="" memory="" volume="" node_num="" replicate_set_num=""
    local machine_code="" cluster_type="" period="" goods_num=1
    local vpc_id="" subnet_id="" password=""
    local mongos_cpu="" mongos_memory="" mongos_node_num=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --zone) zone=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --version) version=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --memory) memory=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --volume) volume=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --node-num) node_num=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --replicate-set-num) replicate_set_num=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --machine-code) machine_code=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --cluster-type) cluster_type=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --period) period=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --goods-num) goods_num=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --vpc-id) vpc_id=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --subnet-id) subnet_id=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --password) password=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --mongos-cpu) mongos_cpu=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --mongos-memory) mongos_memory=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --mongos-node-num) mongos_node_num=$(_mongodb_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        *)
            echo "错误：未知参数：${1}" >&2
            echo "用法：$0 mongodb add <名称> --zone <可用区> --version <版本> ...（详见 '$0 mongodb help'）" >&2
            return 1
            ;;
        esac
        shift
    done

    if [ -z "$name" ]; then
        echo "错误：缺少实例名称。" >&2
        echo "用法：$0 mongodb add <名称> --zone <可用区> --version <Mongo版本> ...（详见 '$0 mongodb help'）" >&2
        return 1
    fi

    local missing=()
    [ -z "$zone" ] && missing+=("--zone <可用区>")
    [ -z "$version" ] && missing+=("--version <Mongo版本>")
    [ -z "$memory" ] && missing+=("--memory <每节点内存GB>")
    [ -z "$volume" ] && missing+=("--volume <每节点磁盘GB>")
    [ -z "$node_num" ] && missing+=("--node-num <每副本集节点数>")
    [ -z "$replicate_set_num" ] && missing+=("--replicate-set-num <副本集数|分片数>")
    [ -z "$machine_code" ] && missing+=("--machine-code <GE.LD.T2|EX.LD.T2|GE.CD.T1>")
    [ -z "$cluster_type" ] && missing+=("--cluster-type <REPLSET|SHARD>")
    [ -z "$period" ] && missing+=("--period <购买月数>")
    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：缺少必填参数（API CreateDBInstance 要求，脚本不提供默认值）：" >&2
        printf '  %s\n' "${missing[@]}" >&2
        echo "用法：$0 mongodb add <名称> [--参数...]（完整说明见 '$0 mongodb help'）" >&2
        return 1
    fi

    case "$cluster_type" in
    REPLSET | SHARD) ;;
    *)
        echo "错误：--cluster-type 只能是 REPLSET 或 SHARD。" >&2
        return 1
        ;;
    esac

    local num
    for num in "$memory" "$volume" "$node_num" "$replicate_set_num" "$period" "$goods_num"; do
        if ! [[ "$num" =~ ^[0-9]+$ ]]; then
            echo "错误：内存/磁盘/节点数/数量/时长必须是正整数：${num}" >&2
            return 1
        fi
    done

    if [ "$cluster_type" = "SHARD" ]; then
        local mongos_missing=()
        [ -z "$mongos_cpu" ] && mongos_missing+=("--mongos-cpu <Mongos CPU 核数>")
        [ -z "$mongos_memory" ] && mongos_missing+=("--mongos-memory <Mongos 内存GB>")
        [ -z "$mongos_node_num" ] && mongos_missing+=("--mongos-node-num <Mongos 节点数>")
        if [ ${#mongos_missing[@]} -gt 0 ]; then
            echo "错误：分片集群（--cluster-type SHARD）还缺以下必填参数：" >&2
            printf '  %s\n' "${mongos_missing[@]}" >&2
            return 1
        fi
    fi

    local args=(--InstanceName "$name" --Zone "$zone" --MongoVersion "$version"
        --Memory "$memory" --Volume "$volume" --NodeNum "$node_num"
        --ReplicateSetNum "$replicate_set_num" --MachineCode "$machine_code"
        --ClusterType "$cluster_type" --Period "$period" --GoodsNum "$goods_num")
    [ -n "$vpc_id" ] && args+=(--VpcId "$vpc_id")
    [ -n "$subnet_id" ] && args+=(--SubnetId "$subnet_id")
    [ -n "$password" ] && args+=(--Password "$password")
    if [ "$cluster_type" = "SHARD" ]; then
        args+=(--MongosCpu "$mongos_cpu" --MongosMemory "$mongos_memory" --MongosNodeNum "$mongos_node_num")
    fi

    echo "创建 MongoDB 实例：${name}（${cluster_type}，${version}，${memory}GB 内存 / ${volume}GB 磁盘，${period} 个月）"
    call_api_logged "mongodb" "add" "错误：创建 MongoDB 实例失败。" -- \
        mongodb CreateDBInstance "${args[@]}"
}

mongodb_update() {
    local instance_id=$1
    local new_name=$2
    local id

    id=$(_mongodb_resolve_instance_id "$instance_id" "选择要重命名的 MongoDB 实例") || return 1

    if [ -z "$new_name" ]; then
        read -r -p "请输入新的实例名称: " new_name
    fi
    if [ -z "$new_name" ]; then
        echo "错误：新名称不能为空。" >&2
        return 1
    fi

    echo "重命名 MongoDB 实例 ${id} -> ${new_name}"
    call_api_logged "mongodb" "set" "错误：重命名实例失败。" -- \
        mongodb RenameInstance --InstanceId "$id" --NewName "$new_name"
}

mongodb_delete() {
    local instance_id=$1
    local id info name status

    id=$(_mongodb_resolve_instance_id "$instance_id" "选择要销毁的 MongoDB 实例") || return 1
    info=$(_mongodb_instance_detail "$id") || return 1
    name=$(jq -r '.InstanceName // "-"' <<<"$info")
    status=$(jq -r '.Status // "-"' <<<"$info")

    confirm_action "销毁 MongoDB 实例 ${id}（${name}，状态 ${status}），实例与数据不可恢复" || return 1

    echo "销毁 MongoDB 实例：${id}"
    call_api_del_logged "mongodb" "$id" "MongoDB实例(${name})" "错误：销毁实例 ${id} 失败。" -- \
        mongodb TerminateDBInstances --InstanceId "$id"
}
