#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# CynosDB（TDSQL-C MySQL）集群

CYNOSDB_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_cynosdb_help() {
    echo "CynosDB (TDSQL-C MySQL) 操作："
    echo "  get [format]                            - 列出当前地域 TDSQL-C 集群（json/tsv/human）"
    echo "  get-detail [<集群ID>] [format]            - 查看集群详情（集群ID可选，fzf 选择）"
    echo "  add <名称> --zone <可用区> --vpc <vpc-id> --subnet <subnet-id>"
    echo "      --version <版本> --cpu <核> --memory <GB> [--db-type MYSQL] [--port <端口>]"
    echo "                                          - 创建 TDSQL-C MySQL 集群（缺任一必填项即报错，不填默认值）"
    echo "  set [<集群ID>] [<新名称>]                - 重命名集群"
    echo "  del [<集群ID>]                          - 销毁集群（不可恢复）"
    echo
    echo "示例："
    echo "  $0 cynosdb get"
    echo "  $0 cynosdb get json | jq '.ClusterSet[].ClusterId'"
    echo "  $0 cynosdb get-detail cynosdbmysql-xxxxxxxx"
    echo "  $0 cynosdb add mycluster --zone ap-guangzhou-3 --vpc vpc-xxxx --subnet subnet-xxxx --version 8.0 --cpu 1 --memory 2"
    echo "  $0 cynosdb set cynosdbmysql-xxxxxxxx new-name"
    echo "  $0 cynosdb del cynosdbmysql-xxxxxxxx"
    echo
    echo "注意：无参数时通过 fzf 选择；可用区/规格：tccli cynosdb DescribeZones / DescribeInstanceSpecs。"
}

handle_cynosdb_commands() {
    local operation=${1:-get}
    shift

    case "${operation}" in
    get) cynosdb_list "$@" ;;
    get-detail) cynosdb_describe "$@" ;;
    add) cynosdb_add "$@" ;;
    set) cynosdb_set "$@" ;;
    del) cynosdb_del "$@" ;;
    help | -h | --help) show_cynosdb_help ;;
    *)
        echo "错误：未知的 CynosDB 操作：${operation}" >&2
        show_cynosdb_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量集群（DescribeClusters 单页上限 100）
