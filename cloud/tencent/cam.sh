#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# CAM（访问管理：子用户 / 访问密钥 / 策略）

CAM_PAGE_SIZE=200

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_cam_help() {
    echo "CAM (访问管理) 操作："
    echo "  get [format]                        - 列出子用户（Uin/名称/UID/创建时间/最近登录）"
    echo "  add <名称> [备注]                   - 创建子用户（可编程访问：UseApi=1）"
    echo "  set [<名称>] [<新备注>]             - 修改子用户备注"
    echo "  del [<名称>]                        - 删除子用户（Force=1，连同访问密钥）"
    echo "  get-key [<名称>] [format]           - 列出访问密钥（密钥ID/状态/创建时间/描述）"
    echo "  add-key [<名称>] [备注]             - 创建访问密钥（SecretKey 只显示一次）"
    echo "  del-key [<名称>] <AccessKeyId>      - 删除访问密钥"
    echo "  get-perm [<名称>] [format]          - 列出已附加策略（策略名/类型/策略ID/描述）"
    echo "  add-perm [<名称>] <策略名>          - 附加策略（策略名或 PolicyId 数字）"
    echo "  del-perm [<名称>] <策略名>          - 撤销策略（策略名或 PolicyId 数字）"
    echo
    echo "示例："
    echo "  $0 cam get"
    echo "  $0 cam add deployer 部署专用"
    echo "  $0 cam set deployer 已停用"
    echo "  $0 cam get-key deployer"
    echo "  $0 cam add-key deployer ci"
    echo "  $0 cam del-key deployer AKIDxxxxxxxx"
    echo "  $0 cam get-perm deployer"
    echo "  $0 cam add-perm deployer QcloudTCRFullAccess"
    echo "  $0 cam del-perm deployer QcloudTCRFullAccess"
    echo
    echo "注意："
    echo "  - CAM 是中心化服务，不区分地域。"
    echo "  - 最近登录时间来自逐个 GetUser，json 输出会在每个子用户上附加 RecentlyLoginTime 字段。"
    echo "  - get-key 省略用户名时：有子用户则 fzf 选择，账号下无子用户则列出当前账号的密钥。"
    echo "  - 无参数时通过 fzf 交互选择子用户。"
}

handle_cam_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) cam_list "$@" ;;
    add) cam_create "$@" ;;
    set) cam_update "$@" ;;
    del) cam_delete "$@" ;;
    get-key) cam_key_list "$@" ;;
    add-key) cam_key_create "$@" ;;
    del-key) cam_key_delete "$@" ;;
    get-perm) cam_perm_list "$@" ;;
    add-perm) cam_perm_attach "$@" ;;
    del-perm) cam_perm_detach "$@" ;;
    help | -h | --help) show_cam_help ;;
    *)
        echo "错误：未知的 CAM 操作：${operation}" >&2
        show_cam_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 拉取全部子用户（ListUsers 无分页参数）
_cam_list_users() {
    call_tencent_api cam ListUsers 2>/dev/null
}

# 校验子用户名称（CAM 用户名不允许空白字符）
# 用法: _cam_validate_user_name <名称> || return 1
_cam_validate_user_name() {
    local name=$1
    if [ -z "$name" ]; then
        echo "错误：需要提供子用户名称。" >&2
        return 1
    fi
    if [[ "$name" =~ [[:space:]] ]]; then
        echo "错误：子用户名称不能包含空白字符：${name}" >&2
        return 1
    fi
}

# 解析子用户名称（已提供则校验存在，否则 fzf 选择），stdout 只有名称
# 用法: name=$(_cam_resolve_user_name <当前值> <提示语>) || return 1
_cam_resolve_user_name() {
    local current=$1 prompt=$2 all
    if ! all=$(_cam_list_users); then
        echo "错误：无法获取 CAM 子用户列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    if [ -n "$current" ]; then
        if [ -z "$(jq -r --arg n "$current" '.Data[]? | select(.Name == $n) | .Name' <<<"$all")" ]; then
            echo "错误：找不到子用户 ${current}。" >&2
            return 1
        fi
        echo "$current"
        return 0
    fi

    resolve_from_candidates "" "$prompt" "错误：账号下没有子用户。" \
        "$(echo "$all" | jq -r '.Data[]? | "\(.Name) (Uin \(.Uin))"')"
}

