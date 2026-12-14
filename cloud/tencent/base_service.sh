#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# 基础服务框架：tccli 统一调用、资源 ID 解析、变更操作收尾、确认交互、列表格式化

# 统一调用 tccli（唯一出口，服务模块不得直接调用 tccli）
# 用法: call_tencent_api <service> <action> [参数...]
# 说明:
# - 自动补 --region / --profile；调用方显式传了同名参数时不再重复补，故可用
#   `call_tencent_api cvm DescribeInstances --region ap-beijing` 覆盖全局地域
# - 成功: stdout 只有 JSON（tccli 的 JSON 已是扁平结构，无 Response 包裹）
# - 失败: stdout 为空，tccli 原始异常写 stderr，返回 1
call_tencent_api() {
    if [[ $# -lt 2 ]]; then
        echo "错误：call_tencent_api 需要 <service> <action> [参数...]。" >&2
        return 1
    fi

    local api_args=("$@")
    local has_region=0 has_profile=0 arg
    for arg in "$@"; do
        case "$arg" in
        --region) has_region=1 ;;
        --profile) has_profile=1 ;;
        esac
    done
    [[ -n "${region:-}" && $has_region -eq 0 ]] && api_args+=(--region "$region")
    [[ -n "${profile:-}" && $has_profile -eq 0 ]] && api_args+=(--profile "$profile")

    local result
    # 屏蔽 Python 警告：tccli 升级后首次运行会编译内置 colorama，SyntaxWarning 经 stderr
    # 合并进 stdout 会污染 JSON（本项目所有解析都走 jq）
    if result=$(PYTHONWARNINGS=ignore tccli "${api_args[@]}" 2>&1); then
        printf '%s\n' "$result"
        return 0
    fi
    [[ -n "$result" ]] && printf '%s\n' "$result" >&2
    return 1
}

# 通用资源 ID 解析器：已提供则直通；否则 列表 API -> jq 提取 "ID (名称)" 行
#   -> 空报错 -> 唯一自动选中 -> fzf 选择
# 用法: id=$(resolve_resource_id <当前值> <提示语> <空列表消息> <jq过滤器> -- <service> <action> [API 参数...]) || return 1
# 注意: stdout 会被 $() 捕获，所有提示信息必须写 stderr
resolve_resource_id() {
    local current=$1 prompt=$2 empty_msg=$3 jq_filter=$4
    shift 4
    [ "$1" = "--" ] && shift

    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi

    local result
    if ! result=$(call_tencent_api "$@" 2>/dev/null); then
        echo "错误：无法获取资源列表（${prompt}）。请检查您的凭证和权限。" >&2
        return 1
    fi

    resolve_from_candidates "" "$prompt" "$empty_msg" \
        "$(echo "$result" | jq -r "$jq_filter" 2>/dev/null)"
}

# 从预取的候选行解析 ID（首列为 ID）：空报错 -> 唯一自动选中 -> fzf 选择
# 用法: id=$(resolve_from_candidates <当前值> <提示语> <空列表消息> <候选行>) || return 1
resolve_from_candidates() {
    local current=$1 prompt=$2 empty_msg=$3 candidates=$4

    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi

    if [ -z "$candidates" ]; then
        echo "${empty_msg:-错误：没有找到资源。}" >&2
        return 1
    fi

    if [ "$(echo "$candidates" | grep -c '[^[:space:]]')" -eq 1 ]; then
        local only_id
        only_id=$(echo "$candidates" | awk '{print $1}')
        echo "自动选择唯一候选（${prompt}）: $only_id" >&2
        echo "$only_id"
        return 0
    fi

    local selected
    selected=$(select_with_fzf "$prompt" "$candidates" | awk '{print $1}')
    if [ -z "$selected" ]; then
        echo "错误：未选择（${prompt}），操作取消。" >&2
        return 1
    fi
    echo "$selected"
}

# 变更操作统一收尾：成功则 jq 美化 + log_result；失败则中文报错 + 原始异常到 stderr
# 用法: call_api_logged <service_name> <operation> <失败消息> -- <service> <action> [API 参数...]
call_api_logged() {
    local service_name=$1 operation=$2 err_msg=$3
    shift 3
    [ "$1" = "--" ] && shift

    local result
    if result=$(call_tencent_api "$@" 2>&1); then
        echo "$result" | jq '.' 2>/dev/null || echo "$result"
        log_result "${profile:-}" "${region:-}" "$service_name" "$operation" "$result"
        return 0
    fi
    echo "${err_msg:-错误：${operation} 操作失败。}" >&2
    [[ -n "$result" ]] && echo "$result" >&2
    return 1
}

