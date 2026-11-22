#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# EdgeOne（边缘安全加速平台 EO）：站点、加速域名、DNS 记录、缓存刷新/预热

TEO_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_teo_help() {
    echo "EdgeOne (边缘安全加速) 操作："
    echo "  get [format]                              - 列出站点（Zone）"
    echo "  get-detail [<站点ID>] [format]            - 查看站点详情（站点ID可省略，fzf 选择）"
    echo "  add <站点名> [接入类型] [--area <区域>] [--plan-id <套餐ID>]"
    echo "                                            - 创建站点；接入类型 partial(默认)/full/dnsPodAccess/noDomainAccess"
    echo "                                              区域 global/mainland/overseas（默认 overseas）"
    echo "                                              不传 --plan-id 会创建为未激活（init）的站点"
    echo "  set [<站点ID>] [<新站点名>]               - 修改站点名称"
    echo "  del [<站点ID>]                            - 删除站点（需二次确认）"
    echo
    echo "  get-domain [<站点ID>] [format]            - 列出加速域名"
    echo "  add-domain <站点ID> <域名> <源站> [源站类型] - 添加加速域名；源站类型默认 IP_DOMAIN"
    echo "  set-domain <站点ID> <域名> <源站> [源站类型] - 修改加速域名源站"
    echo "  del-domain <站点ID> [域名]                - 删除加速域名（需二次确认）"
    echo "  start-domain <站点ID> <域名...>           - 启用加速域名"
    echo "  stop-domain <站点ID> <域名...>            - 停用加速域名"
    echo
    echo "  get-record [<站点ID>] [format]            - 列出站点 DNS 记录"
    echo "  add-record <站点ID> <主机记录> <类型> <值> [TTL] [线路]"
    echo "  set-record <站点ID> <记录ID> <值> [TTL] [线路]"
    echo "  del-record <站点ID> [记录ID]              - 删除 DNS 记录（需二次确认）"
    echo
    echo "  purge <站点ID> <url|prefix|host|all> <目标...> - 清理缓存（all 不需要目标）"
    echo "  prefetch <站点ID> <URL...>                - 预热 URL 到边缘"
    echo "  get-task [<站点ID>] [format]              - 查看刷新/预热任务"
    echo
    echo "示例："
    echo "  $0 teo get"
    echo "  $0 teo add example.com partial --area overseas"
    echo "  $0 teo get-domain zone-xxxxxxxx"
    echo "  $0 teo add-domain zone-xxxxxxxx static.example.com 203.0.113.10"
    echo "  $0 teo purge zone-xxxxxxxx url https://static.example.com/a.js"
    echo "  $0 teo prefetch zone-xxxxxxxx https://static.example.com/big.zip"
    echo "  $0 teo get-task zone-xxxxxxxx"
    echo
    echo "说明：站点/域名/任务均分页取全量；无参数时用 fzf 选择。"
}

handle_teo_commands() {
    local operation=${1:-get}
    shift || true

    case "${operation}" in
    get) teo_get "$@" ;;
    get-detail) teo_detail "$@" ;;
    add) teo_add "$@" ;;
    set) teo_set "$@" ;;
    del) teo_delete "$@" ;;
    get-domain) teo_domain_get "$@" ;;
    add-domain) teo_domain_add "$@" ;;
    set-domain) teo_domain_set "$@" ;;
    del-domain) teo_domain_delete "$@" ;;
    start-domain) teo_domain_status online "$@" ;;
    stop-domain) teo_domain_status offline "$@" ;;
    get-record) teo_record_get "$@" ;;
    add-record) teo_record_add "$@" ;;
    set-record) teo_record_set "$@" ;;
    del-record) teo_record_delete "$@" ;;
    purge) teo_purge "$@" ;;
    prefetch) teo_prefetch "$@" ;;
    get-task) teo_task_get "$@" ;;
    help | -h | --help) show_teo_help ;;
    *)
        echo "错误：未知的 EdgeOne 操作：${operation}" >&2
        show_teo_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取列表（Offset/Limit + TotalCount），把各页的 <响应键> 合并
