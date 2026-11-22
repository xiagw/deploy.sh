#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# CDB（云数据库 MySQL）实例与账号

CDB_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_cdb_help() {
    echo "CDB (云数据库 MySQL) 操作："
    echo "  get [format]                            - 列出当前地域 CDB 实例（json/tsv/human）"
    echo "  get-detail [<实例ID>] [format]            - 查看实例详情（实例ID可选，fzf 选择）"
    echo "  add <名称> --zone <可用区> --memory <MB> --volume <GB> --version <版本> --period <月>"
    echo "      [--goods-num <数量>] [--vpc <vpc-id> --subnet <subnet-id>] [--password <密码>]"
    echo "                                          - 创建包年包月实例（缺任一必填项即报错，不填默认值）"
    echo "  set [<实例ID>] [<新名称>]                - 重命名实例"
    echo "  del [<实例ID>]                          - 隔离实例（隔离后不可访问，可在控制台回收站开机）"
    echo "  get-acc [<实例ID>] [format]             - 列出实例账号"
    echo "  del-acc [<实例ID>] [<账号@主机>]         - 删除实例账号"
    echo
    echo "示例："
    echo "  $0 cdb get"
    echo "  $0 cdb get json | jq '.Items[].InstanceId'"
    echo "  $0 cdb get-detail cdb-xxxxxxxx"
    echo "  $0 cdb add mydb --zone ap-guangzhou-3 --memory 1000 --volume 50 --version 8.0 --period 1"
    echo "  $0 cdb set cdb-xxxxxxxx new-name"
    echo "  $0 cdb del cdb-xxxxxxxx"
    echo "  $0 cdb get-acc cdb-xxxxxxxx"
    echo "  $0 cdb del-acc cdb-xxxxxxxx root@%"
    echo
    echo "注意：CDB 无 DeleteDBInstance 接口，删除即 IsolateDBInstance（隔离）；无参数时通过 fzf 选择。"
}

handle_cdb_commands() {
    local operation=${1:-get}
    shift

    case "${operation}" in
    get) cdb_list "$@" ;;
    get-detail) cdb_describe "$@" ;;
    add) cdb_add "$@" ;;
    set) cdb_set "$@" ;;
    del) cdb_del "$@" ;;
    get-acc) cdb_account_list "$@" ;;
    del-acc) cdb_account_delete "$@" ;;
    help | -h | --help) show_cdb_help ;;
    *)
        echo "错误：未知的 CDB 操作：${operation}" >&2
        show_cdb_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量实例（DescribeDBInstances 用 Offset/Limit + TotalCount）
