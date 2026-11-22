#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# SSL 证书（腾讯云 SSL）：证书列表、申请、上传、删除、部署

SSL_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_ssl_help() {
    echo "SSL (SSL 证书) 操作："
    echo "  get [format]                       - 列出证书（json/tsv/human）"
    echo "  get-detail [证书ID] [format]        - 查看证书详情（不传证书ID则 fzf 选择）"
    echo "  add <域名...>                      - 申请免费 DV 证书（DNS_AUTO 验证，域名需托管在 DNSPod）"
    echo "  set [<证书ID>] [<新别名>]          - 修改证书备注名（ModifyCertificateAlias）"
    echo "  upload <证书文件> <私钥文件> [别名]  - 上传证书（PEM 原文，无需 base64）"
    echo "  del [证书ID]                       - 删除证书（需确认）"
    echo "  deploy [证书ID] <资源类型> <资源ID>  - 部署证书；资源类型 clb/cdn/waf/live/vod/teo 等"
    echo
    echo "示例："
    echo "  $0 ssl get"
    echo "  $0 ssl get json | jq '.Certificates[].CertificateId'"
    echo "  $0 ssl get-detail Ls5xG3k6"
    echo "  $0 ssl add example.com"
    echo "  $0 ssl add example.com www.example.com"
    echo "  $0 ssl upload ./fullchain.pem ./privkey.pem example-20261121"
    echo "  $0 ssl deploy Ls5xG3k6 cdn static.example.com"
    echo "  $0 ssl deploy Ls5xG3k6 clb lb-pk278gkq|lbl-2yju432e"
    echo
    echo "注意：资源ID 格式按资源类型不同，cdn 传域名（自动补 |on），clb 传「负载均衡ID|监听器ID」，"
    echo "      SNI 监听器需到「负载均衡ID|监听器ID|域名」。证书ID 不传时用 fzf 选择。"
}

handle_ssl_commands() {
    local operation=${1:-get}
    shift

    case "${operation}" in
    get) ssl_list "$@" ;;
    get-detail) ssl_detail "$@" ;;
    add) ssl_add "$@" ;;
    set) ssl_set "$@" ;;
    upload) ssl_upload "$@" ;;
    del) ssl_delete "$@" ;;
    deploy) ssl_deploy "$@" ;;
    help | -h | --help) show_ssl_help ;;
    *)
        echo "错误：未知的 SSL 操作：${operation}" >&2
        show_ssl_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量证书（DescribeCertificates 单页上限 1000，这里按 100 翻页）
# 契约: stdout 为 {"Certificates":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
_ssl_all_certs() {
    local offset=0 merged='{"Certificates":[],"TotalCount":0}' page total
    while :; do
        if ! page=$(call_tencent_api ssl DescribeCertificates --Offset "${offset}" --Limit "${SSL_PAGE_SIZE}" 2>&1); then
            echo "${page}" >&2
            return 1
        fi
        merged=$(jq -c --argjson p "${page}" \
            '.Certificates += ($p.Certificates // []) | .TotalCount = ($p.TotalCount // 0)' <<<"${merged}")
        total=$(jq -r '.TotalCount // 0' <<<"${merged}")
        offset=$((offset + SSL_PAGE_SIZE))
        [ "${offset}" -ge "${total}" ] && break
    done
    echo "${merged}"
}

# 解析证书 ID（已给出直通，否则 fzf 选择），stdout 只有 CertificateId
# 说明: 选择列表走单次调用（Limit 1000 为接口上限），get 列表才做全量翻页
# 用法: id=$(_ssl_resolve_cert_id <当前值> <提示语>) || return 1
_ssl_resolve_cert_id() {
    resolve_resource_id "$1" "${2:-选择证书}" "错误：没有找到证书。" \
        '.Certificates[]? | "\(.CertificateId) (\(if (.Domain // "") == "" then ((.CertSANs // [])[0] // "无域名") else .Domain end)) [\(.StatusName // .Status)]"' \
        -- ssl DescribeCertificates --Offset 0 --Limit 1000
}

# 查询单个证书详情
# 用法: info=$(_ssl_cert_info <证书ID>) || return 1
_ssl_cert_info() {
    local cert_id=$1 result
    if ! result=$(call_tencent_api ssl DescribeCertificate --CertificateId "${cert_id}" 2>/dev/null); then
        echo "错误：无法获取证书 ${cert_id} 的详情。请检查您的凭证和权限。" >&2
        return 1
    fi
    echo "${result}" | jq -c '.'
}