# 契约: stdout 为 {"ClusterSet":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
cynosdb_describe_all_clusters() {
    local offset=0 merged='{"ClusterSet":[],"TotalCount":0}' page total

    while :; do
        if ! page=$(call_tencent_api cynosdb DescribeClusters --Offset "${offset}" --Limit "${CYNOSDB_PAGE_SIZE}" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "${page}" \
            '.ClusterSet += $page.ClusterSet | .TotalCount = $page.TotalCount' <<<"${merged}")
        total=$(jq -r '.TotalCount // 0' <<<"${merged}")
        offset=$((offset + CYNOSDB_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done

    echo "${merged}"
}

# 解析集群 ID（已给出则直通，否则 fzf 选择），stdout 只有集群 ID
_cynosdb_resolve_cluster_id() {
    local current=$1 prompt=$2 all candidates
    if ! all=$(cynosdb_describe_all_clusters); then
        echo "错误：无法获取 TDSQL-C 集群列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(jq -r '.ClusterSet[] | "\(.ClusterId) (\(.ClusterName // "无名称")) [\(.Status)]"' <<<"${all}")
    resolve_from_candidates "${current}" "${prompt}" "错误：当前地域没有 TDSQL-C 集群。" "${candidates}"
}

_CYNOSDB_LIST_HEADER="集群ID\t名称\t状态\t版本\t内网地址\t到期时间\t计费"
_CYNOSDB_LIST_HUMAN_HEADER="集群ID                         名称              状态    版本    内网地址                   到期时间      计费"
_CYNOSDB_LIST_JQ='.ClusterSet[] | [
    .ClusterId,
    (.ClusterName // "-"),
    (.Status // "-"),
    ("\(.DbType // "-") \(.DbVersion // "-")"),
    ("\(.Vip // "-"):\(.Vport // 0)"),
    (if ((.PeriodEndTime // "") | test("^0001")) or ((.PeriodEndTime // "") == "") then "-" else .PeriodEndTime[0:10] end),
    (if .PayMode == 0 then "按量计费" elif .PayMode == 1 then "包年包月" else "-" end)
] | @tsv'
_CYNOSDB_LIST_AWK='BEGIN {FS="\t"} NF == 0 {next} {
    status = $3;
    if (status == "creating") status = "创建中";
    else if (status == "running") status = "运行中";
    else if (status == "isolated") status = "已隔离";
    else if (status == "deleting") status = "删除中";
    printf "%-30s  %-16s  %-6s  %-10s  %-24s  %-12s  %s\n", $1, substr($2, 1, 14), status, $4, $5, $6, $7
}'

# ---------- 集群 ----------

cynosdb_list() {
    local format=${1:-human} result

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(cynosdb_describe_all_clusters); then
        echo "错误：无法获取 TDSQL-C 集群列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "cynosdb" "get" \
        "${_CYNOSDB_LIST_HEADER}" "${_CYNOSDB_LIST_JQ}" "${_CYNOSDB_LIST_AWK}" \
        "没有找到 TDSQL-C 集群。" "列出 TDSQL-C 集群（地域 ${region:-未知}）：" "${_CYNOSDB_LIST_HUMAN_HEADER}"
}

cynosdb_describe() {
    local cluster_id=$1
    local format=${2:-human}
    local id result info

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_cynosdb_resolve_cluster_id "${cluster_id}" "选择要查看的 TDSQL-C 集群") || return 1
    if ! result=$(call_tencent_api cynosdb DescribeClusterDetail --ClusterId "${id}" 2>/dev/null); then
        echo "错误：无法获取集群 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    info=$(jq -c '.Detail // empty' <<<"${result}")
    if [ -z "${info}" ]; then
        echo "错误：集群 ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi

    case "${format}" in
    json) jq '.' <<<"${info}" ;;
    tsv)
        echo -e "${_CYNOSDB_LIST_HEADER}"
        jq -r '[
                .ClusterId,
                (.ClusterName // "-"),
                (.Status // "-"),
                ("\(.DbType // "-") \(.DbVersion // "-")"),
                ("\(.Vip // "-"):\(.Vport // 0)"),
                (if ((.PeriodEndTime // "") | test("^0001")) or ((.PeriodEndTime // "") == "") then "-" else .PeriodEndTime[0:10] end),
                (if .PayMode == 0 then "按量计费" elif .PayMode == 1 then "包年包月" else "-" end)
            ] | @tsv' <<<"${info}"
        ;;
    human)
        jq -r '
            "集群ID     : \(.ClusterId)",
            "名称       : \(.ClusterName // "-")",
            "状态       : \(.Status // "-") \(.StatusDesc // "")",
            "引擎/版本  : \(.DbType // "-") \(.DbVersion // "-")（\(.DbMode // "-")）",
            "内网地址   : \(.Vip // "-"):\(.Vport // 0)",
            "可用区     : \(.Zone // "-")（主） / \((.SlaveZones // []) | join(", ") | if . == "" then "-" else . end)",
            "VPC/子网   : \(.VpcId // "-") / \(.SubnetId // "-")",
            "存储       : \(.Storage // 0) GB（上限 \(.StorageLimit // 0) GB，已用 \(.UsedStorage // 0) GB）",
            "字符集     : \(.Charset // "-")",
            "计费方式   : \(if .PayMode == 0 then "按量计费" elif .PayMode == 1 then "包年包月" else "-" end)",
            "到期时间   : \(if (.PeriodEndTime // "") | test("^0001") then "-" else (.PeriodEndTime // "-") end)",
            "创建时间   : \(.CreateTime // "-")",
            "实例数     : \((.InstanceSet // []) | length)"
        ' <<<"${info}"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "cynosdb" "get-detail" "${info}" "${format}"
}

cynosdb_add() {
    local name=$1
    shift || true

    local zone="" vpc="" subnet="" version="" cpu="" memory=""
    local db_type="MYSQL" port=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --zone) zone=$2; shift ;;
        --vpc) vpc=$2; shift ;;
        --subnet) subnet=$2; shift ;;
        --version) version=$2; shift ;;
        --cpu) cpu=$2; shift ;;
        --memory) memory=$2; shift ;;
        --db-type) db_type=$2; shift ;;
        --port) port=$2; shift ;;
        *)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        esac
        shift
    done

    # 必填项以 `tccli cynosdb CreateClusters help --detail` 为准：Zone/VpcId/SubnetId/DbType/DbVersion，
    # 另加 NORMAL 模式必选的 Cpu/Memory（Memory 单位为 GB）
    local -a missing=()
    [ -z "${name}" ] && missing+=("<名称>")
    [ -z "${zone}" ] && missing+=("--zone")
    [ -z "${vpc}" ] && missing+=("--vpc")
    [ -z "${subnet}" ] && missing+=("--subnet")
    [ -z "${version}" ] && missing+=("--version")
    [ -z "${cpu}" ] && missing+=("--cpu")
    [ -z "${memory}" ] && missing+=("--memory")

    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：创建 TDSQL-C 集群缺少必填参数：${missing[*]}" >&2
        echo "用法：$0 cynosdb add <名称> --zone <可用区> --vpc <vpc-id> --subnet <subnet-id> --version <5.7|8.0> --cpu <核> --memory <GB>" >&2
        echo "      [--db-type MYSQL] [--port <端口>]" >&2
        echo "可用区：tccli cynosdb DescribeZones --Region ${region:-ap-guangzhou}；规格：tccli cynosdb DescribeInstanceSpecs" >&2
        return 1
    fi

    local -a api_args=(
        --Zone "${zone}"
        --VpcId "${vpc}"
        --SubnetId "${subnet}"
        --DbType "${db_type}"
        --DbVersion "${version}"
        --Cpu "${cpu}"
        --Memory "${memory}"
        --ClusterName "${name}"
    )
    [ -n "${port}" ] && api_args+=(--Port "${port}")

    echo "创建 TDSQL-C 集群：${name}（${zone}，${db_type} ${version}，${cpu} 核 / ${memory} GB）"
    call_api_logged "cynosdb" "add" "错误：创建 TDSQL-C 集群失败。" -- cynosdb CreateClusters "${api_args[@]}"
}