# 用法: _teo_list_all <Action> <响应键> [其他参数...]
# 契约: stdout 只有一个合并后的 JSON；失败返回 1 且不污染 stdout
_teo_list_all() {
    local action=$1 key=$2
    shift 2
    local offset=0 page total merged=""

    while :; do
        if ! page=$(call_tencent_api teo "${action}" --Offset "${offset}" --Limit "${TEO_PAGE_SIZE}" "$@" 2>/dev/null); then
            return 1
        fi
        if [ -z "${merged}" ]; then
            merged="${page}"
        else
            merged=$(jq -c --argjson p "${page}" --arg k "${key}" \
                '.[$k] = ((.[$k] // []) + ($p[$k] // [])) | .TotalCount = $p.TotalCount' <<<"${merged}")
        fi
        total=$(jq -r '.TotalCount // 0' <<<"${merged}")
        offset=$((offset + TEO_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done

    echo "${merged}"
}

_teo_zones_all() {
    _teo_list_all DescribeZones Zones
}

# 解析站点 ID（已给出则直通，否则 fzf 选择）
_teo_resolve_zone_id() {
    local current=$1 prompt=$2 zones
    if ! zones=$(_teo_zones_all); then
        echo "错误：无法获取 EdgeOne 站点列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "${current}" "${prompt}" "错误：账号下没有 EdgeOne 站点。" \
        "$(echo "${zones}" | jq -r '.Zones[]? | "\(.ZoneId) (\(.ZoneName // "-")) [\(.Status // "-")]"')"
}

# 站点详情
_teo_zone_info() {
    local zone_id=$1 zones
    if ! zones=$(_teo_zones_all); then
        echo "错误：无法获取 EdgeOne 站点列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    local info
    info=$(echo "${zones}" | jq -c --arg z "${zone_id}" '.Zones[]? | select(.ZoneId == $z)')
    if [ -z "${info}" ]; then
        echo "错误：站点 ${zone_id} 不存在。" >&2
        return 1
    fi
    echo "${info}"
}

# 解析加速域名（在指定站点内若唯一则自动选中）
_teo_resolve_domain() {
    local zone_id=$1 current=$2 prompt=$3 domains
    if ! domains=$(call_tencent_api teo DescribeAccelerationDomains --ZoneId "${zone_id}" --Limit 200 2>/dev/null); then
        echo "错误：无法获取站点 ${zone_id} 的加速域名。" >&2
        return 1
    fi
    resolve_from_candidates "${current}" "${prompt}" "错误：站点 ${zone_id} 下没有加速域名。" \
        "$(echo "${domains}" | jq -r '.AccelerationDomains[]? | "\(.DomainName) [\(.DomainStatus // "-")]"')"
}

# 构造 OriginInfo（源站类型 + 源站地址）
_teo_origin_json() {
    local origin=$1 origin_type=${2:-IP_DOMAIN}
    jq -nc --arg o "${origin}" --arg t "${origin_type}" '{OriginType: $t, Origin: $o}'
}

# ---------- 站点 ----------

teo_get() {
    local format=${1:-human} result
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_teo_zones_all); then
        echo "错误：无法获取 EdgeOne 站点列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "teo" "get" \
        "站点ID\t站点\t接入\t区域\t状态\tCNAME\t创建时间" \
        '.Zones[]? | [.ZoneId, .ZoneName, (.Type // "-"), (.Area // "-"), (.Status // "-"), (.CnameStatus // "-"), ((.CreatedOn // "-")[0:19] | gsub("T"; " "))] | @tsv' \
        'BEGIN {FS="\t"} {printf "%-24s  %-26s  %-12s  %-9s  %-12s  %-9s  %s\n", $1, substr($2,1,24), $3, $4, $5, $6, $7}' \
        "没有找到 EdgeOne 站点。" \
        "EdgeOne 站点（共 $(jq -r '.TotalCount // 0' <<<"${result}") 个）：" \
        '站点ID                   站点                       接入         区域      状态         CNAME     创建时间'
}

teo_detail() {
    local zone_arg=$1 format=${2:-human} zone_id info
    if is_output_format "${zone_arg}"; then
        format=${zone_arg}
        zone_arg=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择要查看的 EdgeOne 站点") || return 1
    info=$(_teo_zone_info "${zone_id}") || return 1

    case "${format}" in
    json) echo "${info}" | jq '.' ;;
    tsv)
        echo -e "站点ID\t站点\t接入\t区域\t状态\tCNAME\t创建时间"
        echo "${info}" | jq -r '[.ZoneId, .ZoneName, (.Type // "-"), (.Area // "-"), (.Status // "-"), (.CnameStatus // "-"), ((.CreatedOn // "-")[0:19] | gsub("T"; " "))] | @tsv'
        ;;
    human)
        echo "${info}" | jq -r '
            "站点ID     : \(.ZoneId)",
            "站点名称   : \(.ZoneName // "-")",
            "接入类型   : \(.Type // "-")",
            "加速区域   : \(.Area // "-")",
            "站点状态   : \(.Status // "-")",
            "展示状态   : \(.ActiveStatus // "-")",
            "CNAME 状态 : \(.CnameStatus // "-")",
            "NS 服务器  : \((.NameServers // []) | join(", ") | if . == "" then "-" else . end)",
            "工作模式   : \((.WorkModeInfos // []) | map("\(.Mode):\(.Switch // "-")") | join(", ") | if . == "" then "-" else . end)",
            "创建时间   : \((.CreatedOn // "-")[0:19] | gsub("T"; " "))",
            "修改时间   : \((.ModifiedOn // "-")[0:19] | gsub("T"; " "))"
        '
        ;;
    esac

    log_result "${profile:-}" "global" "teo" "get-detail" "${info}" "${format}"
}

teo_add() {
    local zone_name plan_id="" area="" zone_type="partial"
    local -a positional=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --plan-id) plan_id=$2; shift ;;
        --area) area=$2; shift ;;
        --*) echo "错误：未知参数：$1" >&2; return 1 ;;
        *) positional+=("$1") ;;
        esac
        shift
    done

    zone_name=${positional[0]:-}
    zone_type=${positional[1]:-partial}
    if [ -z "${zone_name}" ]; then
        echo "错误：需要站点名称（如 example.com）。" >&2
        echo "用法：$0 teo add <站点名> [接入类型] [--area global|mainland|overseas] [--plan-id <套餐ID>]" >&2
        return 1
    fi

    local -a args=(--ZoneName "${zone_name}" --Type "${zone_type}")
    [ -n "${area}" ] && args+=(--Area "${area}")
    [ -n "${plan_id}" ] && args+=(--PlanId "${plan_id}")

    if [ -z "${plan_id}" ]; then
        echo "提示：未指定 --plan-id，站点会创建为 init（未激活、控制台不可见），需再用 BindZoneToPlan 绑定套餐。" >&2
    fi

    echo "创建 EdgeOne 站点：${zone_name}（${zone_type}）"
    call_api_logged "teo" "add" "错误：创建站点失败。" -- teo CreateZone "${args[@]}"
}

