#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# DNS 解析（DNSPod）：域名列表、解析记录增删改查

DNSPOD_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_dnspod_help() {
    echo "DNSPod (DNS 解析) 操作："
    echo "  get [format]                                - 列出域名（json/tsv/human）"
    echo "  get-record [域名] [format]                   - 列出解析记录（不传域名则 fzf 选择）"
    echo "  add-record <域名> <主机记录> <类型> <值> [TTL] [线路]"
    echo "                                              - 新增解析记录，TTL 默认 600，线路默认「默认」"
    echo "  set-record <域名> <记录ID> <值> [TTL]          - 修改记录值；类型/线路沿用原记录"
    echo "  del-record <域名> [记录ID]                    - 删除解析记录（需确认，记录ID 不传则 fzf 选择）"
    echo
    echo "示例："
    echo "  $0 dnspod get"
    echo "  $0 dnspod get json | jq '.DomainList[].Name'"
    echo "  $0 dnspod get-record example.com"
    echo "  $0 dnspod add-record example.com www A 203.0.113.10"
    echo "  $0 dnspod add-record example.com cdn CNAME cdn.example.com 600 默认"
    echo "  $0 dnspod set-record example.com 123456789 203.0.113.11"
    echo "  $0 dnspod del-record example.com 123456789"
    echo
    echo "注意：记录类型支持 A/AAAA/CNAME/MX/TXT/NS/SRV/CAA/PTR/SPF；域名在 get-record/del-record 中不传时用 fzf 选择。"
}

handle_dnspod_commands() {
    local operation=${1:-get}
    shift

    case "${operation}" in
    get) dnspod_domain_list "$@" ;;
    get-record) dnspod_record_list "$@" ;;
    add-record) dnspod_record_add "$@" ;;
    set-record) dnspod_record_set "$@" ;;
    del-record) dnspod_record_delete "$@" ;;
    help | -h | --help) show_dnspod_help ;;
    *)
        echo "错误：未知的 DNSPod 操作：${operation}" >&2
        show_dnspod_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量域名（DescribeDomainList 单页默认 3000，这里按 100 翻页）
