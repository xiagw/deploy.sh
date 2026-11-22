#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# VPC（私有网络）、子网、安全组

VPC_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_vpc_help() {
    echo "VPC (私有网络) 操作："
    echo "  get [format]                             - 列出 VPC（ID/名称/CIDR/子网数/创建时间）"
    echo "  get-detail [<VPC_ID>] [format]           - 查看 VPC 详情（VPC_ID 可选，fzf 选择）"
    echo "  set [<VPC_ID>] [<新名称>]                - 修改 VPC 名称"
    echo "  add <名称> <CIDR>                        - 创建 VPC"
    echo "  del [<VPC_ID>]                           - 删除 VPC（VPC_ID 可选，fzf 选择）"
    echo "  get-vsw [<VPC_ID>] [format]              - 列出子网（VPC_ID 可选，给了则按 VPC 过滤）"
    echo "  add-vsw [<VPC_ID>] <名称> <CIDR> <可用区> - 创建子网"
    echo "  del-vsw [<子网ID>]                       - 删除子网（子网ID可选，fzf 选择）"
    echo "  set-vsw [<子网ID>] [<新名称>]            - 修改子网名称"
    echo "  get-sg [format]                          - 列出安全组"
    echo "  add-sg <名称> [<VPC_ID>] [描述]          - 创建安全组（腾讯云安全组是地域级资源，VPC_ID 仅做提示，不参与创建）"
    echo "  del-sg [<安全组ID>]                      - 删除安全组（安全组ID可选，fzf 选择）"
    echo "  get-sg-rule [<安全组ID>] [format]        - 列出安全组规则"
    echo "  add-sg-rule <安全组ID> <协议> <端口> <来源CIDR> [ACCEPT|DROP] [描述]"
    echo "                                           - 添加入站规则；协议 TCP/UDP/ICMP/ICMPV6/ALL"
    echo "                                             端口支持 22 / 8000-8010 / 80,443（逗号=多条规则）"
    echo "  del-sg-rule <安全组ID> <规则索引> [ingress|egress]"
    echo "                                           - 按 PolicyIndex 删除规则（默认 ingress）"
    echo
    echo "输出格式：human（默认，对齐表格）/ tsv（制表符，含表头）/ json（API 原始返回）"
    echo
    echo "示例："
    echo "  $0 vpc get"
    echo "  $0 vpc get json | jq '.VpcSet[].VpcId'"
    echo "  $0 vpc get-detail vpc-xxxxxxxx"
    echo "  $0 vpc add my-vpc 10.0.0.0/16"
    echo "  $0 vpc del vpc-xxxxxxxx"
    echo "  $0 vpc get-vsw"
    echo "  $0 vpc get-vsw vpc-xxxxxxxx tsv"
    echo "  $0 vpc add-vsw vpc-xxxxxxxx my-subnet 10.0.1.0/24 ap-guangzhou-3"
    echo "  $0 vpc del-vsw subnet-xxxxxxxx"
    echo "  $0 vpc get-sg"
    echo "  $0 vpc add-sg my-sg 'Web 安全组'"
    echo "  $0 vpc del-sg sg-xxxxxxxx"
    echo "  $0 vpc get-sg-rule sg-xxxxxxxx"
    echo "  $0 vpc add-sg-rule sg-xxxxxxxx TCP 80,443 0.0.0.0/0 ACCEPT '开放 Web'"
    echo "  $0 vpc del-sg-rule sg-xxxxxxxx 1"
    echo
    echo "注意：无参数的资源 ID 通过 fzf 交互选择；唯一候选自动选中。"
}

handle_vpc_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) vpc_get "$@" ;;
    get-detail) vpc_describe "$@" ;;
    set) vpc_set "$@" ;;
    add) vpc_add "$@" ;;
    del) vpc_del "$@" ;;
    get-vsw) vpc_vsw_get "$@" ;;
    add-vsw) vpc_vsw_add "$@" ;;
    del-vsw) vpc_vsw_del "$@" ;;
    set-vsw) vpc_vsw_set "$@" ;;
    get-sg) vpc_sg_get "$@" ;;
    add-sg) vpc_sg_add "$@" ;;
    del-sg) vpc_sg_del "$@" ;;
    get-sg-rule) vpc_sg_rule_get "$@" ;;
    add-sg-rule) vpc_sg_rule_add "$@" ;;
    del-sg-rule) vpc_sg_rule_del "$@" ;;
    help | -h | --help) show_vpc_help ;;
    *)
        echo "错误：未知的 VPC 操作：${operation}" >&2
        show_vpc_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量列表（DescribeVpcs/DescribeSubnets/DescribeSecurityGroups 的 Offset/Limit 均为 String）