# 删除操作统一收尾：成功/失败均写 log_delete_operation
# 用法: call_api_del_logged <service_name> <resource_id> <资源类型> <失败消息> -- <service> <action> [API 参数...]
call_api_del_logged() {
    local service_name=$1 resource_id=$2 resource_type=$3 err_msg=$4
    shift 4
    [ "$1" = "--" ] && shift

    local result
    if result=$(call_tencent_api "$@" 2>&1); then
        echo "$result" | jq '.' 2>/dev/null || echo "$result"
        log_delete_operation "${profile:-}" "${region:-}" "$service_name" "$resource_id" "$resource_type" "成功" "$result"
        return 0
    fi
    echo "${err_msg:-错误：删除失败。}" >&2
    [[ -n "$result" ]] && echo "$result" >&2
    log_delete_operation "${profile:-}" "${region:-}" "$service_name" "$resource_id" "$resource_type" "失败" "$result"
    return 1
}

# 判断是否为受支持的输出格式
is_output_format() {
    case "$1" in
    json | tsv | human) return 0 ;;
    *) return 1 ;;
    esac
}

# 格式化输出结果（json 原样透传；tsv 输出原始制表符行；human 走对齐/映射脚本）
# 用法: format_output <result> <format> <service_name> <operation> <table_header> <jq_filter> \
#         [status_mapper] [empty_message] [title] [human_header]
format_output() {
    local result=$1
    local format=$2
    local service_name=$3
    local operation=$4
    local table_header=$5
    local jq_filter=$6
    local status_mapper=${7:-""}
    local empty_message=${8:-"没有找到资源。"}
    local title=${9:-"列出资源："}
    local human_header=${10:-""}

    case "$format" in
    json)
        echo "$result"
        ;;
    tsv)
        [[ -n "$table_header" ]] && echo -e "$table_header"
        [[ -n "$jq_filter" ]] && echo "$result" | jq -r "$jq_filter"
        ;;
    human | *)
        echo "$title"
        local temp_output
        temp_output=$(echo "$result" | jq -r "$jq_filter" 2>/dev/null)
        if [ -z "$temp_output" ] || [ "$temp_output" = "null" ]; then
            echo "$empty_message"
        else
            if [ "$human_header" = "-" ]; then
                :
            elif [ -n "$human_header" ]; then
                echo -e "$human_header"
            elif [ -n "$table_header" ]; then
                echo -e "$table_header" | head -1
            fi
            if [ -n "$status_mapper" ]; then
                echo "$temp_output" | awk "$status_mapper"
            else
                echo "$temp_output" | awk 'BEGIN {FS="\t"; OFS="\t"} {
                    for (i=1; i<=NF; i++) {
                        printf "%-18s  ", $i
                    }
                    print ""
                }'
            fi
        fi
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "$service_name" "$operation" "$result" "$format"
}

# 确认操作（y/Y/yes 均视为确认）
# 用法: confirm_action <message>
confirm_action() {
    local message=$1
    echo "警告：$message"
    read -r -p "确认操作？[y/N] " confirm

    if [[ ! "$confirm" =~ ^([yY]|[yY][eE][sS])$ ]]; then
        echo "操作已取消。"
        return 1
    fi

    return 0
}

# fzf 交互选择（多选时返回多行）
# 用法: select_with_fzf <提示语> <候选行> [true]
select_with_fzf() {
    local prompt=$1
    local options=$2
    local multiselect=${3:-false}

    if ! command -v fzf >/dev/null 2>&1; then
        echo "错误：需要交互式选择，但未安装 fzf。" >&2
        return 1
    fi

    if [ -z "$options" ]; then
        echo "错误：没有可供选择的选项。" >&2
        return 1
    fi

    local fzf_args=(--height 40% --reverse --prompt "${prompt} > ")
    [ "$multiselect" = true ] && fzf_args+=(--multi)

    printf '%s\n' "$options" | fzf "${fzf_args[@]}"
}
