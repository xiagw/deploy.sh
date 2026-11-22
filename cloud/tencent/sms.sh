#!/usr/bin/env bash
# shellcheck disable=SC2154
# -*- coding: utf-8 -*-

# SMS（短信）：正文模板列表、发送短信、下发状态查询

SMS_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_sms_help() {
    echo "SMS (短信) 操作："
    echo "  get [format]                        - 列出短信模板（国内 + 国际/港澳台，json/tsv/human）"
    echo "  send <手机号> <模板ID> [参数k=v,...] - 发送短信（写操作，需确认）"
    echo "  query <手机号> [天数] [format]       - 查询最近 N 天下发状态（默认 7 天，接口最多 7 天）"
    echo
    echo "示例："
    echo "  $0 sms get"
    echo "  $0 sms get json | jq '.DescribeTemplateStatusSet[].TemplateId'"
    echo "  $0 sms send +8613800138000 2386213 'code=1234'"
    echo "  $0 sms send 13800138000 2386213 '1234'"
    echo "  $0 sms query +8613800138000 3"
    echo
    echo "配置（${SCRIPT_DATA}/tencent.sh.env，send/query 必填）："
    echo "  TENCENT_SMS_SDK_APP_ID=\"1400xxxxxx\"  # 短信应用 SdkAppId，控制台 短信 > 应用管理"
    echo "  TENCENT_SMS_SIGN_NAME=\"签名内容\"      # 国内短信签名，向 +86 号码发送时必填"
    echo
    echo "注意：模板参数按位置生效，'k=v,k2=v2' 只取等号右侧并按顺序作为 TemplateParamSet；"
    echo "      下发状态接口需在控制台开通（同一号码的状态只能拉取一次）。"
}

handle_sms_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) sms_list "$@" ;;
    send) sms_send "$@" ;;
    query) sms_query "$@" ;;
    help | -h | --help) show_sms_help ;;
    *)
        echo "错误：未知的 SMS 操作：${operation}" >&2
        show_sms_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 解析短信应用 SdkAppId（SendSms / 拉取状态必填，API 无法查询，只能读配置）
# 用法: app_id=$(_sms_app_id) || return 1
_sms_app_id() {
    local app_id=${TENCENT_SMS_SDK_APP_ID:-}
    if [ -z "$app_id" ]; then
        echo "错误：未配置短信应用 SdkAppId（TENCENT_SMS_SDK_APP_ID）。" >&2
        echo "请在 ${SCRIPT_DATA}/tencent.sh.env 中添加：TENCENT_SMS_SDK_APP_ID=\"1400xxxxxx\"" >&2
        echo "取值位置：控制台 短信 > 应用管理 https://console.cloud.tencent.com/smsv2/app-manage" >&2
        return 1
    fi
    echo "$app_id"
}

# 归一化手机号为 E.164：裸 11 位境内号码补 +86，其余原样返回（由调用方校验）
# 用法: phone=$(_sms_normalize_phone 13800138000)
_sms_normalize_phone() {
    local phone=$1
    if [[ "$phone" =~ ^1[0-9]{10}$ ]]; then
        echo "+86${phone}"
        return 0
    fi
    echo "$phone"
}

# 拉取某类模板全量（international: 0 国内 / 1 国际港澳台）
# 说明: DescribeSmsTemplateList 不返回 TotalCount，按"返回条数不足一页"判定结束
# 契约: stdout 为 {"DescribeTemplateStatusSet":[...]}；失败返回 1 且不污染 stdout
_sms_fetch_templates() {
    local international=$1
    local offset=0 page merged='{"DescribeTemplateStatusSet":[]}' count

    while :; do
        if ! page=$(call_tencent_api sms DescribeSmsTemplateList \
            --International "$international" --Offset "$offset" --Limit "$SMS_PAGE_SIZE"); then
            return 1
        fi
        merged=$(jq -c --argjson p "$page" \
            '.DescribeTemplateStatusSet += ($p.DescribeTemplateStatusSet // [])' <<<"$merged")
        count=$(jq -r '(.DescribeTemplateStatusSet // []) | length' <<<"$page")
        offset=$((offset + SMS_PAGE_SIZE))
        [ "$count" -lt "$SMS_PAGE_SIZE" ] && break
    done

    echo "$merged"
}