teo_set() {
    local zone_arg=$1 new_name=${2:-} zone_id
    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择要改名的 EdgeOne 站点") || return 1
    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的站点名称: " new_name
        if [ -z "${new_name}" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    echo "修改站点名称：${zone_id} -> ${new_name}"
    call_api_logged "teo" "set" "错误：修改站点名称失败。" -- \
        teo ModifyZone --ZoneId "${zone_id}" --ZoneName "${new_name}"
}

teo_delete() {
    local zone_arg=$1 zone_id info zone_name
    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择要删除的 EdgeOne 站点") || return 1
    info=$(_teo_zone_info "${zone_id}") || return 1
    zone_name=$(jq -r '.ZoneName // "-"' <<<"${info}")

    confirm_action "删除站点 ${zone_name}（${zone_id}），站点下加速域名与配置一并失效" || return 1

    echo "删除 EdgeOne 站点：${zone_id}"
    call_api_del_logged "teo" "${zone_id}" "EdgeOne站点(${zone_name})" "错误：删除站点失败。" -- \
        teo DeleteZone --ZoneId "${zone_id}"
}

# ---------- 加速域名 ----------

teo_domain_get() {
    local zone_arg=$1 format=${2:-human} zone_id result
    if is_output_format "${zone_arg}"; then
        format=${zone_arg}
        zone_arg=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    if ! result=$(_teo_list_all DescribeAccelerationDomains AccelerationDomains --ZoneId "${zone_id}"); then
        echo "错误：无法获取站点 ${zone_id} 的加速域名。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "teo" "get-domain" \
        "域名\t状态\tCNAME\t源站\t源站类型\t协议\t创建时间" \
        '.AccelerationDomains[]? | [.DomainName, (.DomainStatus // "-"), (.Cname // "-"), (.OriginDetail.Origin // "-"), (.OriginDetail.OriginType // "-"), (.OriginProtocol // "-"), ((.CreatedOn // "-")[0:19] | gsub("T"; " "))] | @tsv' \
        'BEGIN {FS="\t"} {printf "%-34s  %-10s  %-40s  %-22s  %-12s  %-6s  %s\n", $1, $2, substr($3,1,38), substr($4,1,20), $5, $6, $7}' \
        "站点 ${zone_id} 下没有加速域名。" \
        "EdgeOne 加速域名（共 $(jq -r '.TotalCount // 0' <<<"${result}") 个）：" \
        '域名                               状态       CNAME                                   源站                   源站类型     协议   创建时间'
}

teo_domain_add() {
    local zone_arg=$1 domain=$2 origin=$3 origin_type=${4:-IP_DOMAIN} zone_id origin_json

    if [ -z "${domain}" ] || [ -z "${origin}" ]; then
        echo "错误：需要站点ID、域名和源站。" >&2
        echo "用法：$0 teo add-domain <站点ID> <域名> <源站> [源站类型 IP_DOMAIN|COS|AWS_S3|ORIGIN_GROUP]" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    origin_json=$(_teo_origin_json "${origin}" "${origin_type}")

    echo "添加加速域名：${domain} -> ${origin}（${origin_type}）"
    call_api_logged "teo" "add-domain" "错误：添加加速域名失败。" -- \
        teo CreateAccelerationDomain --ZoneId "${zone_id}" --DomainName "${domain}" --OriginInfo "${origin_json}"
}

teo_domain_set() {
    local zone_arg=$1 domain=$2 origin=$3 origin_type=${4:-IP_DOMAIN} zone_id origin_json

    if [ -z "${domain}" ] || [ -z "${origin}" ]; then
        echo "错误：需要站点ID、域名和新源站。" >&2
        echo "用法：$0 teo set-domain <站点ID> <域名> <源站> [源站类型]" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    origin_json=$(_teo_origin_json "${origin}" "${origin_type}")

    echo "修改加速域名源站：${domain} -> ${origin}（${origin_type}）"
    call_api_logged "teo" "set-domain" "错误：修改加速域名失败。" -- \
        teo ModifyAccelerationDomain --ZoneId "${zone_id}" --DomainName "${domain}" --OriginInfo "${origin_json}"
}

teo_domain_delete() {
    local zone_arg=$1 domain=$2 zone_id names

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    if [ -z "${domain}" ]; then
        domain=$(_teo_resolve_domain "${zone_id}" "" "选择要删除的加速域名") || return 1
    fi

    confirm_action "删除加速域名 ${domain}（站点 ${zone_id}），删除后该域名配置不可恢复" || return 1

    names=$(jq -nc --arg d "${domain}" '[$d]')
    echo "删除加速域名：${domain}"
    call_api_del_logged "teo" "${domain}" "EdgeOne加速域名" "错误：删除加速域名失败。" -- \
        teo DeleteAccelerationDomains --ZoneId "${zone_id}" --DomainNames "${names}"
}

# 启用/停用加速域名
# 用法: _teo_domain_status <online|offline> <站点ID> <域名...>
_teo_domain_status() {
    local status=$1 zone_arg=$2
    shift 2
    local zone_id names

    if [ $# -eq 0 ]; then
        echo "错误：需要至少一个域名。" >&2
        return 1
    fi
    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    names=$(jq -nc '$ARGS.positional' --args "$@")

    local label="启用"
    [ "${status}" = "offline" ] && label="停用"
    echo "${label}加速域名：$*"
    call_api_logged "teo" "set-domain-status" "错误：${label}加速域名失败。" -- \
        teo ModifyAccelerationDomainStatuses --ZoneId "${zone_id}" --DomainNames "${names}" --Status "${status}"
}

# ---------- DNS 记录 ----------

teo_record_get() {
    local zone_arg=$1 format=${2:-human} zone_id result
    if is_output_format "${zone_arg}"; then
        format=${zone_arg}
        zone_arg=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    if ! result=$(_teo_list_all DescribeDnsRecords DnsRecords --ZoneId "${zone_id}"); then
        echo "错误：无法获取站点 ${zone_id} 的 DNS 记录。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "teo" "get-record" \
        "记录ID\t主机记录\t类型\t值\t线路\tTTL\t状态" \
        '.DnsRecords[]? | [.RecordId, .Name, .Type, .Content, (.Location // "-"), (.TTL // "-"), (.Status // "-")] | @tsv' \
        'BEGIN {FS="\t"} {printf "%-14s  %-22s  %-7s  %-34s  %-10s  %-6s  %s\n", $1, substr($2,1,20), $3, substr($4,1,32), $5, $6, $7}' \
        "站点 ${zone_id} 下没有 DNS 记录。" \
        "EdgeOne DNS 记录（共 $(jq -r '.TotalCount // 0' <<<"${result}") 条）：" \
        '记录ID         主机记录               类型     值                                 线路       TTL    状态'
}

teo_record_add() {
    local zone_arg=$1 name=$2 type=$3 content=$4 ttl=${5:-} location=${6:-} zone_id

    if [ -z "${name}" ] || [ -z "${type}" ] || [ -z "${content}" ]; then
        echo "错误：需要站点ID、主机记录、记录类型与值。" >&2
        echo "用法：$0 teo add-record <站点ID> <主机记录> <类型> <值> [TTL] [线路]" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1

    local -a args=(--ZoneId "${zone_id}" --Name "${name}" --Type "${type}" --Content "${content}")
    [ -n "${ttl}" ] && args+=(--TTL "${ttl}")
    [ -n "${location}" ] && args+=(--Location "${location}")

    echo "添加 DNS 记录：${name} ${type} -> ${content}"
    call_api_logged "teo" "add-record" "错误：添加 DNS 记录失败。" -- teo CreateDnsRecord "${args[@]}"
}

# 修改记录：ModifyDnsRecords 需要整条记录，先查出来再改值
teo_record_set() {
    local zone_arg=$1 record_id=$2 content=$3 ttl=${4:-} location=${5:-} zone_id record payload

    if [ -z "${record_id}" ] || [ -z "${content}" ]; then
        echo "错误：需要站点ID、记录ID与新值。" >&2
        echo "用法：$0 teo set-record <站点ID> <记录ID> <值> [TTL] [线路]" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    record=$(call_tencent_api teo DescribeDnsRecords --ZoneId "${zone_id}" --Limit 200 2>/dev/null |
        jq -c --arg r "${record_id}" '.DnsRecords[]? | select(.RecordId == $r)')
    if [ -z "${record}" ]; then
        echo "错误：站点 ${zone_id} 下找不到记录 ${record_id}。" >&2
        return 1
    fi

    payload=$(echo "${record}" | jq -c \
        --arg c "${content}" --arg ttl "${ttl}" --arg loc "${location}" \
        '{ZoneId, RecordId, Name, Type, Content: $c}
         + (if $ttl == "" then {TTL} else {TTL: ($ttl | tonumber)} end)
         + (if $loc == "" then {} else {Location: $loc} end)')

    echo "修改 DNS 记录 ${record_id} -> ${content}"
    call_api_logged "teo" "set-record" "错误：修改 DNS 记录失败。" -- \
        teo ModifyDnsRecords --ZoneId "${zone_id}" --DnsRecords "$(jq -nc --argjson r "${payload}" '[$r]')"
}

teo_record_delete() {
    local zone_arg=$1 record_id=$2 zone_id ids

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    if [ -z "${record_id}" ]; then
        record_id=$(resolve_resource_id "" "选择要删除的 DNS 记录" "错误：站点下没有 DNS 记录。" \
            '.DnsRecords[]? | "\(.RecordId) (\(.Name) \(.Type))"' -- \
            teo DescribeDnsRecords --ZoneId "${zone_id}" --Limit 200) || return 1
    fi

    confirm_action "删除 DNS 记录 ${record_id}（站点 ${zone_id}）" || return 1

    ids=$(jq -nc --arg r "${record_id}" '[$r]')
    echo "删除 DNS 记录：${record_id}"
    call_api_del_logged "teo" "${record_id}" "EdgeOne DNS记录" "错误：删除 DNS 记录失败。" -- \
        teo DeleteDnsRecords --ZoneId "${zone_id}" --RecordIds "${ids}"
}

# ---------- 缓存 ----------

# 清理缓存；类型映射：url->purge_url，prefix->purge_prefix，host->purge_host，all->purge_all
teo_purge() {
    local zone_arg=$1 kind=$2
    shift 2 || true
    local zone_id purge_type targets method=""

    if [ -z "${kind}" ]; then
        echo "错误：需要缓存清理类型与目标。" >&2
        echo "用法：$0 teo purge <站点ID> <url|prefix|host|all> <目标...> [--method invalidate|delete]" >&2
        return 1
    fi

    local -a positional=()
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --method) method=$2; shift ;;
        --*) echo "错误：未知参数：$1" >&2; return 1 ;;
        *) positional+=("$1") ;;
        esac
        shift
    done
    targets=("${positional[@]}")

    case "${kind}" in
    url) purge_type="purge_url" ;;
    prefix) purge_type="purge_prefix" ;;
    host) purge_type="purge_host" ;;
    all) purge_type="purge_all" ;;
    *)
        echo "错误：未知清理类型：${kind}（可选 url/prefix/host/all）。" >&2
        return 1
        ;;
    esac

    if [ "${purge_type}" != "purge_all" ] && [ ${#targets[@]} -eq 0 ]; then
        echo "错误：${kind} 类型需要至少一个目标。" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1

    local -a args=(--ZoneId "${zone_id}" --Type "${purge_type}")
    [ -n "${method}" ] && args+=(--Method "${method}")
    [ ${#targets[@]} -gt 0 ] && args+=(--Targets "$(jq -nc '$ARGS.positional' --args "${targets[@]}")")

    echo "提交缓存清理任务：${purge_type}（站点 ${zone_id}）"
    call_api_logged "teo" "purge" "错误：提交缓存清理任务失败。" -- teo CreatePurgeTask "${args[@]}"
}

teo_prefetch() {
    local zone_arg=$1
    shift || true
    local zone_id urls

    if [ $# -eq 0 ]; then
        echo "错误：需要至少一个 URL。" >&2
        echo "用法：$0 teo prefetch <站点ID> <URL...>" >&2
        return 1
    fi

    urls=$(jq -nc '$ARGS.positional' --args "$@")
    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1

    echo "提交预热任务：$# 个 URL（站点 ${zone_id}）"
    call_api_logged "teo" "prefetch" "错误：提交预热任务失败。" -- \
        teo CreatePrefetchTask --ZoneId "${zone_id}" --Targets "${urls}"
}

# 刷新/预热任务合并展示
teo_task_get() {
    local zone_arg=$1 format=${2:-human} zone_id purge prefetch merged
    if is_output_format "${zone_arg}"; then
        format=${zone_arg}
        zone_arg=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    zone_id=$(_teo_resolve_zone_id "${zone_arg}" "选择 EdgeOne 站点") || return 1
    if ! purge=$(_teo_list_all DescribePurgeTasks Tasks --ZoneId "${zone_id}"); then
        echo "错误：无法获取刷新任务。" >&2
        return 1
    fi
    if ! prefetch=$(_teo_list_all DescribePrefetchTasks Tasks --ZoneId "${zone_id}"); then
        echo "错误：无法获取预热任务。" >&2
        return 1
    fi

    merged=$(jq -c -n --argjson p "${purge}" --argjson f "${prefetch}" '
        {Tasks: (([$p.Tasks[]? | . + {TaskKind: "purge"}]
                 + [$f.Tasks[]? | . + {TaskKind: "prefetch"}])
                | sort_by(.CreateTime // "") | reverse),
         TotalCount: (($p.TotalCount // 0) + ($f.TotalCount // 0))}')

    format_output "${merged}" "${format}" "teo" "get-task" \
        "类型\t任务ID\t目标\t状态\t创建时间" \
        '.Tasks[]? | [.TaskKind, .JobId, ((.Target // "-")[0:70]), (.Status // "-"), ((.CreateTime // "-")[0:19] | gsub("T"; " "))] | @tsv' \
        'BEGIN {FS="\t"} {printf "%-9s  %-22s  %-70s  %-10s  %s\n", $1, $2, $3, $4, $5}' \
        "站点 ${zone_id} 下没有刷新/预热任务。" \
        "EdgeOne 刷新/预热任务（共 $(jq -r '.TotalCount' <<<"${merged}") 个）：" \
        '类型       任务ID                   目标                                                                     状态       创建时间'
}
