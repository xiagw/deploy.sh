#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# CDN（内容分发网络）：加速域名管理、刷新预热、访问日志下载链接

CDN_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_cdn_help() {
    echo "CDN (内容分发网络) 操作："
    echo "  get [format]                       - 列出加速域名（json/tsv/human）"
    echo "  add <域名> <源站地址> [业务类型]    - 添加加速域名；业务类型 web/download/media，默认 web"
    echo "  del [域名]                         - 删除加速域名（不传域名则 fzf 选择）"
    echo "  get-detail [域名] [format]         - 查看域名详细配置（DescribeDomainsConfig）"
    echo "  set <域名> <配置路径> <值>          - 修改单个配置项（ModifyDomainConfig），如 Https.Switch on"
    echo "  start [域名]                       - 启用加速域名"
    echo "  stop [域名]                        - 停用加速域名"
    echo "  refresh <URL...>                   - URL 刷新（PurgeUrlsCache）"
    echo "  prefetch <URL...>                  - URL 预热（PushUrlsCache）"
    echo "  logs [域名] [天数] [format]         - 访问日志下载链接，默认最近 1 天（北京时间）"
    echo
    echo "示例："
    echo "  $0 cdn get"
    echo "  $0 cdn get json | jq '.Domains[].Domain'"
    echo "  $0 cdn add static.example.com origin.example.com web"
    echo "  $0 cdn add img.example.com 203.0.113.10"
    echo "  $0 cdn get-detail static.example.com"
    echo "  $0 cdn set static.example.com Https.Switch on"
    echo "  $0 cdn stop static.example.com"
    echo "  $0 cdn refresh https://static.example.com/a.js https://static.example.com/b.css"
    echo "  $0 cdn prefetch https://static.example.com/big.zip"
    echo "  $0 cdn logs static.example.com 7"
    echo
    echo "注意：域名参数不传时用 fzf 交互选择；logs 的天数为 1-30，仅支持最近 30 天。"
}

handle_cdn_commands() {
    local operation=${1:-get}
    shift

    case "${operation}" in
    get) cdn_list "$@" ;;
    add) cdn_add "$@" ;;
    del) cdn_delete "$@" ;;
    get-detail) cdn_detail "$@" ;;
    set) cdn_update "$@" ;;
    start) cdn_start "$@" ;;
    stop) cdn_stop "$@" ;;
    refresh) cdn_refresh "$@" ;;
    prefetch) cdn_prefetch "$@" ;;
    logs) cdn_logs "$@" ;;
    help | -h | --help) show_cdn_help ;;
    *)
        echo "错误：未知的 CDN 操作：${operation}" >&2
        show_cdn_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量域名（DescribeDomains 单页上限 1000，这里按 100 翻页）