# 用法: _vpc_fetch_all <Action> <集合字段> [API 参数...]
# 契约: stdout 为首页原始结构（集合字段已补全全量、TotalCount 为总数）；失败返回 1 且不污染 stdout
_vpc_fetch_all() {
    local action=$1 set_key=$2
    shift 2
    local offset=0 merged="" page total

    while :; do
        if ! page=$(call_tencent_api vpc "$action" --Offset "$offset" --Limit "$VPC_PAGE_SIZE" "$@" 2>/dev/null); then
            return 1
        fi
        if [ -z "$merged" ]; then
            merged=$page
        else
            merged=$(jq -c --arg k "$set_key" --argjson p "$page" \
                '.[$k] += ($p[$k] // [])' <<<"$merged")
        fi
        total=$(jq -r '.TotalCount // 0' <<<"$page")
        offset=$((offset + VPC_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# VPCID -> 子网数 映射（DescribeVpcs 不返回子网数，需汇总子网列表）
# 用法: map=$(_vpc_subnet_count_map)   # 失败时返回 {}，不影响主列表
_vpc_subnet_count_map() {
    local subnets
    if ! subnets=$(_vpc_fetch_all DescribeSubnets SubnetSet); then
        echo '{}'
        return 0
    fi
    jq -c '[.SubnetSet[]? | .VpcId] | group_by(.) | map({key: .[0], value: length}) | from_entries' <<<"$subnets"
}

# 解析 VPC ID（已给出则直通，否则 fzf 选择），stdout 只有 VPC ID
# 用法: id=$(_vpc_resolve_vpc_id <当前值> [提示语]) || return 1
_vpc_resolve_vpc_id() {
    local current=$1 prompt=${2:-选择 VPC} all
    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(_vpc_fetch_all DescribeVpcs VpcSet); then
        echo "错误：无法获取 VPC 列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "" "$prompt" "错误：当前地域没有 VPC。" \
        "$(jq -r '.VpcSet[]? | "\(.VpcId) (\(.VpcName // "无名称")) [\(.CidrBlock)]"' <<<"$all")"
}

# 解析子网 ID，stdout 只有子网 ID
# 用法: id=$(_vpc_resolve_subnet_id <当前值> [提示语]) || return 1
_vpc_resolve_subnet_id() {
    local current=$1 prompt=${2:-选择子网} all
    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(_vpc_fetch_all DescribeSubnets SubnetSet); then
        echo "错误：无法获取子网列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "" "$prompt" "错误：当前地域没有子网。" \
        "$(jq -r '.SubnetSet[]? | "\(.SubnetId) (\(.SubnetName // "无名称")) [\(.CidrBlock)] [\(.Zone)]"' <<<"$all")"
}

# 解析安全组 ID，stdout 只有安全组 ID
# 用法: id=$(_vpc_resolve_sg_id <当前值> [提示语]) || return 1
_vpc_resolve_sg_id() {
    local current=$1 prompt=${2:-选择安全组} all
    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(_vpc_fetch_all DescribeSecurityGroups SecurityGroupSet); then
        echo "错误：无法获取安全组列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "" "$prompt" "错误：当前地域没有安全组。" \
        "$(jq -r '.SecurityGroupSet[]? | "\(.SecurityGroupId) (\(.SecurityGroupName // "无名称"))"' <<<"$all")"
}

# 查询单个 VPC 详情对象
# 用法: info=$(_vpc_info <VPC_ID>) || return 1
_vpc_info() {
    local id=$1 result
    if ! result=$(call_tencent_api vpc DescribeVpcs --VpcIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取 VPC ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '(.VpcSet // []) | length' <<<"$result")" = "0" ]; then
        echo "错误：VPC ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.VpcSet[0]' <<<"$result"
}

_vpc_row_jq() {
    cat <<'JQ'
.VpcSet[]? |
[
    .VpcId,
    (.VpcName // "-"),
    (.CidrBlock // "-"),
    (($counts[.VpcId] // 0) | tostring),
    (.CreatedTime // "-")
] | @tsv
JQ
}

_VPC_HEADER="VpcId\t名称\tCIDR\t子网数\t创建时间"
_VPC_HUMAN_HEADER="VpcId               名称                  CIDR              子网数  创建时间"
_VPC_AWK='BEGIN {FS="\t"} NF == 0 {next} {printf "%-18s  %-20s  %-16s  %-6s  %s\n", $1, $2, $3, $4, $5}'

# ---------- VPC ----------

vpc_get() {
    local format=${1:-human}
    local result counts filter total

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_vpc_fetch_all DescribeVpcs VpcSet); then
        echo "错误：无法获取 VPC 列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    counts=$(_vpc_subnet_count_map)
    total=$(jq -r '.TotalCount // 0' <<<"$result")
    filter="(${counts}) as \$counts | $(_vpc_row_jq)"

    format_output "$result" "$format" "vpc" "get" \
        "$_VPC_HEADER" "$filter" "$_VPC_AWK" \
        "没有找到 VPC。" "列出 VPC（地域 ${region:-未知}，共 ${total} 个）：" \
        "$_VPC_HUMAN_HEADER"
}

vpc_describe() {
    local vpc_id=$1
    local format=${2:-human}
    local id info counts

    if is_output_format "$vpc_id"; then
        format=$vpc_id
        vpc_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_vpc_resolve_vpc_id "$vpc_id" "选择要查看的 VPC") || return 1
    info=$(_vpc_info "$id") || return 1

    case "$format" in
    json) echo "$info" | jq '.' ;;
    tsv)
        counts=$(_vpc_subnet_count_map)
        echo -e "$_VPC_HEADER"
        jq -r --argjson counts "$counts" "$(_vpc_row_jq)" <<<"{\"VpcSet\":[$info]}"
        ;;
    human)
        counts=$(_vpc_subnet_count_map)
        jq -r --argjson counts "$counts" --arg region "${region:-}" '
            "VPC ID     : \(.VpcId)",
            "名称       : \(.VpcName // "-")",
            "CIDR       : \(.CidrBlock // "-")",
            "默认 VPC   : \(if .IsDefault then "是" else "否" end)",
            "子网数     : \($counts[.VpcId] // 0)",
            "堆栈类型   : \(.StackType // "-")",
            "IPv6 网段  : \((.Ipv6CidrBlock // "") | if . == "" then "-" else . end)",
            "DNS        : \((.DnsServerSet // []) | join(", ") | if . == "" then "-" else . end)",
            "DHCP       : \(.DhcpOptionsId // "-")",
            "地域       : \($region)",
            "创建时间   : \(.CreatedTime // "-")"
        ' <<<"$info"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "vpc" "describe" "$info" "$format"
}

vpc_add() {
    local name=$1 cidr=$2

    if [ -z "$name" ] || [ -z "$cidr" ]; then
        echo "错误：需要提供 VPC 名称和 CIDR 网段。" >&2
        echo "用法：$0 vpc add <名称> <CIDR>" >&2
        return 1
    fi
    if ! [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9])$ ]]; then
        echo "错误：CIDR 格式不合法：${cidr}（示例 10.0.0.0/16）。" >&2
        return 1
    fi

    echo "创建 VPC：${name}（CIDR ${cidr}）"
    call_api_logged "vpc" "add" "错误：创建 VPC 失败。" -- \
        vpc CreateVpc --VpcName "$name" --CidrBlock "$cidr"
}

