#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# NAT 网关（腾讯云 NAT 网关属于 vpc 服务）

NAT_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_nat_help() {
    echo "NAT 网关操作："
    echo "  get [format]                             - 列出当前地域 NAT 网关（json/tsv/human）"
    echo "  get-eip [<NAT网关ID>] [format]           - 列出 NAT 网关绑定的 EIP（ID 可选，fzf 选择）"
    echo "  add <名称> <VPC ID> [子网ID] [规格] [--eip <EIP ID|公网IP>]"
    echo "                                           - 创建 NAT 网关，默认新建 1 个按流量计费 EIP"
    echo "  set [<NAT网关ID>] [<新名称>]             - 修改 NAT 网关名称（均可选，fzf 选择/交互输入）"
    echo "  del [<NAT网关ID>]                        - 删除 NAT 网关（确认；不释放关联 EIP）"
    echo
    echo "参数："
    echo "  规格   SMALL|MIDDLE|LARGE                - 传统型出带宽档位 100/1000/5000 Mbps（默认 100）"
    echo "  --eip  复用已有 EIP，接受 EIP ID 或公网 IP；须为按流量计费，否则创建失败"
    echo "  子网ID 腾讯云 CreateNatGateway 已移除该参数，传入会被忽略并提示"
    echo
    echo "示例："
    echo "  $0 nat get"
    echo "  $0 nat get json | jq '.NatGatewaySet[].NatGatewayId'"
    echo "  $0 nat get-eip nat-xxxxxxxx"
    echo "  $0 nat add my-nat vpc-xxxxxxxx"
    echo "  $0 nat add my-nat vpc-xxxxxxxx subnet-xxxxxxxx MIDDLE"
    echo "  $0 nat add my-nat vpc-xxxxxxxx --eip eip-xxxxxxxx"
    echo "  $0 nat set nat-xxxxxxxx new-name"
    echo "  $0 nat del nat-xxxxxxxx"
    echo
    echo "注意：删除 NAT 网关不会释放其绑定的 EIP，需另行释放；无参数时通过 fzf 交互选择。"
}

handle_nat_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) nat_list "$@" ;;
    get-eip) nat_eip_list "$@" ;;
    add) nat_create "$@" ;;
    set) nat_update "$@" ;;
    del) nat_delete "$@" ;;
    help | -h | --help) show_nat_help ;;
    *)
        echo "错误：未知的 NAT 操作：${operation}" >&2
        show_nat_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量 NAT 网关（DescribeNatGateways 单页上限 100）