# 契约: stdout 为 {"Domains":[...],"TotalNumber":N}；失败返回 1 且不污染 stdout
_cdn_all_domains() {
    local offset=0 merged='{"Domains":[],"TotalNumber":0}' page total
    while :; do
        if ! page=$(call_tencent_api cdn DescribeDomains --Offset "${offset}" --Limit "${CDN_PAGE_SIZE}" 2>&1); then
            echo "${page}" >&2
            return 1
        fi
        merged=$(jq -c --argjson p "${page}" \
            '.Domains += ($p.Domains // []) | .TotalNumber = ($p.TotalNumber // 0)' <<<"${merged}")
        total=$(jq -r '.TotalNumber // 0' <<<"${merged}")
        offset=$((offset + CDN_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done
    echo "${merged}"
}

# 解析域名（已给出直通，否则 fzf 选择），stdout 只有域名
# 说明: 选择列表走单次调用（Limit 1000 为接口上限），get 列表才做全量翻页
# 用法: domain=$(_cdn_resolve_domain <当前值> <提示语>) || return 1
_cdn_resolve_domain() {
    resolve_resource_id "$1" "${2:-选择 CDN 域名}" "错误：没有找到 CDN 域名。" \
        '.Domains[]? | "\(.Domain) (\(.Status) \(.ServiceType))"' \
        -- cdn DescribeDomains --Offset 0 --Limit 1000
}

# 查询单个域名的配置详情
# 用法: cfg=$(_cdn_domain_config <域名>) || return 1
_cdn_domain_config() {
    local domain=$1 filters result
    filters=$(jq -nc --arg d "${domain}" '[{Name: "domain", Value: [$d]}]')
    if ! result=$(call_tencent_api cdn DescribeDomainsConfig \
        --Offset 0 --Limit 1 --Filters "${filters}" 2>/dev/null); then
        echo "错误：无法获取域名 ${domain} 的配置。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '.TotalNumber // 0' <<<"${result}")" = "0" ]; then
        echo "错误：CDN 域名 ${domain} 不存在。" >&2
        return 1
    fi
    jq -c '.Domains[0]' <<<"${result}"
}

# 源站类型：IPv4 字面量走 ip，其余按域名
_cdn_origin_type() {
    if [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        echo "ip"
    else
        echo "domain"
    fi
}

# 北京时(UTC+8)的 N 天前日期，格式 YYYY-MM-DD
# 说明: CDN 日志包文件名与 API 的 StartTime/EndTime 同为北京时间（返回示例 LogName 2019090423
#       对应 StartTime 2019-09-04 23:00:00），故不做 UTC 偏移；固定 TZ 避免本机时区影响
_cdn_day_ago() {
    local days=$1
    if TZ=Asia/Shanghai date -v-"${days}"d +%F >/dev/null 2>&1; then
        TZ=Asia/Shanghai date -v-"${days}"d +%F
    else
        TZ=Asia/Shanghai date -d "${days} days ago" +%F
    fi
}

# 分页拉取域名某个时间段的日志清单
# 用法: _cdn_all_logs <域名> <开始时间> <结束时间>
# 契约: stdout 为 {"DomainLogs":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
_cdn_all_logs() {
    local domain=$1 start_time=$2 end_time=$3
    local offset=0 merged='{"DomainLogs":[],"TotalCount":0}' page total
    while :; do
        if ! page=$(call_tencent_api cdn DescribeCdnDomainLogs \
            --Domain "${domain}" --StartTime "${start_time}" --EndTime "${end_time}" \
            --Offset "${offset}" --Limit "${CDN_PAGE_SIZE}" 2>&1); then
            echo "${page}" >&2
            return 1
        fi
        merged=$(jq -c --argjson p "${page}" \
            '.DomainLogs += ($p.DomainLogs // []) | .TotalCount = ($p.TotalCount // 0)' <<<"${merged}")
        total=$(jq -r '.TotalCount // 0' <<<"${merged}")
        offset=$((offset + CDN_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done
    echo "${merged}"
}

_CDN_LIST_HEADER="域名\t状态\tCNAME\t业务类型\t创建时间"
_CDN_LIST_JQ='.Domains[]? | [.Domain, .Status, (if (.Cname // "") == "" then "-" else .Cname end), .ServiceType, .CreateTime] | @tsv'
_CDN_LIST_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-34s  %-9s  %-44s  %-9s  %s\n", $1, $2, $3, $4, $5}'
_CDN_LIST_HUMAN_HEADER="域名                               状态       CNAME                                        业务类型   创建时间"

# ---------- 域名 ----------

cdn_list() {
    local format=${1:-human} result

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_cdn_all_domains); then
        echo "错误：无法获取 CDN 域名列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "cdn" "get" \
        "${_CDN_LIST_HEADER}" "${_CDN_LIST_JQ}" "${_CDN_LIST_AKW}" \
        "没有找到 CDN 域名。" \
        "CDN 加速域名（共 $(jq -r '.TotalNumber // 0' <<<"${result}") 个）：" \
        "${_CDN_LIST_HUMAN_HEADER}"
}

cdn_add() {
    local domain=$1 origin=$2 service_type=${3:-web}
    local origin_type origin_json

    if [ -z "${domain}" ] || [ -z "${origin}" ]; then
        echo "错误：需要提供域名和源站地址。" >&2
        echo "用法：$0 cdn add <域名> <源站地址> [web|download|media]" >&2
        return 1
    fi
    case "${service_type}" in
    web | download | media) ;;
    *)
        echo "错误：业务类型只能是 web/download/media，收到：${service_type}" >&2
        return 1
        ;;
    esac

    origin_type=$(_cdn_origin_type "${origin}")
    origin_json=$(jq -nc --arg o "${origin}" --arg t "${origin_type}" \
        '{Origins: [$o], OriginType: $t}')

    echo "添加 CDN 加速域名：${domain}（源站 ${origin}，类型 ${origin_type}，业务 ${service_type}）"
    call_api_logged "cdn" "add" "错误：添加加速域名 ${domain} 失败。" -- \
        cdn AddCdnDomain \
        --Domain "${domain}" \
        --ServiceType "${service_type}" \
        --Origin "${origin_json}"
}

cdn_delete() {
    local domain
    domain=$(_cdn_resolve_domain "$1" "选择要删除的 CDN 域名") || return 1

    confirm_action "删除 CDN 加速域名 ${domain}，删除后该域名立即停止加速且不可恢复" || return 1

    echo "删除 CDN 加速域名：${domain}"
    call_api_del_logged "cdn" "${domain}" "CDN域名" "错误：删除加速域名 ${domain} 失败。" -- \
        cdn DeleteCdnDomain --Domain "${domain}"
}

cdn_start() {
    local domain
    domain=$(_cdn_resolve_domain "$1" "选择要启用的 CDN 域名") || return 1

    echo "启用 CDN 加速域名：${domain}"
    call_api_logged "cdn" "start" "错误：启用加速域名 ${domain} 失败。" -- \
        cdn StartCdnDomain --Domain "${domain}"
}

cdn_stop() {
    local domain
    domain=$(_cdn_resolve_domain "$1" "选择要停用的 CDN 域名") || return 1

    echo "停用 CDN 加速域名：${domain}"
    call_api_logged "cdn" "stop" "错误：停用加速域名 ${domain} 失败。" -- \
        cdn StopCdnDomain --Domain "${domain}"
}

cdn_detail() {
    local domain_arg=$1 format=${2:-human} domain cfg

    if is_output_format "${domain_arg}"; then
        format=${domain_arg}
        domain_arg=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    domain=$(_cdn_resolve_domain "${domain_arg}" "选择要查看配置的 CDN 域名") || return 1
    cfg=$(_cdn_domain_config "${domain}") || return 1

    case "${format}" in
    json) echo "${cfg}" | jq '.' ;;
    tsv)
        echo "${cfg}" | jq -r '
            "域名\t\(.Domain)",
            "状态\t\(.Status)",
            "CNAME\t\(.Cname // "-")",
            "业务类型\t\(.ServiceType)",
            "加速区域\t\(.Area // "-")",
            "源站\t\((.Origin.Origins // []) | join(", "))",
            "源站类型\t\(.Origin.OriginType // "-")",
            "回源协议\t\(.Origin.OriginPullProtocol // "-")",
            "HTTPS\t\(.Https.Switch // "-")",
            "证书ID\t\(.Https.CertInfo.CertId // "-")",
            "强制跳转\t\(.ForceRedirect.Switch // "-")",
            "IPv6\t\(.Ipv6.Switch // "-")",
            "QUIC\t\(.Quic.Switch // "-")",
            "创建时间\t\(.CreateTime // "-")",
            "更新时间\t\(.UpdateTime // "-")"
        '
        ;;
    human)
        echo "CDN 域名配置：${domain}"
        echo "${cfg}" | jq -r '
            "  状态      : \(.Status // "-")",
            "  CNAME     : \(.Cname // "-")",
            "  业务类型  : \(.ServiceType // "-")   加速区域: \(.Area // "-")",
            "  源站      : \((.Origin.Origins // []) | join(", ")) [\(.Origin.OriginType // "-")]",
            "  回源协议  : \(.Origin.OriginPullProtocol // "-")",
            "  HTTPS     : \(.Https.Switch // "-")\(if (.Https.CertInfo.CertId // "") == "" then "" else "  证书: \(.Https.CertInfo.CertId)" end)",
            "  强制跳转  : \(.ForceRedirect.Switch // "-")",
            "  IPv6/QUIC : \(.Ipv6.Switch // "-") / \(.Quic.Switch // "-")",
            "  创建时间  : \(.CreateTime // "-")",
            "  更新时间  : \(.UpdateTime // "-")"
        '
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "cdn" "get-detail" "${cfg}" "${format}"
}

