#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# Redis（云数据库 Redis）实例

REDIS_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_redis_help() {
    echo "Redis (云数据库 Redis) 操作："
    echo "  get [format]                            - 列出当前地域 Redis 实例（json/tsv/human）"
    echo "  get-detail [<实例ID>] [format]            - 查看实例详情（实例ID可选，fzf 选择）"
    echo "  add <名称> <规格GB> --type <TypeId> --period <月> --billing <0|1> --goods-num <数量>"
    echo "      [--zone <可用区ID>] [--vpc <vpc-id> --subnet <subnet-id>] [--password <密码>]"
    echo "                                          - 创建实例（缺任一必填项即报错，不填默认值）"
    echo "  set [<实例ID>] [<新名称>]                - 重命名实例"
    echo "  del [<实例ID>]                          - 销毁实例（按量走 DestroyPostpaid，包年包月走 DestroyPrepaid）"
    echo
    echo "示例："
    echo "  $0 redis get"
    echo "  $0 redis get json | jq '.InstanceSet[].InstanceId'"
    echo "  $0 redis get-detail crs-xxxxxxxx"
    echo "  $0 redis add myredis 1 --type 17 --period 1 --billing 1 --goods-num 1"
    echo "  $0 redis set crs-xxxxxxxx new-name"
    echo "  $0 redis del crs-xxxxxxxx"
    echo
    echo "TypeId（tccli redis DescribeInstances 的 Type 字段）：2/5=Redis2.8，6/7=4.0，8/9=5.0，15/16=6.2，17/18=7.0，19/20=Valkey8.0，21/22=Valkey9.0。"
}

handle_redis_commands() {
    local operation=${1:-get}
    shift

    case "${operation}" in
    get) redis_list "$@" ;;
    get-detail) redis_describe "$@" ;;
    add) redis_add "$@" ;;
    set) redis_set "$@" ;;
    del) redis_del "$@" ;;
    help | -h | --help) show_redis_help ;;
    *)
        echo "错误：未知的 Redis 操作：${operation}" >&2
        show_redis_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量实例（DescribeInstances 单页上限 1000，这里按 100 取）