cynosdb_set() {
    local cluster_id=$1
    local new_name=$2
    local id

    id=$(_cynosdb_resolve_cluster_id "${cluster_id}" "选择要重命名的 TDSQL-C 集群") || return 1

    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的集群名称: " new_name
    fi
    if [ -z "${new_name}" ]; then
        echo "错误：新名称不能为空。" >&2
        return 1
    fi

    echo "重命名 TDSQL-C 集群 ${id} -> ${new_name}"
    call_api_logged "cynosdb" "set" "错误：重命名集群 ${id} 失败。" -- \
        cynosdb ModifyClusterName --ClusterId "${id}" --ClusterName "${new_name}"
}

cynosdb_del() {
    local cluster_id=$1
    local id result name

    id=$(_cynosdb_resolve_cluster_id "${cluster_id}" "选择要销毁的 TDSQL-C 集群") || return 1
    if ! result=$(call_tencent_api cynosdb DescribeClusterDetail --ClusterId "${id}" 2>/dev/null); then
        echo "错误：无法获取集群 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    name=$(jq -r '.Detail.ClusterName // "-"' <<<"${result}")

    confirm_action "销毁 TDSQL-C 集群 ${id}（${name}），集群与数据一并删除且不可恢复" || return 1

    echo "销毁 TDSQL-C 集群：${id}"
    call_api_del_logged "cynosdb" "${id}" "TDSQL-C集群(${name})" "错误：销毁集群 ${id} 失败。" -- \
        cynosdb OfflineCluster --ClusterId "${id}"
}
