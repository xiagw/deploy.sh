#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# EIP（弹性公网 IP）

EIP_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_eip_help() {
    echo "EIP (弹性公网IP) 操作："
    echo "  get [format]                             - 列出 EIP（ID/IP/状态/绑定资源/计费/带宽）"
    echo "  add [<数量>] [<带宽Mbps>]                - 申请 EIP（默认 1 个、带宽上限 1Mbps、按流量计费）"
    echo "  set [<EIP_ID>] [<新名称>]                - 修改 EIP 名称（EIP_ID/名称缺省时交互输入）"
    echo "  del [<EIP_ID>]                           - 释放 EIP（EIP_ID 可选，fzf 选择；不可恢复）"
    echo "  bind [<EIP_ID>] [<实例ID>]               - 绑定 EIP 到 CVM 实例"
    echo "  unbind [<EIP_ID>]                        - 解绑 EIP"
    echo
    echo "输出格式：human（默认，对齐表格）/ tsv（制表符，含表头）/ json（API 原始返回）"
    echo
    echo "示例："
    echo "  $0 eip get"
    echo "  $0 eip get json | jq '.AddressSet[].AddressIp'"
    echo "  $0 eip add"
    echo "  $0 eip add 2 100"
    echo "  $0 eip set eip-xxxxxxxx web-eip"
    echo "  $0 eip bind eip-xxxxxxxx ins-xxxxxxxx"
    echo "  $0 eip unbind eip-xxxxxxxx"
    echo "  $0 eip del eip-xxxxxxxx"
    echo
    echo "注意：无参数的资源 ID 通过 fzf 交互选择；唯一候选自动选中。"
    echo "      状态取值：CREATING/BINDING/BIND/BIND_ENI/UNBINDING/UNBIND/OFFLINING。"
}

handle_eip_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) eip_get "$@" ;;
    add) eip_add "$@" ;;
    set) eip_set "$@" ;;
    del) eip_del "$@" ;;
    bind) eip_bind "$@" ;;
    unbind) eip_unbind "$@" ;;
    help | -h | --help) show_eip_help ;;
    *)
        echo "错误：未知的 EIP 操作：${operation}" >&2
        show_eip_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量 EIP（DescribeAddresses 的 Offset/Limit 为 Integer，单页上限 100）