# 模板行 jq 过滤器（6 列 TSV；CreateTime 为 epoch 秒，+28800 换算北京时间）
_sms_template_jq() {
    cat <<'JQ'
.DescribeTemplateStatusSet[]? |
[
    (.TemplateId | tostring),
    (.TemplateName // "-"),
    (if (.International // 0) == 1 then "国际" else "国内" end),
    (if .StatusCode == 0 then "已通过"
     elif .StatusCode == 1 then "审核中"
     elif .StatusCode == 2 then "待生效"
     else "未通过" end),
    (.TemplateContent // "-"),
    (if (.CreateTime // 0) > 0 then (.CreateTime + 28800 | strftime("%Y-%m-%d %H:%M")) else "-" end)
] | @tsv
JQ
}

# 下发状态行 jq 过滤器（5 列 TSV）
_sms_status_jq() {
    cat <<'JQ'
.PullSmsSendStatusSet[]? |
[
    (.PhoneNumber // "-"),
    (if (.UserReceiveTime // 0) > 0 then (.UserReceiveTime + 28800 | strftime("%Y-%m-%d %H:%M:%S")) else "-" end),
    (.ReportStatus // "无回执"),
    (.Description // "-"),
    (.SerialNo // "-")
] | @tsv
JQ
}

_SMS_TEMPLATE_HEADER="模板ID\t模板名称\t类型\t状态\t内容\t创建时间"
_SMS_TEMPLATE_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-10s  %-18s  %-4s  %-8s  %-40s  %s\n", $1, substr($2,1,16), $3, $4, substr($5,1,38), $6}'
_SMS_TEMPLATE_HUMAN_HEADER="模板ID      模板名称            类型  状态      内容                                     创建时间"

_SMS_STATUS_HEADER="手机号\t接收时间\t状态\t描述\t发送流水号"
_SMS_STATUS_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-18s  %-20s  %-9s  %-20s  %s\n", $1, $2, $3, substr($4,1,18), $5}'
_SMS_STATUS_HUMAN_HEADER="手机号              接收时间               状态       描述                   发送流水号"

# ---------- 命令 ----------

# 列出短信模板（国内 + 国际/港澳台合并）
sms_list() {
    local format=${1:-human}
    local domestic intl result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if ! domestic=$(_sms_fetch_templates 0); then
        echo "错误：无法获取国内短信模板列表。请检查您的凭证和权限。" >&2
        echo "提示：个人认证账号不支持 API 查询短信模板（需企业认证），可在控制台查看。" >&2
        return 1
    fi
    if ! intl=$(_sms_fetch_templates 1); then
        echo "警告：国际/港澳台短信模板查询失败，仅显示国内模板。" >&2
        intl='{"DescribeTemplateStatusSet":[]}'
    fi

    result=$(jq -c -s '{DescribeTemplateStatusSet: ((.[0].DescribeTemplateStatusSet // []) + (.[1].DescribeTemplateStatusSet // []))}' \
        <<<"${domestic}"$'\n'"${intl}")

    format_output "$result" "$format" "sms" "get" \
        "$_SMS_TEMPLATE_HEADER" \
        "$(_sms_template_jq)" \
        "$_SMS_TEMPLATE_AKW" \
        "没有找到短信模板。" \
        "列出短信模板（共 $(jq -r '.DescribeTemplateStatusSet | length' <<<"$result") 个）：" \
        "$_SMS_TEMPLATE_HUMAN_HEADER"
}

# 发送短信：参数按位置生效，写操作需确认
sms_send() {
    local phone_arg=$1 template_id=$2 param_arg=$3
    local app_id sign="" phones_json params_json item normalized
    local -a phones=()

    if [ -z "$phone_arg" ] || [ -z "$template_id" ]; then
        echo "错误：需要提供手机号和模板ID。" >&2
        echo "用法：$0 sms send <手机号> <模板ID> [参数k=v,...]" >&2
        return 1
    fi
    app_id=$(_sms_app_id) || return 1

    while IFS= read -r item; do
        [ -z "$item" ] && continue
        normalized=$(_sms_normalize_phone "$item")
        if ! [[ "$normalized" =~ ^\+[0-9]{6,16}$ ]]; then
            echo "错误：手机号格式无效：${item}（需 E.164 格式，如 +8613800138000）。" >&2
            return 1
        fi
        phones+=("$normalized")
    done <<<"$(tr ',' '\n' <<<"$phone_arg")"

    if [ ${#phones[@]} -eq 0 ]; then
        echo "错误：手机号不能为空。" >&2
        return 1
    fi
    phones_json=$(printf '%s\n' "${phones[@]}" | jq -R . | jq -sc .)

    # 国内短信要求签名内容（国际/港澳台可省略）
    if [ "$(printf '%s\n' "${phones[@]}" | grep -c '^+86')" -gt 0 ]; then
        sign=${TENCENT_SMS_SIGN_NAME:-}
        if [ -z "$sign" ]; then
            echo "错误：向 +86 号码发送国内短信必须提供签名（TENCENT_SMS_SIGN_NAME）。" >&2
            echo "请在 ${SCRIPT_DATA}/tencent.sh.env 中添加：TENCENT_SMS_SIGN_NAME=\"已审核通过的签名内容\"" >&2
            return 1
        fi
    fi

    params_json='[]'
    if [ -n "$param_arg" ]; then
        while IFS= read -r item; do
            [ -z "$item" ] && continue
            params_json=$(jq -c --arg v "${item#*=}" '. + [$v]' <<<"$params_json")
        done <<<"$(tr ',' '\n' <<<"$param_arg")"
    fi

    confirm_action "向 ${phones_json} 发送短信（模板 ${template_id}，参数 ${param_arg:-无}），运营商按条计费且不可撤回" || return 1

    local args=(--PhoneNumberSet "$phones_json" --SmsSdkAppId "$app_id" --TemplateId "$template_id")
    [ -n "$param_arg" ] && args+=(--TemplateParamSet "$params_json")
    [ -n "$sign" ] && args+=(--SignName "$sign")

    echo "发送短信：模板 ${template_id} -> ${phones_json}"
    call_api_logged "sms" "send" "错误：短信发送失败。" -- sms SendSms "${args[@]}"
}

# 查询单个手机号最近 N 天下发状态
# 说明: PullSmsSendStatusByPhoneNumber 的 Offset 按文档固定为 0（无法翻页），单次最多 100 条
sms_query() {
    local phone_arg=${1:-} days=${2:-7} format=${3:-human}
    local app_id phone now begin end result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if [ -z "$phone_arg" ]; then
        echo "错误：需要提供手机号。" >&2
        echo "用法：$0 sms query <手机号> [天数] [format]" >&2
        return 1
    fi
    if ! [[ "$days" =~ ^[1-7]$ ]]; then
        echo "错误：天数必须是 1-7 的整数（接口最多拉取最近 7 天）。" >&2
        return 1
    fi
    app_id=$(_sms_app_id) || return 1

    phone=$(_sms_normalize_phone "$phone_arg")
    if ! [[ "$phone" =~ ^\+[0-9]{6,16}$ ]]; then
        echo "错误：手机号格式无效：${phone_arg}（需 E.164 格式，如 +8613800138000）。" >&2
        return 1
    fi

    now=$(date +%s)
    begin=$((now - days * 86400))
    end=$now

    if ! result=$(call_tencent_api sms PullSmsSendStatusByPhoneNumber \
        --PhoneNumber "$phone" --SmsSdkAppId "$app_id" \
        --BeginTime "$begin" --EndTime "$end" --Offset 0 --Limit "$SMS_PAGE_SIZE"); then
        echo "错误：查询短信下发状态失败（该接口需在控制台开通）。" >&2
        return 1
    fi

    format_output "$result" "$format" "sms" "query" \
        "$_SMS_STATUS_HEADER" \
        "$(_sms_status_jq)" \
        "$_SMS_STATUS_AKW" \
        "没有查到 ${phone} 最近 ${days} 天的下发状态（同一号码的状态只能拉取一次）。" \
        "查询短信下发状态（${phone}，最近 ${days} 天，共 $(jq -r '.PullSmsSendStatusSet | length' <<<"$result") 条）：" \
        "$_SMS_STATUS_HUMAN_HEADER"
}