# 契约: stdout 为 {"Items":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
cdb_describe_all_instances() {
    local offset=0 merged='{"Items":[],"TotalCount":0}' page total

    while :; do
        if ! page=$(call_tencent_api cdb DescribeDBInstances --Offset "${offset}" --Limit "${CDB_PAGE_SIZE}" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "${page}" \
            '.Items += $page.Items | .TotalCount = $page.TotalCount' <<<"${merged}")
        total=$(jq -r '.TotalCount // 0' <<<"${merged}")
        offset=$((offset + CDB_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done

    echo "${merged}"
}

# 分页拉取实例账号（DescribeAccounts 同样用 Offset/Limit + TotalCount）
# 用法: cdb_describe_all_accounts <实例ID>
cdb_describe_all_accounts() {
    local instance_id=$1 offset=0 merged='{"Items":[],"TotalCount":0}' page total

    while :; do
        if ! page=$(call_tencent_api cdb DescribeAccounts --InstanceId "${instance_id}" \
            --Offset "${offset}" --Limit "${CDB_PAGE_SIZE}" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "${page}" \
            '.Items += $page.Items | .TotalCount = $page.TotalCount' <<<"${merged}")
        total=$(jq -r '.TotalCount // 0' <<<"${merged}")
        offset=$((offset + CDB_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done

    echo "${merged}"
}

# 解析实例 ID（已给出则直通，否则 fzf 选择），stdout 只有实例 ID
_cdb_resolve_instance_id() {
    local current=$1 prompt=$2 all candidates
    if ! all=$(cdb_describe_all_instances); then
        echo "错误：无法获取 CDB 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(jq -r '.Items[] | "\(.InstanceId) (\(.InstanceName // "无名称")) [\(.Status)]"' <<<"${all}")
    resolve_from_candidates "${current}" "${prompt}" "错误：当前地域没有 CDB 实例。" "${candidates}"
}

# 解析账号为 user@host（已带 @ 则直通；只给用户名则按用户过滤后选择）
# 用法: account=$(_cdb_resolve_account <当前值> <提示语> <实例ID>) || return 1
_cdb_resolve_account() {
    local current=$1 prompt=$2 instance_id=$3 result candidates
    if [[ "${current}" == *"@"* ]]; then
        echo "${current}"
        return 0
    fi
    if ! result=$(cdb_describe_all_accounts "${instance_id}"); then
        echo "错误：无法获取实例 ${instance_id} 的账号列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(jq -r '.Items[] | "\(.User)@\(.Host) (\(.Notes // "无备注"))"' <<<"${result}")
    if [ -n "${current}" ]; then
        candidates=$(grep -F "${current}@" <<<"${candidates}")
    fi
    resolve_from_candidates "" "${prompt}" "错误：实例 ${instance_id} 上没有找到账号 ${current}。" "${candidates}"
}

_CDB_LIST_HEADER="实例ID\t名称\t状态\t版本\t规格\t内网地址\t到期时间\t计费"
_CDB_LIST_HUMAN_HEADER="实例ID                 名称              状态      版本   规格          内网地址                   到期时间      计费"
_CDB_LIST_JQ='.Items[] | [
    .InstanceId,
    (.InstanceName // "-"),
    (.Status | tostring),
    (.EngineVersion // "-"),
    ("\(.Cpu // 0)C/\(.Memory // 0)MB"),
    ("\(.Vip // "-"):\(.Vport // 0)"),
    (if ((.DeadlineTime // "") | test("^0001")) or ((.DeadlineTime // "") == "") then "-" else .DeadlineTime[0:10] end),
    (if .PayType == 0 then "包年包月" elif .PayType == 1 then "按量计费" else "-" end)
] | @tsv'
_CDB_LIST_AWK='BEGIN {FS="\t"} NF == 0 {next} {
    status = $3;
    if (status == "0") status = "创建中";
    else if (status == "1") status = "运行中";
    else if (status == "4") status = "隔离中";
    else if (status == "5") status = "已隔离";
    printf "%-21s  %-16s  %-8s  %-5s  %-12s  %-24s  %-12s  %s\n", $1, substr($2, 1, 14), status, $4, $5, $6, $7, $8
}'

# ---------- 实例 ----------

cdb_list() {
    local format=${1:-human} result

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(cdb_describe_all_instances); then
        echo "错误：无法获取 CDB 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "cdb" "get" \
        "${_CDB_LIST_HEADER}" "${_CDB_LIST_JQ}" "${_CDB_LIST_AWK}" \
        "没有找到 CDB 实例。" "列出 CDB 实例（地域 ${region:-未知}）：" "${_CDB_LIST_HUMAN_HEADER}"
}

cdb_describe() {
    local instance_id=$1
    local format=${2:-human}
    local id result info

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_cdb_resolve_instance_id "${instance_id}" "选择要查看的 CDB 实例") || return 1
    if ! result=$(call_tencent_api cdb DescribeDBInstances --InstanceIds "$(jq -nc --arg i "${id}" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取实例 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    info=$(jq -c '.Items[0] // empty' <<<"${result}")
    if [ -z "${info}" ]; then
        echo "错误：实例 ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi

    case "${format}" in
    json) jq '.' <<<"${info}" ;;
    tsv)
        echo -e "${_CDB_LIST_HEADER}"
        jq -r "${_CDB_LIST_JQ}" <<<"{\"Items\":[${info}]}"
        ;;
    human)
        jq -r '
            "实例ID     : \(.InstanceId)",
            "名称       : \(.InstanceName // "-")",
            "状态       : \(.Status) \(.StatusDesc // "")",
            "版本       : \(.EngineVersion // "-")（\(.EngineType // "-")）",
            "规格       : \(.Cpu // 0) 核 / \(.Memory // 0) MB / \(.Volume // 0) GB",
            "内网地址   : \(.Vip // "-"):\(.Vport // 0)",
            "可用区     : \(.ZoneName // .Zone // "-")",
            "VPC/子网   : \(.UniqVpcId // "-") / \(.UniqSubnetId // "-")",
            "计费方式   : \(if .PayType == 0 then "包年包月" elif .PayType == 1 then "按量计费" else "-" end)",
            "到期时间   : \(if (.DeadlineTime // "") | test("^0001") then "-" else (.DeadlineTime // "-") end)",
            "创建时间   : \(.CreateTime // "-")",
            "销毁保护   : \(.DestroyProtect // "-")"
        ' <<<"${info}"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "cdb" "get-detail" "${info}" "${format}"
}

cdb_add() {
    local name=$1
    shift || true

    local zone="" memory="" volume="" version="" period="" goods_num="1"
    local vpc="" subnet="" password=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --zone) zone=$2; shift ;;
        --memory) memory=$2; shift ;;
        --volume) volume=$2; shift ;;
        --version) version=$2; shift ;;
        --period) period=$2; shift ;;
        --goods-num) goods_num=$2; shift ;;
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

    # 必填项以 `tccli cdb CreateDBInstance help --detail` 为准：Memory/Volume/Period/GoodsNum，
    # 另加实际开通必需的 Zone/EngineVersion；GoodsNum 文档注明默认 1，故缺省取 1
    local -a missing=()
    [ -z "${name}" ] && missing+=("<名称>")
    [ -z "${zone}" ] && missing+=("--zone")
    [ -z "${memory}" ] && missing+=("--memory")
    [ -z "${volume}" ] && missing+=("--volume")
    [ -z "${version}" ] && missing+=("--version")
    [ -z "${period}" ] && missing+=("--period")

    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：创建 CDB 实例缺少必填参数：${missing[*]}" >&2
        echo "用法：$0 cdb add <名称> --zone <可用区> --memory <MB> --volume <GB> --version <5.5|5.6|5.7|8.0> --period <月>" >&2
        echo "      [--goods-num <数量>] [--vpc <vpc-id> --subnet <subnet-id>] [--password <密码>]" >&2
        echo "可用规格/可用区：tccli cdb DescribeSpecInfo --Region ${region:-ap-guangzhou}" >&2
        return 1
    fi
    if [ -n "${vpc}" ] && [ -z "${subnet}" ]; then
        echo "错误：指定 --vpc 时必须同时指定 --subnet。" >&2
        return 1
    fi

    local -a api_args=(
        --Memory "${memory}"
        --Volume "${volume}"
        --Period "${period}"
        --Zone "${zone}"
        --EngineVersion "${version}"
        --InstanceName "${name}"
    )
    [ -n "${goods_num}" ] && api_args+=(--GoodsNum "${goods_num}")
    [ -n "${vpc}" ] && api_args+=(--UniqVpcId "${vpc}" --UniqSubnetId "${subnet}")
    [ -n "${password}" ] && api_args+=(--Password "${password}")

    echo "创建 CDB 实例：${name}（${zone}，${version}，${memory}MB/${volume}GB，${period} 个月）"
    call_api_logged "cdb" "add" "错误：创建 CDB 实例失败。" -- cdb CreateDBInstance "${api_args[@]}"
}

cdb_set() {
    local instance_id=$1
    local new_name=$2
    local id

    id=$(_cdb_resolve_instance_id "${instance_id}" "选择要重命名的 CDB 实例") || return 1

    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的实例名称: " new_name
    fi
    if [ -z "${new_name}" ]; then
        echo "错误：新名称不能为空。" >&2
        return 1
    fi

    echo "重命名 CDB 实例 ${id} -> ${new_name}"
    call_api_logged "cdb" "set" "错误：重命名实例 ${id} 失败。" -- \
        cdb ModifyDBInstanceName --InstanceId "${id}" --InstanceName "${new_name}"
}

cdb_del() {
    local instance_id=$1
    local id result name

    id=$(_cdb_resolve_instance_id "${instance_id}" "选择要隔离的 CDB 实例") || return 1
    if ! result=$(call_tencent_api cdb DescribeDBInstances --InstanceIds "$(jq -nc --arg i "${id}" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取实例 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    name=$(jq -r '.Items[0].InstanceName // "-"' <<<"${result}")

    confirm_action "隔离 CDB 实例 ${id}（${name}），隔离后立即无法通过 IP/端口访问；恢复需到控制台回收站开机" || return 1

    echo "隔离 CDB 实例：${id}"
    call_api_del_logged "cdb" "${id}" "CDB实例(${name})" "错误：隔离实例 ${id} 失败。" -- \
        cdb IsolateDBInstance --InstanceId "${id}"
}

# ---------- 账号 ----------

cdb_account_list() {
    local instance_id=$1
    local format=${2:-human}
    local id result

    if is_output_format "${instance_id}"; then
        format=${instance_id}
        instance_id=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_cdb_resolve_instance_id "${instance_id}" "选择要查看账号的 CDB 实例") || return 1
    if ! result=$(cdb_describe_all_accounts "${id}"); then
        echo "错误：无法获取实例 ${id} 的账号列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "cdb" "get-acc" \
        "账号\t主机\t备注\t修改时间\t最大连接数" \
        '.Items[] | [.User, .Host, (.Notes // "-"), (.ModifyTime // "-"), (.MaxUserConnections // 0 | tostring)] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-20s  %-16s  %-20s  %-20s  %s\n", $1, $2, substr($3, 1, 18), $4, $5}' \
        "实例 ${id} 没有账号。" "列出 CDB 实例 ${id} 的账号：" \
        "账号                 主机              备注                 修改时间              最大连接数"
}

cdb_account_delete() {
    local instance_id=$1
    local account_arg=$2
    local id account user host

    id=$(_cdb_resolve_instance_id "${instance_id}" "选择 CDB 实例") || return 1
    account=$(_cdb_resolve_account "${account_arg}" "选择要删除的 CDB 账号" "${id}") || return 1
    user=${account%%@*}
    host=${account##*@}

    confirm_action "删除 CDB 实例 ${id} 的账号 ${user}@${host}，该账号及权限将一并失效" || return 1

    echo "删除 CDB 账号：${user}@${host}"
    call_api_del_logged "cdb" "${user}@${host}" "CDB账号" "错误：删除账号 ${user}@${host} 失败。" -- \
        cdb DeleteAccounts --InstanceId "${id}" \
        --Accounts "$(jq -nc --arg u "${user}" --arg h "${host}" '[{User: $u, Host: $h}]')"
}