# 契约: stdout 为 {"AddressSet":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
_eip_fetch_all() {
    local offset=0 merged="" page total

    while :; do
        if ! page=$(call_tencent_api vpc DescribeAddresses --Offset "$offset" --Limit "$EIP_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        if [ -z "$merged" ]; then
            merged=$page
        else
            merged=$(jq -c --argjson p "$page" '.AddressSet += ($p.AddressSet // [])' <<<"$merged")
        fi
        total=$(jq -r '.TotalCount // 0' <<<"$page")
        offset=$((offset + EIP_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 解析 EIP ID（已给出则直通，否则 fzf 选择），stdout 只有 EIP ID
# 用法: id=$(_eip_resolve_id <当前值> [提示语]) || return 1
_eip_resolve_id() {
    local current=$1 prompt=${2:-选择 EIP} all
    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(_eip_fetch_all); then
        echo "错误：无法获取 EIP 列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "" "$prompt" "错误：当前地域没有 EIP。" \
        "$(jq -r '.AddressSet[]? | "\(.AddressId) (\(.AddressIp)) [\(.AddressStatus)]"' <<<"$all")"
}

# 查询单个 EIP 对象
# 用法: info=$(_eip_info <EIP_ID>) || return 1
_eip_info() {
    local id=$1 result
    if ! result=$(call_tencent_api vpc DescribeAddresses --AddressIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取 EIP ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '(.AddressSet // []) | length' <<<"$result")" = "0" ]; then
        echo "错误：EIP ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.AddressSet[0]' <<<"$result"
}

_EIP_HEADER="AddressId\tIP\t状态\t绑定资源\t计费\t带宽(Mbps)"
_EIP_HUMAN_HEADER="AddressId           IP               状态    绑定资源              计费       带宽(Mbps)"
_EIP_AWK='BEGIN {FS="\t"} NF == 0 {next} {
    st = $3;
    if (st == "BIND" || st == "BIND_ENI") st = "已绑定";
    else if (st == "UNBIND") st = "未绑定";
    else if (st == "BINDING") st = "绑定中";
    else if (st == "UNBINDING") st = "解绑中";
    else if (st == "CREATING") st = "创建中";
    else if (st == "OFFLINING") st = "下线中";
    else st = "未知";
    chg = $5;
    if (chg == "TRAFFIC_POSTPAID_BY_HOUR") chg = "traffic";
    else if (chg == "BANDWIDTH_POSTPAID_BY_HOUR") chg = "bw-hour";
    else if (chg == "BANDWIDTH_PREPAID_BY_MONTH") chg = "bw-month";
    else if (chg == "BANDWIDTH_PACKAGE") chg = "shared-bw";
    else if (chg == "") chg = "-";
    printf "%-18s  %-15s  %s  %-20s  %-9s  %s\n", $1, $2, st, $4, chg, $6
}'

_EIP_JQ='.AddressSet[]? |
[ .AddressId,
  (.AddressIp // "-"),
  (.AddressStatus // "-"),
  (if (.InstanceId // "") != "" then .InstanceId elif (.NetworkInterfaceId // "") != "" then .NetworkInterfaceId else "-" end),
  (.InternetChargeType // ""),
  ((.Bandwidth // 0) | tostring)
] | @tsv'

# ---------- 命令 ----------

eip_get() {
    local format=${1:-human}
    local result total

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_eip_fetch_all); then
        echo "错误：无法获取 EIP 列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    total=$(jq -r '.TotalCount // 0' <<<"$result")
    format_output "$result" "$format" "eip" "get" \
        "$_EIP_HEADER" "$_EIP_JQ" "$_EIP_AWK" \
        "没有找到 EIP。" "列出 EIP（地域 ${region:-未知}，共 ${total} 个）：" \
        "$_EIP_HUMAN_HEADER"
}

eip_add() {
    local count=${1:-1}
    local bandwidth=${2:-1}

    if ! [[ "$count" =~ ^[0-9]+$ ]] || [ "$count" -lt 1 ]; then
        echo "错误：数量必须是正整数，收到：${count}。" >&2
        return 1
    fi
    if ! [[ "$bandwidth" =~ ^[0-9]+$ ]] || [ "$bandwidth" -lt 1 ] || [ "$bandwidth" -gt 200 ]; then
        echo "错误：带宽必须是 1-200 之间的整数（Mbps），收到：${bandwidth}。" >&2
        return 1
    fi

    confirm_action "申请 ${count} 个 EIP（按流量计费，出带宽上限 ${bandwidth} Mbps，按实际用量产生费用）" || return 1

    echo "申请 EIP：${count} 个，带宽上限 ${bandwidth} Mbps，按流量计费"
    call_api_logged "eip" "add" "错误：申请 EIP 失败。" -- \
        vpc AllocateAddresses \
        --AddressCount "$count" \
        --InternetChargeType TRAFFIC_POSTPAID_BY_HOUR \
        --InternetMaxBandwidthOut "$bandwidth"
}

eip_set() {
    local address_id=$1
    local new_name=$2

    address_id=$(_eip_resolve_id "$address_id" "选择要改名的 EIP") || return 1

    if [ -z "$new_name" ]; then
        read -r -p "请输入新的 EIP 名称: " new_name
    fi
    if [ -z "$new_name" ]; then
        echo "错误：新名称不能为空。" >&2
        return 1
    fi

    local info old_name
    info=$(_eip_info "$address_id") || return 1
    old_name=$(jq -r '.AddressName // "-"' <<<"$info")

    confirm_action "将 EIP ${address_id} 的名称由「${old_name}」改为「${new_name}」" || return 1

    echo "修改 EIP 名称：${address_id} → ${new_name}"
    call_api_logged "eip" "set" "错误：修改 EIP 名称失败。" -- \
        vpc ModifyAddressAttribute --AddressId "$address_id" --AddressName "$new_name"
}

eip_del() {
    local address_id
    address_id=$(_eip_resolve_id "$1" "选择要释放的 EIP") || return 1

    local info ip status
    info=$(_eip_info "$address_id") || return 1
    ip=$(jq -r '.AddressIp // "-"' <<<"$info")
    status=$(jq -r '.AddressStatus // "-"' <<<"$info")

    if [ "$status" != "UNBIND" ]; then
        echo "错误：EIP ${address_id}（${ip}）当前状态为 ${status}，已绑定资源无法直接释放。" >&2
        echo "请先执行：$0 eip unbind ${address_id}" >&2
        return 1
    fi

    confirm_action "释放 EIP ${address_id}（${ip}）；IP 将被回收且不可恢复" || return 1

    echo "释放 EIP：${address_id}（${ip}）"
    call_api_del_logged "eip" "$address_id" "EIP(${ip})" "错误：释放 EIP 失败。" -- \
        vpc ReleaseAddresses --AddressIds "$(jq -nc --arg i "$address_id" '[$i]')"
}

eip_bind() {
    local address_id=$1
    local instance_id=$2

    address_id=$(_eip_resolve_id "$address_id" "选择要绑定的 EIP") || return 1
    instance_id=$(_cvm_resolve_instance_id "$instance_id" "选择要绑定 EIP 的 CVM 实例") || return 1

    confirm_action "将 EIP ${address_id} 绑定到 CVM 实例 ${instance_id}" || return 1

    echo "绑定 EIP：${address_id} → ${instance_id}"
    call_api_logged "eip" "bind" "错误：绑定 EIP 失败。" -- \
        vpc AssociateAddress --AddressId "$address_id" --InstanceId "$instance_id"
}

eip_unbind() {
    local address_id
    address_id=$(_eip_resolve_id "$1" "选择要解绑的 EIP") || return 1

    local info resource
    info=$(_eip_info "$address_id") || return 1
    resource=$(jq -r '.InstanceId // .NetworkInterfaceId // "-"' <<<"$info")
    if [ "$resource" = "-" ]; then
        echo "错误：EIP ${address_id} 当前未绑定任何资源。" >&2
        return 1
    fi

    confirm_action "解绑 EIP ${address_id}（当前绑定 ${resource}）" || return 1

    echo "解绑 EIP：${address_id}（${resource}）"
    call_api_logged "eip" "unbind" "错误：解绑 EIP 失败。" -- \
        vpc DisassociateAddress --AddressId "$address_id"
}