# 子用户名称 -> Uin（CAM 的密钥/策略接口都按 TargetUin 操作）
# 用法: uin=$(_cam_user_uin <名称>) || return 1
_cam_user_uin() {
    local name=$1 all uin
    if ! all=$(_cam_list_users); then
        echo "错误：无法获取 CAM 子用户列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    uin=$(jq -r --arg n "$name" '.Data[]? | select(.Name == $n) | .Uin' <<<"$all" | head -1)
    if [ -z "$uin" ]; then
        echo "错误：找不到子用户 ${name}。" >&2
        return 1
    fi
    echo "$uin"
}

# 分页拉取子用户已附加策略（ListAttachedUserPolicies 按 Page/Rp 分页）
# 用法: _cam_list_attached_policies <Uin>
_cam_list_attached_policies() {
    local uin=$1
    local page=1 result count total merged='{"List":[],"TotalNum":0}'

    while :; do
        if ! result=$(call_tencent_api cam ListAttachedUserPolicies \
            --TargetUin "$uin" --Page "$page" --Rp "$CAM_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        count=$(jq -r '(.List // []) | length' <<<"$result")
        merged=$(jq -c --argjson page "$result" \
            '.List += ($page.List // []) | .TotalNum = ($page.TotalNum // (.List | length))' <<<"$merged")
        total=$(jq -r '.TotalNum // 0' <<<"$merged")
        [[ "$count" -eq 0 || $((page * CAM_PAGE_SIZE)) -ge "$total" || "$page" -ge 200 ]] && break
        page=$((page + 1))
    done

    echo "$merged"
}

# 策略名（或 PolicyId 数字）-> PolicyId
# 用法: pid=$(_cam_find_policy_id <策略名|PolicyId>) || return 1
_cam_find_policy_id() {
    local policy=$1
    if [[ "$policy" =~ ^[0-9]+$ ]]; then
        echo "$policy"
        return 0
    fi
    if [ -z "$policy" ]; then
        echo "错误：需要提供策略名或 PolicyId。" >&2
        return 1
    fi

    local page=1 result count total merged='{"List":[],"TotalNum":0}' pid
    while :; do
        if ! result=$(call_tencent_api cam ListPolicies \
            --Keyword "$policy" --Scope All --Page "$page" --Rp "$CAM_PAGE_SIZE" 2>/dev/null); then
            echo "错误：无法获取策略列表。请检查您的凭证和权限。" >&2
            return 1
        fi
        count=$(jq -r '(.List // []) | length' <<<"$result")
        merged=$(jq -c --argjson page "$result" \
            '.List += ($page.List // []) | .TotalNum = ($page.TotalNum // (.List | length))' <<<"$merged")
        total=$(jq -r '.TotalNum // 0' <<<"$merged")
        [[ "$count" -eq 0 || $((page * CAM_PAGE_SIZE)) -ge "$total" || "$page" -ge 200 ]] && break
        page=$((page + 1))
    done

    pid=$(jq -r --arg n "$policy" '.List[]? | select(.PolicyName == $n) | .PolicyId' <<<"$merged" | head -1)
    if [ -z "$pid" ]; then
        echo "错误：找不到名为 ${policy} 的策略；请确认名称，或直接传 PolicyId 数字。" >&2
        return 1
    fi
    echo "$pid"
}

# ---------- 子用户 ----------

cam_list() {
    local format=${1:-human}
    local result total enriched users=() name login
    local tsv_header="Uin\t名称\tUID\t创建时间\t最近登录"
    local human_header="Uin             名称                UID             创建时间             最近登录"
    local awk_prog='BEGIN {FS="\t"} NF == 0 {next} {printf "%-14s  %-18s  %-14s  %-19s  %s\n", $1, substr($2,1,16), $3, $4, $5}'

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(_cam_list_users); then
        echo "错误：无法获取 CAM 子用户列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    # 最近登录时间只在 GetUser 返回，ListUsers 没有该字段
    total=$(jq -r '(.Data // []) | length' <<<"$result")
    if [ "$total" -gt 0 ]; then
        while IFS= read -r user_json; do
            name=$(jq -r '.Name' <<<"$user_json")
            login=$(call_tencent_api cam GetUser --Name "$name" 2>/dev/null | jq -r '.RecentlyLoginTime // "-"')
            [ -z "$login" ] && login="-"
            users+=("$(jq -c --arg l "$login" '. + {RecentlyLoginTime: $l}' <<<"$user_json")")
        done < <(jq -c '.Data[]?' <<<"$result")

        enriched=$(printf '%s\n' "${users[@]}" | jq -s '.')
        result=$(jq -c --argjson d "$enriched" '.Data = $d' <<<"$result")
    fi

    format_output "$result" "$format" "cam" "get" \
        "$tsv_header" \
        '.Data[]? | [
            .Uin,
            .Name,
            (.Uid // 0),
            (.CreateTime // "-"),
            (.RecentlyLoginTime // "-")
        ] | @tsv' \
        "$awk_prog" \
        "没有找到子用户。" \
        "列出 CAM 子用户（共 ${total} 个）：" \
        "$human_header"
}

cam_create() {
    local name=$1
    local remark=${2:-}
    local args=(--Name "$name" --UseApi 1)
    local result secret_id secret_key

    _cam_validate_user_name "$name" || {
        echo "用法：$0 cam add <名称> [备注]" >&2
        return 1
    }
    if [ -n "$remark" ]; then
        args+=(--Remark "$remark")
    fi

    echo "创建 CAM 子用户：${name}（可编程访问 UseApi=1，控制台登录关闭）"
    if ! result=$(call_tencent_api cam AddUser "${args[@]}" 2>&1); then
        echo "错误：创建子用户 ${name} 失败。" >&2
        [ -n "$result" ] && echo "$result" >&2
        return 1
    fi

    echo "$result" | jq 'del(.SecretId, .SecretKey)'
    secret_id=$(jq -r '.SecretId // ""' <<<"$result")
    secret_key=$(jq -r '.SecretKey // ""' <<<"$result")
    if [ -n "$secret_key" ]; then
        echo "SecretId : ${secret_id}"
        echo "SecretKey: ${secret_key}"
        echo "警告：SecretKey 只显示这一次，请立刻保存；关闭后无法再次获取（丢失需 del-key 后重建）。"
    fi

    log_result "${profile:-}" "${region:-}" "cam" "add" "$(jq 'del(.SecretId, .SecretKey)' <<<"$result")"
}

cam_update() {
    local user_name=$1
    local remark=$2
    local name

    name=$(_cam_resolve_user_name "$user_name" "选择要修改的 CAM 子用户") || return 1
    if [ -z "$remark" ]; then
        echo "错误：需要提供新备注。" >&2
        echo "用法：$0 cam set [名称] <新备注>" >&2
        return 1
    fi

    confirm_action "修改子用户 ${name} 的备注为：${remark}" || return 1

    echo "修改 CAM 子用户备注：${name}"
    call_api_logged "cam" "set" "错误：修改子用户 ${name} 失败。" -- \
        cam UpdateUser --Name "$name" --Remark "$remark"
}

cam_delete() {
    local user_name=$1
    local name

    name=$(_cam_resolve_user_name "$user_name" "选择要删除的 CAM 子用户") || return 1

    confirm_action "删除子用户 ${name}（Force=1 会先删除其名下所有访问密钥），不可恢复；若仍附加策略需先 del-perm" || return 1

    echo "删除 CAM 子用户：${name}"
    call_api_del_logged "cam" "$name" "CAM子用户" "错误：删除子用户 ${name} 失败。" -- \
        cam DeleteUser --Name "$name" --Force 1
}

# ---------- 访问密钥 ----------

cam_key_list() {
    local user_name=$1
    local format=${2:-human}
    local name="" uin="" label="当前账号" result all count
    local args=()

    if [ -z "${2:-}" ] && is_output_format "${1:-}"; then
        format=$1
        user_name=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if [ -z "$user_name" ]; then
        # 未指定子用户：有子用户则 fzf 选择；账号下没有子用户时按 CAM 默认列出当前账号的密钥
        if ! all=$(_cam_list_users); then
            echo "错误：无法获取 CAM 子用户列表。请检查您的凭证和权限。" >&2
            return 1
        fi
        count=$(jq -r '(.Data // []) | length' <<<"$all")
        if [ "$count" -gt 0 ]; then
            name=$(resolve_from_candidates "" "选择子用户" "错误：账号下没有子用户。" \
                "$(echo "$all" | jq -r '.Data[]? | "\(.Name) (Uin \(.Uin))"')") || return 1
        else
            echo "提示：账号下没有子用户，改为列出当前账号的访问密钥。" >&2
        fi
    else
        name=$(_cam_resolve_user_name "$user_name" "选择子用户") || return 1
    fi

    if [ -n "$name" ]; then
        uin=$(_cam_user_uin "$name") || return 1
        label="子用户 ${name}（Uin ${uin}）"
        args+=(--TargetUin "$uin")
    fi

    if ! result=$(call_tencent_api cam ListAccessKeys "${args[@]}" 2>/dev/null); then
        echo "错误：无法获取${label}的访问密钥。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "cam" "get-key" \
        "密钥ID\t状态\t创建时间\t描述" \
        '.AccessKeys[]? | [
            .AccessKeyId,
            (.Status // "-"),
            (.CreateTime // "-"),
            (if (.Description // "") == "" then "-" else .Description end)
        ] | @tsv' \
        'BEGIN {FS="\t"} {printf "%-37s  %-9s  %-19s  %s\n", $1, $2, $3, $4}' \
        "${label}没有访问密钥。" \
        "列出${label}的访问密钥：" \
        "密钥ID                                 状态       创建时间             描述"
}

cam_key_create() {
    local user_name=$1
    local remark=$2
    local name uin args result secret_id secret_key

    if [ -z "$user_name" ]; then
        echo "错误：需要提供子用户名称。" >&2
        echo "用法：$0 cam add-key <名称> [备注]" >&2
        return 1
    fi

    name=$(_cam_resolve_user_name "$user_name" "选择子用户") || return 1
    uin=$(_cam_user_uin "$name") || return 1

    args=(--TargetUin "$uin")
    if [ -n "$remark" ]; then
        args+=(--Description "$remark")
    fi

    echo "为子用户 ${name}（Uin ${uin}）创建访问密钥"
    if ! result=$(call_tencent_api cam CreateAccessKey "${args[@]}" 2>&1); then
        echo "错误：创建访问密钥失败。" >&2
        [ -n "$result" ] && echo "$result" >&2
        return 1
    fi

    secret_id=$(jq -r '.AccessKey.AccessKeyId // ""' <<<"$result")
    secret_key=$(jq -r '.AccessKey.SecretAccessKey // ""' <<<"$result")

    echo "$result" | jq 'del(.AccessKey.SecretAccessKey)'
    echo "AccessKeyId    : ${secret_id}"
    echo "SecretAccessKey: ${secret_key}"
    echo "警告：SecretAccessKey 只显示这一次，请立刻保存；关闭后无法再次获取（丢失需 del-key 后重建）。"

    log_result "${profile:-}" "${region:-}" "cam" "add-key" "$(jq 'del(.AccessKey.SecretAccessKey)' <<<"$result")"
}

cam_key_delete() {
    local user_name=$1
    local key_id=$2
    local name uin result

    if [ -z "$key_id" ]; then
        echo "错误：需要提供 AccessKeyId。" >&2
        echo "用法：$0 cam del-key [名称] <AccessKeyId>" >&2
        return 1
    fi

    name=$(_cam_resolve_user_name "$user_name" "选择子用户") || return 1
    uin=$(_cam_user_uin "$name") || return 1

    if ! result=$(call_tencent_api cam ListAccessKeys --TargetUin "$uin" 2>/dev/null); then
        echo "错误：无法校验密钥 ${key_id} 的归属。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ -z "$(jq -r --arg k "$key_id" '.AccessKeys[]? | select(.AccessKeyId == $k) | .AccessKeyId' <<<"$result")" ]; then
        echo "错误：子用户 ${name} 下找不到访问密钥 ${key_id}。" >&2
        return 1
    fi

    confirm_action "删除子用户 ${name} 的访问密钥 ${key_id}，使用该密钥的程序会立即失效" || return 1

    echo "删除访问密钥：${key_id}（子用户 ${name}）"
    call_api_del_logged "cam" "$key_id" "CAM访问密钥(${name})" "错误：删除访问密钥 ${key_id} 失败。" -- \
        cam DeleteAccessKey --AccessKeyId "$key_id" --TargetUin "$uin"
}

# ---------- 策略 ----------

cam_perm_list() {
    local user_name=$1
    local format=${2:-human}
    local name uin result

    if [ -z "${2:-}" ] && is_output_format "${1:-}"; then
        format=$1
        user_name=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    name=$(_cam_resolve_user_name "$user_name" "选择子用户") || return 1
    uin=$(_cam_user_uin "$name") || return 1

    if ! result=$(_cam_list_attached_policies "$uin"); then
        echo "错误：无法获取子用户 ${name} 的策略。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "cam" "get-perm" \
        "策略名称\t类型\t策略ID\t描述" \
        '.List[]? | [
            .PolicyName,
            (.PolicyType // "-"),
            ((.PolicyId // 0) | tostring),
            (if (.Remark // "") == "" then "-" else .Remark end)
        ] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-28s  %-8s  %-12s  %s\n", substr($1,1,26), $2, $3, $4}' \
        "子用户 ${name} 没有附加策略。" \
        "列出子用户 ${name} 的已附加策略（Uin ${uin}）：" \
        "策略名称                      类型      策略ID        描述"
}

cam_perm_attach() {
    local user_name=$1
    local policy=$2
    local name uin policy_id

    if [ -z "$policy" ]; then
        echo "错误：需要提供策略名或 PolicyId。" >&2
        echo "用法：$0 cam add-perm [名称] <策略名|PolicyId>" >&2
        return 1
    fi

    name=$(_cam_resolve_user_name "$user_name" "选择子用户") || return 1
    uin=$(_cam_user_uin "$name") || return 1
    policy_id=$(_cam_find_policy_id "$policy") || return 1

    confirm_action "为子用户 ${name}（Uin ${uin}）附加策略 ${policy}（PolicyId ${policy_id}），该子用户将立即获得对应权限" || return 1

    echo "附加策略 ${policy}（PolicyId ${policy_id}）到子用户 ${name}"
    call_api_logged "cam" "add-perm" "错误：附加策略失败。" -- \
        cam AttachUserPolicy --PolicyId "$policy_id" --AttachUin "$uin"
}

cam_perm_detach() {
    local user_name=$1
    local policy=$2
    local name uin policy_id

    if [ -z "$policy" ]; then
        echo "错误：需要提供策略名或 PolicyId。" >&2
        echo "用法：$0 cam del-perm [名称] <策略名|PolicyId>" >&2
        return 1
    fi

    name=$(_cam_resolve_user_name "$user_name" "选择子用户") || return 1
    uin=$(_cam_user_uin "$name") || return 1
    policy_id=$(_cam_find_policy_id "$policy") || return 1

    confirm_action "从子用户 ${name}（Uin ${uin}）撤销策略 ${policy}（PolicyId ${policy_id}），其对应权限立即失效" || return 1

    echo "撤销子用户 ${name} 的策略 ${policy}（PolicyId ${policy_id}）"
    call_api_logged "cam" "del-perm" "错误：撤销策略失败。" -- \
        cam DetachUserPolicy --PolicyId "$policy_id" --DetachUin "$uin"
}