# 契约: stdout 为 {"InstanceSet":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
redis_describe_all_instances() {
    local offset=0 merged='{"InstanceSet":[],"TotalCount":0}' page total

    while :; do
        if ! page=$(call_tencent_api redis DescribeInstances --Offset "${offset}" --Limit "${REDIS_PAGE_SIZE}" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "${page}" \
            '.InstanceSet += $page.InstanceSet | .TotalCount = $page.TotalCount' <<<"${merged}")
        total=$(jq -r '.TotalCount // 0' <<<"${merged}")
        offset=$((offset + REDIS_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done

    echo "${merged}"
}

# 解析实例 ID（已给出则直通，否则 fzf 选择），stdout 只有实例 ID
_redis_resolve_instance_id() {
    local current=$1 prompt=$2 all candidates
    if ! all=$(redis_describe_all_instances); then
        echo "错误：无法获取 Redis 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(jq -r '.InstanceSet[] | "\(.InstanceId) (\(.InstanceName // "无名称")) [\(.Status)]"' <<<"${all}")
    resolve_from_candidates "${current}" "${prompt}" "错误：当前地域没有 Redis 实例。" "${candidates}"
}

# 查单个实例 JSON（DescribeInstances 没有 Detail 接口，用 InstanceIds 过滤）
# 用法: info=$(_redis_instance_info <实例ID>) || return 1
_redis_instance_info() {
    local id=$1 result
    if ! result=$(call_tencent_api redis DescribeInstances \
        --InstanceIds "$(jq -nc --arg i "${id}" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取实例 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '.TotalCount // 0' <<<"${result}")" = "0" ]; then
        echo "错误：实例 ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.InstanceSet[0]' <<<"${result}"
}

_REDIS_LIST_HEADER="实例ID\t名称\t状态\t版本\t内存\t内网地址\t到期时间\t计费"
_REDIS_LIST_HUMAN_HEADER="实例ID                 名称              状态    版本          内存    内网地址                   到期时间      计费"
_REDIS_LIST_JQ='def ver:
    if . == 2 then "2.8" elif . == 3 then "CKV3.2" elif . == 4 then "CKV3.2"
    elif . == 5 then "2.8" elif . == 6 then "4.0" elif . == 7 then "4.0"
    elif . == 8 then "5.0" elif . == 9 then "5.0" elif . == 15 then "6.2"
    elif . == 16 then "6.2" elif . == 17 then "7.0" elif . == 18 then "7.0"
    elif . == 19 then "Valkey8.0" elif . == 20 then "Valkey8.0"
    elif . == 21 then "Valkey9.0" elif . == 22 then "Valkey9.0"
    elif . == 200 then "Memcached1.6" else "-" end;
.InstanceSet[] | [
    .InstanceId,
    (.InstanceName // "-"),
    (.Status | tostring),
    (.Type | ver),
    (((.Size // 0) / 1024 | floor | tostring) + "GB"),
    ("\(.WanIp // "-"):\(.Port // 0)"),
    (if ((.DeadlineTime // "") | test("^0001")) or ((.DeadlineTime // "") == "") then "-" else .DeadlineTime[0:10] end),
    (if .BillingMode == 0 then "按量计费" elif .BillingMode == 1 then "包年包月" else "-" end)
] | @tsv'
_REDIS_LIST_AWK='BEGIN {FS="\t"} NF == 0 {next} {
    status = $3;
    if (status == "0") status = "待初始化";
    else if (status == "1") status = "流程中";
    else if (status == "2") status = "运行中";
    else if (status == "-2") status = "已隔离";
    else if (status == "-3") status = "待删除";
    printf "%-21s  %-16s  %-6s  %-12s  %-6s  %-24s  %-12s  %s\n", $1, substr($2, 1, 14), status, $4, $5, $6, $7, $8
}'

# ---------- 实例 ----------

redis_list() {
    local format=${1:-human} result

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(redis_describe_all_instances); then
        echo "错误：无法获取 Redis 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "redis" "get" \
        "${_REDIS_LIST_HEADER}" "${_REDIS_LIST_JQ}" "${_REDIS_LIST_AWK}" \
        "没有找到 Redis 实例。" "列出 Redis 实例（地域 ${region:-未知}）：" "${_REDIS_LIST_HUMAN_HEADER}"
}

redis_describe() {
    local instance_id=$1
    local format=${2:-human}
    local id info

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_redis_resolve_instance_id "${instance_id}" "选择要查看的 Redis 实例") || return 1
    info=$(_redis_instance_info "${id}") || return 1

    case "${format}" in
    json) jq '.' <<<"${info}" ;;
    tsv)
        echo -e "${_REDIS_LIST_HEADER}"
        jq -r "${_REDIS_LIST_JQ}" <<<"{\"InstanceSet\":[${info}]}"
        ;;
    human)
        jq -r '
            "实例ID     : \(.InstanceId)",
            "名称       : \(.InstanceName // "-")",
            "状态       : \(.Status) \(.InstanceTitle // "")",
            "架构       : \(.ProductType // "-")（Type \(.Type)）",
            "引擎       : \(.Engine // "-") \(.CurrentRedisVersion // "")",
            "内存       : \((.Size // 0) / 1024 | floor) GB",
            "内网地址   : \(.WanIp // "-"):\(.Port // 0)",
            "VPC/子网   : \(.UniqVpcId // "-") / \(.UniqSubnetId // "-")",
            "计费方式   : \(if .BillingMode == 0 then "按量计费" elif .BillingMode == 1 then "包年包月" else "-" end)",
            "到期时间   : \(if (.DeadlineTime // "") | test("^0001") then "-" else (.DeadlineTime // "-") end)",
            "创建时间   : \(.Createtime // "-")",
            "免密访问   : \(if .NoAuth then "是" else "否" end)",
            "销毁保护   : \(if .DeleteProtectionSwitch == 1 then "开启" else "关闭" end)"
        ' <<<"${info}"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "redis" "get-detail" "${info}" "${format}"
}

redis_add() {
    local name=$1
    local size_gb=$2
    shift $(($# < 2 ? $# : 2))

    local type_id="" period="" billing="" goods_num=""
    local zone="" vpc="" subnet="" password=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --type) type_id=$2; shift ;;
        --period) period=$2; shift ;;
        --billing) billing=$2; shift ;;
        --goods-num) goods_num=$2; shift ;;
        --zone) zone=$2; shift ;;
        --vpc) vpc=$2; shift ;;
        --subnet) subnet=$2; shift ;;
        --password) password=$2; shift ;;
        *)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        esac
        shift
    done

    # 必填项以 `tccli redis CreateInstances help --detail` 为准：TypeId/MemSize/GoodsNum/Period/BillingMode，
    # 其中 MemSize 由位置参数 <规格GB> 换算
    local -a missing=()
    [ -z "${name}" ] && missing+=("<名称>")
    [ -z "${size_gb}" ] && missing+=("<规格GB>")
    [ -z "${type_id}" ] && missing+=("--type")
    [ -z "${period}" ] && missing+=("--period")
    [ -z "${billing}" ] && missing+=("--billing")
    [ -z "${goods_num}" ] && missing+=("--goods-num")

    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：创建 Redis 实例缺少必填参数：${missing[*]}" >&2
        echo "用法：$0 redis add <名称> <规格GB> --type <TypeId> --period <月> --billing <0|1> --goods-num <数量>" >&2
        echo "      [--zone <可用区ID>] [--vpc <vpc-id> --subnet <subnet-id>] [--password <密码>]" >&2
        echo "TypeId 见 $0 redis help" >&2
        return 1
    fi
    if [ -n "${vpc}" ] && [ -z "${subnet}" ]; then
        echo "错误：指定 --vpc 时必须同时指定 --subnet。" >&2
        return 1
    fi

    local mem_size
    mem_size=$((size_gb * 1024))
    local -a api_args=(
        --TypeId "${type_id}"
        --MemSize "${mem_size}"
        --Period "${period}"
        --BillingMode "${billing}"
        --InstanceName "${name}"
    )
    [ -n "${goods_num}" ] && api_args+=(--GoodsNum "${goods_num}")
    [ -n "${zone}" ] && api_args+=(--ZoneId "${zone}")
    [ -n "${vpc}" ] && api_args+=(--VpcId "${vpc}" --SubnetId "${subnet}")
    [ -n "${password}" ] && api_args+=(--Password "${password}")

    echo "创建 Redis 实例：${name}（Type ${type_id}，${size_gb}GB，计费 ${billing}，${period} 个月）"
    call_api_logged "redis" "add" "错误：创建 Redis 实例失败。" -- redis CreateInstances "${api_args[@]}"
}