# ---------- 刷新 / 预热 ----------

# 校验 URL 列表非空且为 http(s) 绝对地址
_cdn_validate_urls() {
    local url
    for url in "$@"; do
        if [[ ! "${url}" =~ ^https?://[^[:space:]]+$ ]]; then
            echo "错误：URL 必须以 http:// 或 https:// 开头：${url}" >&2
            return 1
        fi
    done
}

cdn_refresh() {
    local urls_json
    if [ $# -eq 0 ]; then
        echo "错误：需要提供至少一个 URL。" >&2
        echo "用法：$0 cdn refresh <URL...>" >&2
        return 1
    fi
    _cdn_validate_urls "$@" || return 1

    urls_json=$(jq -nc '$ARGS.positional' --args "$@")
    echo "刷新 CDN 缓存（$# 个 URL）："
    call_api_logged "cdn" "refresh" "错误：URL 刷新失败。" -- \
        cdn PurgeUrlsCache --Urls "${urls_json}"
}

cdn_prefetch() {
    local urls_json
    if [ $# -eq 0 ]; then
        echo "错误：需要提供至少一个 URL。" >&2
        echo "用法：$0 cdn prefetch <URL...>" >&2
        return 1
    fi
    _cdn_validate_urls "$@" || return 1

    urls_json=$(jq -nc '$ARGS.positional' --args "$@")
    echo "预热 CDN 内容（$# 个 URL）："
    call_api_logged "cdn" "prefetch" "错误：URL 预热失败。" -- \
        cdn PushUrlsCache --Urls "${urls_json}"
}

# ---------- 日志 ----------

cdn_logs() {
    local domain_arg=$1 days=${2:-1} format=${3:-human}
    local domain start_day end_day result

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    case "${days}" in
    '' | *[!0-9]*)
        echo "错误：天数必须是 1-30 的整数，收到：${days}" >&2
        return 1
        ;;
    esac
    if [ "${days}" -lt 1 ] || [ "${days}" -gt 30 ]; then
        echo "错误：天数必须在 1-30 之间（接口仅保留最近 30 天日志）。" >&2
        return 1
    fi

    domain=$(_cdn_resolve_domain "${domain_arg}" "选择要查日志的 CDN 域名") || return 1

    start_day=$(_cdn_day_ago "${days}")
    end_day=$(_cdn_day_ago "$((days - 1))")

    echo "CDN 访问日志：${domain}，${start_day} ~ ${end_day}（北京时间）" >&2
    if ! result=$(_cdn_all_logs "${domain}" "${start_day} 00:00:00" "${end_day} 23:59:59"); then
        echo "错误：获取访问日志清单失败。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "cdn" "logs" \
        "开始时间\t结束时间\t文件名\t大小(字节)\t区域\t下载链接" \
        '.DomainLogs[]? | [.StartTime, .EndTime, .LogName, (.FileSize // 0), (.Area // "-"), .LogPath] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-20s  %-20s  %-40s  %-12s  %-9s  %s\n", $1, $2, $3, $4, $5, $6}' \
        "该时间段没有访问日志。" \
        "访问日志包（共 $(jq -r '.TotalCount // 0' <<<"${result}") 个，链接 1 天内有效）：" \
        "开始时间             结束时间             文件名                                   大小(字节)   区域      下载链接"
}

# 修改单个配置项（ModifyDomainConfig 的 Route + Value 形式）
# 用法: set <域名> <配置路径> <值>
# 要点: Value 必须是 JSON，且固定包一层 {"update": ...}；纯量文本自动当字符串
cdn_update() {
    local domain_arg=$1 route=$2 value=$3
    local domain value_json

    if [ -z "${route}" ] || [ -z "${value}" ]; then
        echo "错误：需要域名、配置路径与值。" >&2
        echo "用法：$0 cdn set <域名> <配置路径> <值>" >&2
        echo "示例：$0 cdn set static.example.com Https.Switch on" >&2
        echo "      配置路径见 https://cloud.tencent.com/document/product/228/41116" >&2
        return 1
    fi

    domain=$(_cdn_resolve_domain "${domain_arg}" "选择要修改配置的 CDN 域名") || return 1

    # 能解析为 JSON 就按原类型传，否则当字符串（on/off 等）
    if printf '%s' "${value}" | jq -e . >/dev/null 2>&1; then
        value_json=$(jq -nc --argjson v "${value}" '{update: $v}')
    else
        value_json=$(jq -nc --arg v "${value}" '{update: $v}')
    fi

    confirm_action "修改 ${domain} 的配置 ${route} -> ${value}" || return 1
    call_api_logged "cdn" "set" "错误：修改域名配置失败。" -- \
        cdn ModifyDomainConfig --Domain "${domain}" --Route "${route}" --Value "${value_json}"
}