# 契约: stdout 为 {"DomainList":[...],"DomainCountInfo":{"DomainTotal":N}}；失败返回 1 且不污染 stdout
_dnspod_all_domains() {
    local offset=0 merged='{"DomainList":[],"DomainCountInfo":{"DomainTotal":0}}' page total
    while :; do
        if ! page=$(call_tencent_api dnspod DescribeDomainList --Offset "${offset}" --Limit "${DNSPOD_PAGE_SIZE}" 2>&1); then
            echo "${page}" >&2
            return 1
        fi
        merged=$(jq -c --argjson p "${page}" \
            '.DomainList += ($p.DomainList // []) | .DomainCountInfo.DomainTotal = ($p.DomainCountInfo.DomainTotal // 0)' <<<"${merged}")
        total=$(jq -r '.DomainCountInfo.DomainTotal // 0' <<<"${merged}")
        offset=$((offset + DNSPOD_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done
    echo "${merged}"
}

# 解析域名（已给出直通，否则 fzf 选择），stdout 只有域名
# 用法: domain=$(_dnspod_resolve_domain <当前值> <提示语>) || return 1
_dnspod_resolve_domain() {
    resolve_resource_id "$1" "${2:-选择域名}" "错误：没有找到域名。" \
        '.DomainList[]? | "\(.Name) (\(.Status) \(.RecordCount) 条)"' \
        -- dnspod DescribeDomainList --Offset 0 --Limit 3000
}

# 域名 -> DomainId（DNSPod 的写接口 Domain 与 DomainId 需同时可传，这里统一查 ID）
# 用法: id=$(_dnspod_domain_id <域名>) || return 1
_dnspod_domain_id() {
    local domain=$1 result
    if ! result=$(call_tencent_api dnspod DescribeDomain --Domain "${domain}" 2>/dev/null); then
        echo "错误：无法获取域名 ${domain} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '.DomainInfo.DomainId // 0' <<<"${result}")" = "0" ]; then
        echo "错误：域名 ${domain} 不在当前账号的 DNSPod 中。" >&2
        return 1
    fi
    jq -r '.DomainInfo.DomainId' <<<"${result}"
}

# 分页拉取某个域名的全部解析记录
# 用法: _dnspod_all_records <域名>
# 契约: stdout 为 {"RecordList":[...],"RecordCountInfo":{"TotalCount":N}}；失败返回 1 且不污染 stdout
_dnspod_all_records() {
    local domain=$1
    local offset=0 merged='{"RecordList":[],"RecordCountInfo":{"TotalCount":0}}' page total
    while :; do
        if ! page=$(call_tencent_api dnspod DescribeRecordList \
            --Domain "${domain}" --Offset "${offset}" --Limit "${DNSPOD_PAGE_SIZE}" 2>&1); then
            echo "${page}" >&2
            return 1
        fi
        merged=$(jq -c --argjson p "${page}" \
            '.RecordList += ($p.RecordList // []) | .RecordCountInfo.TotalCount = ($p.RecordCountInfo.TotalCount // 0)' <<<"${merged}")
        total=$(jq -r '.RecordCountInfo.TotalCount // 0' <<<"${merged}")
        offset=$((offset + DNSPOD_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done
    echo "${merged}"
}

# 解析记录 ID（已给出直通，否则 fzf 选择），stdout 只有 RecordId
# 用法: rid=$(_dnspod_resolve_record_id <域名> <当前值> <提示语>) || return 1
_dnspod_resolve_record_id() {
    local domain=$1 current=$2 prompt=$3 records
    if ! records=$(_dnspod_all_records "${domain}"); then
        echo "错误：无法获取域名 ${domain} 的解析记录。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "${current}" "${prompt}" "错误：域名 ${domain} 没有解析记录。" \
        "$(jq -r '.RecordList[]? | "\(.RecordId) (\(.Name) \(.Type) \(.Value)) [\(.Status)]"' <<<"${records}")"
}

# 查询单条解析记录（写接口必须回填 Type/Line，不能只传新值）
# 用法: rec=$(_dnspod_record_info <域名> <记录ID>) || return 1
_dnspod_record_info() {
    local domain=$1 record_id=$2 records rec
    if ! records=$(_dnspod_all_records "${domain}"); then
        echo "错误：无法获取域名 ${domain} 的解析记录。请检查您的凭证和权限。" >&2
        return 1
    fi
    rec=$(jq -c --argjson id "${record_id}" '.RecordList[]? | select(.RecordId == $id)' <<<"${records}" | head -1)
    if [ -z "${rec}" ]; then
        echo "错误：域名 ${domain} 下没有记录 ID ${record_id}。" >&2
        return 1
    fi
    echo "${rec}"
}

_DNSPOD_DOMAIN_HEADER="域名\t域名ID\t状态\t记录数\t套餐\tDNS状态"
_DNSPOD_DOMAIN_JQ='.DomainList[]? | [
    .Name,
    (.DomainId | tostring),
    .Status,
    (.RecordCount | tostring),
    (.GradeTitle // .Grade // "-"),
    (if (.DNSStatus // "") == "" then "-" else .DNSStatus end)
] | @tsv'
_DNSPOD_DOMAIN_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-30s  %-10s  %-8s  %-7s  %-10s  %s\n", $1, $2, $3, $4, $5, $6}'
_DNSPOD_DOMAIN_HUMAN_HEADER="域名                           域名ID     状态      记录数   套餐         DNS状态"

_DNSPOD_RECORD_HEADER="记录ID\t主机记录\t类型\t线路\t值\tTTL\t状态"
_DNSPOD_RECORD_JQ='.RecordList[]? | [
    (.RecordId | tostring),
    .Name,
    .Type,
    .Line,
    .Value,
    (.TTL | tostring),
    .Status
] | @tsv'
_DNSPOD_RECORD_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-12s  %-20s  %-6s  %-8s  %-44s  %-7s  %s\n", $1, $2, $3, $4, $5, $6, $7}'
_DNSPOD_RECORD_HUMAN_HEADER="记录ID       主机记录               类型    线路      值                                              TTL      状态"

# ---------- 域名 ----------

dnspod_domain_list() {
    local format=${1:-human} result

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_dnspod_all_domains); then
        echo "错误：无法获取域名列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "dnspod" "get" \
        "${_DNSPOD_DOMAIN_HEADER}" "${_DNSPOD_DOMAIN_JQ}" "${_DNSPOD_DOMAIN_AKW}" \
        "没有找到域名。" \
        "DNSPod 域名（共 $(jq -r '.DomainCountInfo.DomainTotal // 0' <<<"${result}") 个）：" \
        "${_DNSPOD_DOMAIN_HUMAN_HEADER}"
}

# ---------- 解析记录 ----------

dnspod_record_list() {
    local domain_arg=$1 format=${2:-human} domain result

    if is_output_format "${domain_arg}"; then
        format=${domain_arg}
        domain_arg=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    domain=$(_dnspod_resolve_domain "${domain_arg}" "选择要查看解析记录的域名") || return 1
    if ! result=$(_dnspod_all_records "${domain}"); then
        echo "错误：无法获取域名 ${domain} 的解析记录。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "dnspod" "get-record" \
        "${_DNSPOD_RECORD_HEADER}" "${_DNSPOD_RECORD_JQ}" "${_DNSPOD_RECORD_AKW}" \
        "域名 ${domain} 没有解析记录。" \
        "域名 ${domain} 的解析记录（共 $(jq -r '.RecordCountInfo.TotalCount // 0' <<<"${result}") 条）：" \
        "${_DNSPOD_RECORD_HUMAN_HEADER}"
}

dnspod_record_add() {
    local domain=$1 sub_domain=$2 record_type=$3 value=$4 ttl=${5:-600} line=${6:-默认}
    local domain_id

    if [ -z "${domain}" ] || [ -z "${sub_domain}" ] || [ -z "${record_type}" ] || [ -z "${value}" ]; then
        echo "错误：需要域名、主机记录、类型和值。" >&2
        echo "用法：$0 dnspod add-record <域名> <主机记录> <类型> <值> [TTL] [线路]" >&2
        return 1
    fi
    _dnspod_validate_type "${record_type}" || return 1
    case "${ttl}" in
    '' | *[!0-9]*)
        echo "错误：TTL 必须是整数，收到：${ttl}" >&2
        return 1
        ;;
    esac

    domain_id=$(_dnspod_domain_id "${domain}") || return 1

    echo "新增解析记录：${sub_domain}.${domain} ${record_type} ${value}（TTL ${ttl}，线路 ${line}）"
    call_api_logged "dnspod" "add-record" "错误：新增解析记录失败。" -- \
        dnspod CreateRecord \
        --Domain "${domain}" \
        --DomainId "${domain_id}" \
        --SubDomain "${sub_domain}" \
        --RecordType "${record_type}" \
        --RecordLine "${line}" \
        --Value "${value}" \
        --TTL "${ttl}"
}

dnspod_record_set() {
    local domain=$1 record_id=$2 value=$3 ttl=${4:-}
    local rec record_type line domain_id

    if [ -z "${domain}" ] || [ -z "${record_id}" ] || [ -z "${value}" ]; then
        echo "错误：需要域名、记录ID 和新值。" >&2
        echo "用法：$0 dnspod set-record <域名> <记录ID> <值> [TTL]" >&2
        return 1
    fi

    rec=$(_dnspod_record_info "${domain}" "${record_id}") || return 1
    record_type=$(jq -r '.Type' <<<"${rec}")
    line=$(jq -r '.Line' <<<"${rec}")
    ttl=${ttl:-$(jq -r '.TTL' <<<"${rec}")}
    domain_id=$(_dnspod_domain_id "${domain}") || return 1

    echo "修改解析记录：${record_id}（$(jq -r '.Name' <<<"${rec}").${domain} ${record_type} ${line}）"
    echo "  值：$(jq -r '.Value' <<<"${rec}") -> ${value}，TTL ${ttl}"
    call_api_logged "dnspod" "set-record" "错误：修改解析记录失败。" -- \
        dnspod ModifyRecord \
        --Domain "${domain}" \
        --DomainId "${domain_id}" \
        --RecordId "${record_id}" \
        --SubDomain "$(jq -r '.Name' <<<"${rec}")" \
        --RecordType "${record_type}" \
        --RecordLine "${line}" \
        --Value "${value}" \
        --TTL "${ttl}"
}

dnspod_record_delete() {
    local domain=$1 record_id rec

    if [ -z "${domain}" ]; then
        echo "错误：需要提供域名。" >&2
        echo "用法：$0 dnspod del-record <域名> [记录ID]" >&2
        return 1
    fi

    record_id=$(_dnspod_resolve_record_id "${domain}" "${record_id}" "选择要删除的解析记录") || return 1
    rec=$(_dnspod_record_info "${domain}" "${record_id}") || return 1

    confirm_action "删除解析记录 ${record_id}（$(jq -r '.Name' <<<"${rec}").${domain} $(jq -r '.Type' <<<"${rec}") $(jq -r '.Value' <<<"${rec}")）" || return 1

    echo "删除解析记录：${record_id}"
    call_api_del_logged "dnspod" "${record_id}" "DNS记录($(jq -r '.Name' <<<"${rec}").${domain})" \
        "错误：删除解析记录失败。" -- \
        dnspod DeleteRecord \
        --Domain "${domain}" \
        --DomainId "$(_dnspod_domain_id "${domain}")" \
        --RecordId "${record_id}"
}

# 校验记录类型（DNSPod 支持的常用类型集合）
_dnspod_validate_type() {
    case "$1" in
    A | AAAA | CNAME | MX | TXT | NS | SRV | CAA | PTR | SPF) return 0 ;;
    *)
        echo "错误：不支持的记录类型：$1（可选 A/AAAA/CNAME/MX/TXT/NS/SRV/CAA/PTR/SPF）" >&2
        return 1
        ;;
    esac
}