vpc_del() {
    local vpc_id
    vpc_id=$(_vpc_resolve_vpc_id "$1" "选择要删除的 VPC") || return 1

    local info name cidr
    info=$(_vpc_info "$vpc_id") || return 1
    name=$(jq -r '.VpcName // "-"' <<<"$info")
    cidr=$(jq -r '.CidrBlock // "-"' <<<"$info")

    confirm_action "删除 VPC ${vpc_id}（${name}，${cidr}）；其下子网/实例/EIP 必须已清空，且不可恢复" || return 1

    echo "删除 VPC：${vpc_id}"
    call_api_del_logged "vpc" "$vpc_id" "VPC(${name})" "错误：删除 VPC 失败。" -- \
        vpc DeleteVpc --VpcId "$vpc_id"
}

# ---------- 子网 ----------

vpc_vsw_get() {
    local vpc_id=$1
    local format=${2:-human}
    local result total

    if is_output_format "$vpc_id"; then
        format=$vpc_id
        vpc_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if [ -n "$vpc_id" ]; then
        if ! result=$(_vpc_fetch_all DescribeSubnets SubnetSet \
            --Filters "$(jq -nc --arg v "$vpc_id" '[{Name: "vpc-id", Values: [$v]}]')"); then
            echo "错误：无法获取子网列表。请检查您的凭证和权限。" >&2
            return 1
        fi
    else
        if ! result=$(_vpc_fetch_all DescribeSubnets SubnetSet); then
            echo "错误：无法获取子网列表。请检查您的凭证和权限。" >&2
            return 1
        fi
    fi

    total=$(jq -r '.TotalCount // 0' <<<"$result")
    format_output "$result" "$format" "vpc" "get-vsw" \
        "SubnetId\t名称\tCIDR\t可用区\tVPC" \
        '.SubnetSet[]? | [.SubnetId, (.SubnetName // "-"), (.CidrBlock // "-"), (.Zone // "-"), (.VpcId // "-")] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-18s  %-18s  %-16s  %-14s  %s\n", $1, $2, $3, $4, $5}' \
        "没有找到子网。" "列出子网（地域 ${region:-未知}，共 ${total} 个）：" \
        "SubnetId            名称                CIDR              可用区          VPC"
}