redis_set() {
    local instance_id=$1
    local new_name=$2
    local id

    id=$(_redis_resolve_instance_id "${instance_id}" "选择要重命名的 Redis 实例") || return 1

    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的实例名称: " new_name
    fi
    if [ -z "${new_name}" ]; then
        echo "错误：新名称不能为空。" >&2
        return 1
    fi

    echo "重命名 Redis 实例 ${id} -> ${new_name}"
    call_api_logged "redis" "set" "错误：重命名实例 ${id} 失败。" -- \
        redis ModifyInstance --Operation rename \
        --InstanceIds "$(jq -nc --arg i "${id}" '[$i]')" \
        --InstanceNames "$(jq -nc --arg n "${new_name}" '[$n]')"
}

redis_del() {
    local instance_id=$1
    local id info name billing action desc

    id=$(_redis_resolve_instance_id "${instance_id}" "选择要销毁的 Redis 实例") || return 1
    info=$(_redis_instance_info "${id}") || return 1
    name=$(jq -r '.InstanceName // "-"' <<<"${info}")
    billing=$(jq -r '.BillingMode // -1' <<<"${info}")

    # Redis 没有 DeleteInstances：按量计费用 DestroyPostpaidInstance，包年包月用 DestroyPrepaidInstance（退费）
    case "${billing}" in
    0)
        action="DestroyPostpaidInstance"
        desc="按量计费实例销毁"
        ;;
    1)
        action="DestroyPrepaidInstance"
        desc="包年包月实例退还（退费）"
        ;;
    *)
        echo "错误：无法识别实例 ${id} 的计费模式（BillingMode=${billing}），已中止。" >&2
        return 1
        ;;
    esac

    confirm_action "${desc} ${id}（${name}），实例与数据一并销毁且不可恢复" || return 1

    echo "销毁 Redis 实例：${id}（${desc}）"
    call_api_del_logged "redis" "${id}" "Redis实例(${name})" "错误：销毁实例 ${id} 失败。" -- \
        redis "${action}" --InstanceId "${id}"
}