_SSL_LIST_HEADER="证书ID\t域名\t状态\t到期时间\t来源"
_SSL_LIST_JQ='.Certificates[]? | [
    .CertificateId,
    (if (.Domain // "") == "" then ((.CertSANs // [])[0] // "-") else .Domain end),
    (.StatusName // (.Status | tostring)),
    (if (.CertEndTime // "") == "" then "-" else .CertEndTime end),
    (.From // "-")
] | @tsv'
_SSL_LIST_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-12s  %-38s  %-22s  %-20s  %s\n", $1, $2, $3, $4, $5}'
_SSL_LIST_HUMAN_HEADER="证书ID       域名                                   状态                   到期时间             来源"

# ---------- 证书 ----------

ssl_list() {
    local format=${1:-human} result

    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_ssl_all_certs); then
        echo "错误：无法获取证书列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "${result}" "${format}" "ssl" "get" \
        "${_SSL_LIST_HEADER}" "${_SSL_LIST_JQ}" "${_SSL_LIST_AKW}" \
        "没有找到证书。" \
        "SSL 证书（共 $(jq -r '.TotalCount // 0' <<<"${result}") 张）：" \
        "${_SSL_LIST_HUMAN_HEADER}"
}

ssl_detail() {
    local cert_arg=$1 format=${2:-human} cert_id info

    if is_output_format "${cert_arg}"; then
        format=${cert_arg}
        cert_arg=""
    fi
    if ! is_output_format "${format}"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    cert_id=$(_ssl_resolve_cert_id "${cert_arg}" "选择要查看的证书") || return 1
    info=$(_ssl_cert_info "${cert_id}") || return 1

    case "${format}" in
    json) echo "${info}" | jq '.' ;;
    tsv)
        echo "${info}" | jq -r '
            "证书ID\t\(.CertificateId)",
            "备注\t\(if (.Alias // "") == "" then "-" else .Alias end)",
            "域名\t\(if (.Domain // "") == "" then "-" else .Domain end)",
            "附加域名\t\((.CertSANs // []) | join(", ") | if . == "" then "-" else . end)",
            "状态\t\(.StatusName // (.Status | tostring))",
            "类型\t\(.CertificateType // "-")",
            "产品\t\(.ProductZhName // "-")",
            "来源\t\(.From // "-")",
            "签发时间\t\(if (.CertBeginTime // "") == "" then "-" else .CertBeginTime end)",
            "到期时间\t\(if (.CertEndTime // "") == "" then "-" else .CertEndTime end)",
            "可部署\t\(.Deployable // false)"
        '
        ;;
    human)
        echo "证书详情：${cert_id}"
        echo "${info}" | jq -r '
            "  备注      : \(if (.Alias // "") == "" then "-" else .Alias end)",
            "  域名      : \(if (.Domain // "") == "" then "-" else .Domain end)",
            "  附加域名  : \((.CertSANs // []) | join(", ") | if . == "" then "-" else . end)",
            "  状态      : \(.StatusName // (.Status | tostring))",
            "  类型/产品 : \(.CertificateType // "-") / \(.ProductZhName // "-")",
            "  来源      : \(.From // "-")",
            "  签发时间  : \(if (.CertBeginTime // "") == "" then "-" else .CertBeginTime end)",
            "  到期时间  : \(if (.CertEndTime // "") == "" then "-" else .CertEndTime end)",
            "  可部署    : \(.Deployable // false)",
            "  部署资源  : \((.BoundResource // []) | if length == 0 then "-" else join(", ") end)"
        '
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "ssl" "get-detail" "${info}" "${format}"
}

ssl_add() {
    local domain
    if [ $# -eq 0 ]; then
        echo "错误：需要提供至少一个域名。" >&2
        echo "用法：$0 ssl add <域名...>" >&2
        return 1
    fi

    for domain in "$@"; do
        echo "申请免费 DV 证书：${domain}（DNS_AUTO 验证，需在 DNSPod 托管同账号域名）"
        # 免费证书固定 PackageType=83（TrustAsia C1 DV Free），有效期 3 个月
        call_api_logged "ssl" "add" "错误：申请证书 ${domain} 失败。" -- \
            ssl ApplyCertificate \
            --DvAuthMethod DNS_AUTO \
            --DomainName "${domain}" \
            --PackageType 83 \
            --ValidityPeriod 3 \
            --Alias "${domain}" || return 1
    done
}

ssl_upload() {
    local cert_file=$1 key_file=$2 alias_name=$3
    local cert_content key_content

    if [ -z "${cert_file}" ] || [ -z "${key_file}" ]; then
        echo "错误：需要提供证书文件和私钥文件。" >&2
        echo "用法：$0 ssl upload <证书文件> <私钥文件> [别名]" >&2
        return 1
    fi
    if [ ! -f "${cert_file}" ]; then
        echo "错误：证书文件不存在：${cert_file}" >&2
        return 1
    fi
    if [ ! -f "${key_file}" ]; then
        echo "错误：私钥文件不存在：${key_file}" >&2
        return 1
    fi

    cert_content=$(cat "${cert_file}")
    key_content=$(cat "${key_file}")
    if [[ "${cert_content}" != *"-----BEGIN CERTIFICATE-----"* ]]; then
        echo "错误：${cert_file} 不是 PEM 证书（缺少 BEGIN CERTIFICATE）。" >&2
        return 1
    fi
    if [[ "${key_content}" != *"PRIVATE KEY-----"* ]]; then
        echo "错误：${key_file} 不是 PEM 私钥（缺少 PRIVATE KEY）。" >&2
        return 1
    fi

    echo "上传证书：${cert_file} + ${key_file}${alias_name:+（别名 ${alias_name}）}"

    local -a api_args=(ssl UploadCertificate
        --CertificatePublicKey "${cert_content}"
        --CertificatePrivateKey "${key_content}"
        --CertificateType SVR)
    [ -n "${alias_name}" ] && api_args+=(--Alias "${alias_name}")

    # CertificatePublicKey/CertificatePrivateKey 直接收 PEM 原文，传 base64 会报格式错误
    call_api_logged "ssl" "upload" "错误：上传证书失败。" -- "${api_args[@]}"
}

ssl_delete() {
    local cert_id
    cert_id=$(_ssl_resolve_cert_id "$1" "选择要删除的证书") || return 1

    confirm_action "删除证书 ${cert_id}，已部署到 CDN/CLB 的资源将失去该证书" || return 1

    echo "删除证书：${cert_id}"
    call_api_del_logged "ssl" "${cert_id}" "SSL证书" "错误：删除证书 ${cert_id} 失败。" -- \
        ssl DeleteCertificate --CertificateId "${cert_id}"
}

ssl_deploy() {
    local cert_arg=$1 resource_type=$2 resource_id=$3
    local cert_id instance_json

    # 省略证书ID时参数会左移一位：deploy <类型> <资源ID>
    if [ -n "${resource_type}" ] && [ -z "${resource_id}" ]; then
        resource_id=${resource_type}
        resource_type=${cert_arg}
        cert_arg=""
    fi

    if [ -z "${resource_type}" ] || [ -z "${resource_id}" ]; then
        echo "错误：需要提供资源类型和资源 ID。" >&2
        echo "用法：$0 ssl deploy [证书ID] <资源类型> <资源ID>" >&2
        return 1
    fi

    cert_id=$(_ssl_resolve_cert_id "${cert_arg}" "选择要部署的证书") || return 1

    resource_type=$(echo "${resource_type}" | tr '[:upper:]' '[:lower:]')
    # cdn 的 InstanceIdList 格式是「域名|HTTPS计费开关」，只给域名时默认补 |on
    if [ "${resource_type}" = "cdn" ] && [[ "${resource_id}" != *"|"* ]]; then
        resource_id="${resource_id}|on"
    fi

    instance_json=$(jq -nc --arg i "${resource_id}" '[$i]')

    confirm_action "把证书 ${cert_id} 部署到 ${resource_type} 资源 ${resource_id}" || return 1

    echo "部署证书：${cert_id} -> ${resource_type} ${resource_id}"
    call_api_logged "ssl" "deploy" "错误：部署证书到 ${resource_type} 失败。" -- \
        ssl DeployCertificateInstance \
        --CertificateId "${cert_id}" \
        --InstanceIdList "${instance_json}" \
        --ResourceType "${resource_type}"
}

# 修改证书备注名（证书唯一可改字段）
# 用法: set [<证书ID>] [<新别名>]
ssl_set() {
    local cert_id new_alias=${2:-}

    cert_id=$(_ssl_resolve_cert_id "$1" "选择要改名的证书") || return 1
    if [ -z "${new_alias}" ]; then
        read -r -p "请输入新的证书别名: " new_alias
        if [ -z "${new_alias}" ]; then
            echo "错误：别名不能为空。" >&2
            return 1
        fi
    fi

    echo "修改证书别名：${cert_id} -> ${new_alias}"
    call_api_logged "ssl" "set" "错误：修改证书别名失败。" -- \
        ssl ModifyCertificateAlias --CertificateId "${cert_id}" --Alias "${new_alias}"
}