vpc_vsw_add() {
    local vpc_id=$1 name=$2 cidr=$3 zone=$4

    vpc_id=$(_vpc_resolve_vpc_id "$vpc_id" "选择子网所属 VPC") || return 1

    if [ -z "$name" ] || [ -z "$cidr" ] || [ -z "$zone" ]; then
        echo "错误：需要提供子网名称、CIDR 和可用区。" >&2
        echo "用法：$0 vpc add-vsw [<VPC_ID>] <名称> <CIDR> <可用区>" >&2
        return 1
    fi
    if ! [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9])$ ]]; then
        echo "错误：CIDR 格式不合法：${cidr}（示例 10.0.1.0/24）。" >&2
        return 1
    fi

    echo "创建子网：${name}（VPC ${vpc_id}，CIDR ${cidr}，可用区 ${zone}）"
    call_api_logged "vpc" "add-vsw" "错误：创建子网失败。" -- \
        vpc CreateSubnet \
        --VpcId "$vpc_id" \
        --SubnetName "$name" \
        --CidrBlock "$cidr" \
        --Zone "$zone"
}

vpc_vsw_del() {
    local subnet_id
    subnet_id=$(_vpc_resolve_subnet_id "$1" "选择要删除的子网") || return 1

    local info name
    info=$(call_tencent_api vpc DescribeSubnets --SubnetIds "$(jq -nc --arg i "$subnet_id" '[$i]')" 2>/dev/null) ||
        info='{"SubnetSet":[]}'
    name=$(jq -r '.SubnetSet[0].SubnetName // "-"' <<<"$info")

    confirm_action "删除子网 ${subnet_id}（${name}）；子网内不得存在运行中的实例/网卡，且不可恢复" || return 1

    echo "删除子网：${subnet_id}"
    call_api_del_logged "vpc" "$subnet_id" "子网(${name})" "错误：删除子网失败。" -- \
        vpc DeleteSubnet --SubnetId "$subnet_id"
}

# ---------- 安全组 ----------

vpc_sg_get() {
    local format=${1:-human}
    local result total

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_vpc_fetch_all DescribeSecurityGroups SecurityGroupSet); then
        echo "错误：无法获取安全组列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    total=$(jq -r '.TotalCount // 0' <<<"$result")
    format_output "$result" "$format" "vpc" "get-sg" \
        "SecurityGroupId\t名称\t描述\t默认\t创建时间" \
        '.SecurityGroupSet[]? | [.SecurityGroupId, (.SecurityGroupName // "-"), (.SecurityGroupDesc // "-"), (if .IsDefault then "是" else "否" end), (.CreatedTime // "-")] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-18s  %-18s  %-34s  %s      %s\n", $1, $2, $3, $4, $5}' \
        "没有找到安全组。" "列出安全组（地域 ${region:-未知}，共 ${total} 个）：" \
        "SecurityGroupId     名称                描述                                默认    创建时间"
}