# 契约: stdout 为 {"NatGatewaySet":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
_nat_describe_all() {
    local offset=0 merged='{"NatGatewaySet":[],"TotalCount":0}' page total

    while :; do
        if ! page=$(call_tencent_api vpc DescribeNatGateways --Offset "$offset" --Limit "$NAT_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "$page" \
            '.NatGatewaySet += ($page.NatGatewaySet // []) | .TotalCount = ($page.TotalCount // 0)' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + NAT_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 查询单个 NAT 网关（stdout 只有该网关 JSON 对象）
# 用法: info=$(_nat_get_info <NAT网关ID>) || return 1
_nat_get_info() {
    local id=$1 result count

    if ! result=$(call_tencent_api vpc DescribeNatGateways \
        --NatGatewayIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取 NAT 网关 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    count=$(jq -r '.TotalCount // 0' <<<"$result")
    if [ "$count" = "0" ]; then
        echo "错误：NAT 网关 ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.NatGatewaySet[0]' <<<"$result"
}

# 解析 NAT 网关 ID（已给出则直通，否则 fzf 选择），stdout 只有 ID
_nat_resolve_id() {
    local current=$1 prompt=$2 all candidates

    if ! all=$(_nat_describe_all); then
        echo "错误：无法获取 NAT 网关列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(jq -r '.NatGatewaySet[]? | "\(.NatGatewayId) (\(.NatGatewayName // "无名称")) [\(.State)]"' <<<"$all")
    resolve_from_candidates "$current" "$prompt" "错误：当前地域没有 NAT 网关。" "$candidates"
}

# 把 --eip 入参（EIP ID 或公网 IP）解析为公网 IP
# 说明: CreateNatGateway 的 PublicIpAddresses 收的是 IP 地址而非 EIP ID，故需转换
_nat_resolve_eip_ip() {
    local eip=$1 result ip

    if [[ "$eip" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        echo "$eip"
        return 0
    fi
    if ! result=$(call_tencent_api vpc DescribeAddresses \
        --AddressIds "$(jq -nc --arg a "$eip" '[$a]')" 2>/dev/null); then
        echo "错误：无法查询 EIP ${eip}。请检查您的凭证和权限。" >&2
        return 1
    fi
    ip=$(jq -r '.AddressSet[0].AddressIp // ""' <<<"$result")
    if [ -z "$ip" ]; then
        echo "错误：找不到 EIP ${eip}（请确认 ID 正确且在当前地域）。" >&2
        return 1
    fi
    echo "$ip"
}

_NAT_LIST_HEADER="NAT网关ID\t名称\t状态\tVPC\t规格\t创建时间"
_NAT_LIST_JQ='.NatGatewaySet[]? |
[
    .NatGatewayId,
    (.NatGatewayName // "-"),
    (.State // "-"),
    (.VpcId // "-"),
    (if (.NatProductVersion // 1) == 2 then "标准型" else "传统型/" + ((.InternetMaxBandwidthOut // 0) | tostring) + "Mbps" end),
    (.CreatedTime // "-")
] | @tsv'
_NAT_LIST_AKW='BEGIN {FS="\t"; printf "%-21s  %-18s  %-9s  %-21s  %-18s  %s\n", "NAT网关ID", "名称", "状态", "VPC", "规格", "创建时间"} NF == 0 {next} {printf "%-21s  %-18s  %-9s  %-21s  %-18s  %s\n", $1, $2, $3, $4, $5, $6}'

# ---------- 命令 ----------

nat_list() {
    local format=${1:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if ! result=$(_nat_describe_all); then
        echo "错误：无法获取 NAT 网关列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "nat" "get" \
        "$_NAT_LIST_HEADER" "$_NAT_LIST_JQ" "$_NAT_LIST_AKW" \
        "没有找到 NAT 网关。" "列出 NAT 网关（地域 ${region:-未知}）：" "-"
}

nat_create() {
    local name=$1 vpc_id=$2
    shift 2 || true

    local subnet_id="" spec="" eip="" bandwidth="" eip_ip=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --eip)
            if [ $# -lt 2 ]; then
                echo "错误：--eip 需要提供 EIP ID 或公网 IP。" >&2
                return 1
            fi
            eip=$2
            shift 2
            ;;
        -*)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        *)
            if [ -z "$subnet_id" ] && [[ "$1" == subnet-* ]]; then
                subnet_id=$1
            elif [ -z "$spec" ]; then
                spec=$1
            else
                echo "错误：多余参数：$1" >&2
                return 1
            fi
            shift
            ;;
        esac
    done

    if [ -z "$name" ]; then
        echo "错误：需要提供 NAT 网关名称。" >&2
        echo "用法：$0 nat add <名称> <VPC ID> [子网ID] [规格 SMALL|MIDDLE|LARGE] [--eip <EIP ID|公网IP>]" >&2
        return 1
    fi

    case "$spec" in
    "") ;;
    SMALL | small) bandwidth=100 ;;
    MIDDLE | middle) bandwidth=1000 ;;
    LARGE | large) bandwidth=5000 ;;
    *)
        echo "错误：不支持的规格：${spec}（可选 SMALL/MIDDLE/LARGE）。" >&2
        return 1
        ;;
    esac

    if [ -z "$vpc_id" ]; then
        vpc_id=$(resolve_resource_id "" "选择 NAT 网关所属 VPC" "错误：当前地域没有 VPC。" \
            '.VpcSet[]? | "\(.VpcId) (\(.VpcName // .VpcId)) [\(.CidrBlock)]"'\
            -- vpc DescribeVpcs) || return 1
    elif [[ "$vpc_id" != vpc-* ]]; then
        echo "错误：VPC ID 应以 vpc- 开头：${vpc_id}" >&2
        return 1
    fi

    if [ -n "$subnet_id" ]; then
        echo "提示：腾讯云 CreateNatGateway 已移除子网参数（标准型由平台自动分配子网），已忽略 ${subnet_id}。" >&2
    fi

    local args=(--NatGatewayName "$name" --VpcId "$vpc_id")
    [ -n "$bandwidth" ] && args+=(--InternetMaxBandwidthOut "$bandwidth")

    if [ -n "$eip" ]; then
        eip_ip=$(_nat_resolve_eip_ip "$eip") || return 1
        args+=(--PublicIpAddresses "$(jq -nc --arg ip "$eip_ip" '[$ip]')")
    else
        args+=(--AddressCount 1)
    fi

    local eip_desc="新建 1 个按流量计费 EIP"
    [ -n "$eip_ip" ] && eip_desc="复用 EIP ${eip_ip}"
    local spec_desc="${spec:-SMALL/100Mbps（默认）}"

    confirm_action "创建 NAT 网关 ${name}（VPC ${vpc_id}，规格 ${spec_desc}，公网 ${eip_desc}），按量计费" || return 1

    echo "创建 NAT 网关：${name}（VPC ${vpc_id}，${eip_desc}）"
    call_api_logged "nat" "add" "错误：创建 NAT 网关失败。" -- vpc CreateNatGateway "${args[@]}" || return 1

    echo
    echo "提示：网关状态变为 AVAILABLE 后才能配置 SNAT 规则；子网需在路由表指向该网关才能出公网。"
    echo "      绑定关系：$0 nat get-eip <NAT网关ID>"
}

nat_update() {
    local nat_id=$1 new_name=$2
    local id info name

    id=$(_nat_resolve_id "$nat_id" "选择要修改的 NAT 网关") || return 1

    if [ -z "$new_name" ]; then
        read -r -p "请输入新的 NAT 网关名称: " new_name
        if [ -z "$new_name" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    info=$(_nat_get_info "$id") || return 1
    name=$(jq -r '.NatGatewayName // "-"' <<<"$info")

    confirm_action "将 NAT 网关 ${id}（${name}）重命名为 ${new_name}" || return 1

    echo "修改 NAT 网关名称：${id} -> ${new_name}"
    call_api_logged "nat" "set" "错误：修改 NAT 网关名称失败。" -- \
        vpc ModifyNatGatewayAttribute --NatGatewayId "$id" --NatGatewayName "$new_name"
}

nat_delete() {
    local nat_id=$1
    local id info name eips

    id=$(_nat_resolve_id "$nat_id" "选择要删除的 NAT 网关") || return 1
    info=$(_nat_get_info "$id") || return 1
    name=$(jq -r '.NatGatewayName // "-"' <<<"$info")
    eips=$(jq -r '[(.PublicIpAddressSet // [])[].PublicIpAddress] | join(", ")' <<<"$info")

    confirm_action "删除 NAT 网关 ${id}（${name}，状态 $(jq -r '.State // "-"' <<<"$info")）；关联 EIP（${eips:-无}）不会自动释放，需在 EIP 列表手动释放" || return 1

    echo "删除 NAT 网关：${id}"
    call_api_del_logged "nat" "$id" "NAT网关(${name})" "错误：删除 NAT 网关失败。" -- \
        vpc DeleteNatGateway --NatGatewayId "$id" || return 1

    if [ -n "$eips" ]; then
        echo "提醒：以下 EIP 仍在计费，如不再使用请手动释放：${eips}"
    fi
}

nat_eip_list() {
    local nat_id=$1
    local format=${2:-human}

    if is_output_format "$nat_id"; then
        format=$nat_id
        nat_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    local id info
    id=$(_nat_resolve_id "$nat_id" "选择要查看 EIP 的 NAT 网关") || return 1
    info=$(_nat_get_info "$id") || return 1

    format_output "$info" "$format" "nat" "get-eip" \
        "EIP ID\t公网IP\t封堵状态" \
        '.PublicIpAddressSet[]? | [.AddressId, .PublicIpAddress, (if .IsBlocked then ("已封堵/" + (.BlockType // "-")) else "正常" end)] | @tsv' \
        'BEGIN {FS="\t"; printf "%-20s  %-16s  %s\n", "EIP ID", "公网IP", "封堵状态"} NF == 0 {next} {printf "%-20s  %-16s  %s\n", $1, $2, $3}' \
        "NAT 网关 ${id} 没有绑定 EIP。" "NAT 网关 ${id} 绑定的 EIP：" "-"
}