vpc_sg_add() {
    local name=$1 second=$2 desc=$3

    if [ -z "$name" ]; then
        echo "错误：需要提供安全组名称。" >&2
        echo "用法：$0 vpc add-sg <名称> [<VPC_ID>] [描述]" >&2
        return 1
    fi

    # 腾讯云安全组是地域级资源（CreateSecurityGroup 无 VpcId 参数），第二个参数若是 VPC ID 仅作提示
    if [[ "$second" == vpc-* ]]; then
        echo "提示：腾讯云安全组为地域级资源，不绑定 VPC，参数 ${second} 不参与创建。"
        desc=$3
    else
        desc=$second
    fi

    echo "创建安全组：${name}"
    if [ -n "$desc" ]; then
        call_api_logged "vpc" "add-sg" "错误：创建安全组失败。" -- \
            vpc CreateSecurityGroup --GroupName "$name" --GroupDescription "$desc"
    else
        call_api_logged "vpc" "add-sg" "错误：创建安全组失败。" -- \
            vpc CreateSecurityGroup --GroupName "$name"
    fi
}

vpc_sg_del() {
    local sg_id
    sg_id=$(_vpc_resolve_sg_id "$1" "选择要删除的安全组") || return 1

    local name
    name=$(call_tencent_api vpc DescribeSecurityGroups \
        --SecurityGroupIds "$(jq -nc --arg i "$sg_id" '[$i]')" 2>/dev/null |
        jq -r '.SecurityGroupSet[0].SecurityGroupName // "-"')

    confirm_action "删除安全组 ${sg_id}（${name}）；已绑定实例将失去该安全组规则，且不可恢复" || return 1

    echo "删除安全组：${sg_id}"
    call_api_del_logged "vpc" "$sg_id" "安全组(${name})" "错误：删除安全组失败。" -- \
        vpc DeleteSecurityGroup --SecurityGroupId "$sg_id"
}

# ---------- 安全组规则 ----------

_vpc_sg_policy_jq() {
    cat <<'JQ'
.SecurityGroupPolicySet as $s |
((($s.Ingress // []) | map(. + {Dir: "ingress"})) + (($s.Egress // []) | map(. + {Dir: "egress"}))) |
.[] |
[
    .Dir,
    (.PolicyIndex | tostring),
    (.Protocol // "-"),
    (.Port // "-"),
    (if (.CidrBlock // "") != "" then .CidrBlock
     elif (.Ipv6CidrBlock // "") != "" then .Ipv6CidrBlock
     elif (.SecurityGroupId // "") != "" then .SecurityGroupId
     elif ((.ServiceTemplate.ServiceId // "") != "") then .ServiceTemplate.ServiceId
     elif ((.AddressTemplate.AddressId // "") != "") then .AddressTemplate.AddressId
     else "-" end),
    (.Action // "-"),
    (.PolicyDescription // "-")
] | @tsv
JQ
}

_SG_RULE_HEADER="方向\t索引\t协议\t端口\t来源\t动作\t描述"
_SG_RULE_HUMAN_HEADER="方向    索引  协议    端口         来源                 动作    描述"
_SG_RULE_AWK='BEGIN {FS="\t"} NF == 0 {next} {
    dir = ($1 == "ingress") ? "入站" : "出站";
    printf "%s    %-4s  %-6s  %-11s  %-19s  %-6s  %s\n", dir, $2, $3, $4, $5, $6, $7
}'

vpc_sg_rule_get() {
    local sg_id=$1
    local format=${2:-human}
    local result

    if is_output_format "$sg_id"; then
        format=$sg_id
        sg_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    sg_id=$(_vpc_resolve_sg_id "$sg_id" "选择要查看规则的安全组") || return 1

    if ! result=$(call_tencent_api vpc DescribeSecurityGroupPolicies --SecurityGroupId "$sg_id"); then
        echo "错误：无法获取安全组 ${sg_id} 的规则。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "vpc" "get-sg-rule" \
        "$_SG_RULE_HEADER" "$(_vpc_sg_policy_jq)" "$_SG_RULE_AWK" \
        "安全组 ${sg_id} 没有规则。" "列出安全组 ${sg_id} 的规则：" \
        "$_SG_RULE_HUMAN_HEADER"
}

vpc_sg_rule_add() {
    local sg_id=$1 protocol=$2 ports=$3 cidr=$4
    local action=${5:-ACCEPT} desc=${6:-}
    local policy_set use_port=1

    if [ -z "$ports" ] || [ -z "$cidr" ]; then
        echo "错误：需要提供协议、端口和来源 CIDR。" >&2
        echo "用法：$0 vpc add-sg-rule <安全组ID> <协议 TCP|UDP|ICMP> <端口 22|8000-8010|80,443> <来源CIDR> [ACCEPT|DROP] [描述]" >&2
        return 1
    fi
    if [[ "$cidr" != */* ]]; then
        echo "错误：来源必须是 CIDR 网段，例如 0.0.0.0/0 或 ::/0，收到：${cidr}。" >&2
        return 1
    fi

    sg_id=$(_vpc_resolve_sg_id "$sg_id" "选择要添加规则的安全组") || return 1

    protocol=$(echo "$protocol" | tr '[:lower:]' '[:upper:]')
    case "$protocol" in
    TCP | UDP | ICMP | ICMPV6 | GRE | ALL) ;;
    *)
        echo "错误：不支持的协议：${protocol}（可选 TCP/UDP/ICMP/ICMPV6/GRE/ALL）。" >&2
        return 1
        ;;
    esac

    action=$(echo "$action" | tr '[:lower:]' '[:upper:]')
    case "$action" in
    ACCEPT | DROP) ;;
    *)
        echo "错误：动作只能是 ACCEPT 或 DROP，收到：${action}。" >&2
        return 1
        ;;
    esac

    # Port 与 Protocol 排他：只有 TCP/UDP 允许带端口
    if [ "$protocol" != "TCP" ] && [ "$protocol" != "UDP" ]; then
        echo "提示：协议 ${protocol} 不接受端口参数，已忽略 ${ports}。"
        ports=""
        use_port=0
    else
        if ! [[ "$ports" =~ ^[0-9]{1,5}(-[0-9]{1,5})?(,[0-9]{1,5}(-[0-9]{1,5})?)*$ ]]; then
            echo "错误：端口格式不合法：${ports}（示例 22、8000-8010、80,443）。" >&2
            return 1
        fi
    fi

    # 来源含冒号视为 IPv6：整条规则用 Ipv6CidrBlock，ICMP 需换成 ICMPV6
    local v6="" v4=""
    if [[ "$cidr" == *:* ]]; then
        v6=$cidr
        if [ "$protocol" = "ICMP" ]; then
            echo "提示：IPv6 来源地址，协议 ICMP 自动调整为 ICMPV6。"
            protocol="ICMPV6"
            use_port=0
            ports=""
        fi
    else
        v4=$cidr
    fi

    policy_set=$(jq -nc \
        --arg proto "$protocol" \
        --arg ports "$ports" \
        --arg v4 "$v4" \
        --arg v6 "$v6" \
        --arg action "$action" \
        --arg desc "$desc" \
        --argjson use_port "$use_port" '
        (if $ports == "" then [""] else ($ports | split(",")) end) as $plist |
        {
            Version: "1",
            Ingress: ($plist | map(
                {Protocol: $proto, Action: $action}
                + (if $desc != "" then {PolicyDescription: $desc} else {} end)
                + (if $v6 != "" then {Ipv6CidrBlock: $v6} else {CidrBlock: $v4} end)
                + (if $use_port == 1 then {Port: .} else {} end)
            ))
        }')

    echo "添加安全组规则：${sg_id} ← ${protocol} ${ports:-无端口} ${cidr}（${action}）"
    call_api_logged "vpc" "add-sg-rule" "错误：添加安全组规则失败。" -- \
        vpc CreateSecurityGroupPolicies \
        --SecurityGroupId "$sg_id" \
        --SecurityGroupPolicySet "$policy_set"
}

vpc_sg_rule_del() {
    local sg_id=$1
    local index=$2
    local direction=${3:-ingress}
    local policies policy_set

    sg_id=$(_vpc_resolve_sg_id "$sg_id" "选择要删除规则的安全组") || return 1

    direction=$(echo "$direction" | tr '[:upper:]' '[:lower:]')
    case "$direction" in
    ingress | egress) ;;
    *)
        echo "错误：方向只能是 ingress 或 egress，收到：${direction}。" >&2
        return 1
        ;;
    esac

    if ! policies=$(call_tencent_api vpc DescribeSecurityGroupPolicies --SecurityGroupId "$sg_id" 2>/dev/null); then
        echo "错误：无法获取安全组 ${sg_id} 的规则。请检查您的凭证和权限。" >&2
        return 1
    fi

    # 无索引参数时列出该方向规则供 fzf 选择（首列为 PolicyIndex）
    local key
    if [ "$direction" = "ingress" ]; then key="Ingress"; else key="Egress"; fi

    if [ -z "$index" ]; then
        local candidates
        candidates=$(jq -r --arg k "$key" \
            '.SecurityGroupPolicySet[$k][]? | "\(.PolicyIndex) [\(.Protocol)] \(.Port // "-") \(.CidrBlock // .Ipv6CidrBlock // "-") \(.Action // "-")"' \
            <<<"$policies")
        index=$(resolve_from_candidates "" "选择要删除的规则（${direction}）" "错误：该方向没有规则。" "$candidates") || return 1
        index=$(echo "$index" | awk '{print $1}')
    fi

    if ! [[ "$index" =~ ^[0-9]+$ ]]; then
        echo "错误：规则索引必须是数字，收到：${index}。" >&2
        return 1
    fi

    local detail
    detail=$(jq -r --arg k "$key" --argjson i "$index" \
        '.SecurityGroupPolicySet[$k][]? | select(.PolicyIndex == $i) | "[\(.Protocol)] \(.Port // "-") \(.CidrBlock // .Ipv6CidrBlock // "-") \(.Action // "-") \(.PolicyDescription // "")"' \
        <<<"$policies")
    if [ -z "$detail" ]; then
        echo "错误：安全组 ${sg_id} 的 ${direction} 方向没有索引为 ${index} 的规则。" >&2
        return 1
    fi

    confirm_action "删除安全组 ${sg_id} 的 ${direction} 规则 [${index}] ${detail}" || return 1

    policy_set=$(jq -nc --arg k "$key" --argjson i "$index" '{($k): [{PolicyIndex: $i}]}')

    echo "删除安全组规则：${sg_id} ${direction}[${index}]"
    call_api_del_logged "vpc" "${sg_id}/${direction}[${index}]" "安全组规则(${detail})" \
        "错误：删除安全组规则失败。" -- \
        vpc DeleteSecurityGroupPolicies \
        --SecurityGroupId "$sg_id" \
        --SecurityGroupPolicySet "$policy_set"
}

# 修改 VPC 名称
# 用法: set [<VPC_ID>] [<新名称>]
vpc_set() {
    local vpc_id new_name=${2:-}

    vpc_id=$(_vpc_resolve_vpc_id "$1" "选择要改名的 VPC") || return 1
    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的 VPC 名称: " new_name
        if [ -z "${new_name}" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    echo "修改 VPC 名称：${vpc_id} -> ${new_name}"
    call_api_logged "vpc" "set" "错误：修改 VPC 名称失败。" -- \
        vpc ModifyVpcAttribute --VpcId "${vpc_id}" --VpcName "${new_name}"
}

# 修改子网名称
# 用法: set-vsw [<子网ID>] [<新名称>]
vpc_vsw_set() {
    local subnet_id new_name=${2:-}

    subnet_id=$(_vpc_resolve_subnet_id "$1" "选择要改名的子网") || return 1
    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的子网名称: " new_name
        if [ -z "${new_name}" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    echo "修改子网名称：${subnet_id} -> ${new_name}"
    call_api_logged "vpc" "set-vsw" "错误：修改子网名称失败。" -- \
        vpc ModifySubnetAttribute --SubnetId "${subnet_id}" --SubnetName "${new_name}"
}
