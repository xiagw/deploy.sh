#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# CVM（云服务器）与 SSH 密钥对

CVM_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

# 校验密钥对名称（腾讯云只允许字母/数字/下划线，<=25 字符）
# 用法: _cvm_validate_key_name <名称> || return 1
_cvm_validate_key_name() {
    local name=$1
    if ! [[ "$name" =~ ^[A-Za-z0-9_]{1,25}$ ]]; then
        echo "错误：密钥对名称 '$name' 不合法。腾讯云只允许字母、数字、下划线，长度 1-25。" >&2
        return 1
    fi
}

show_cvm_help() {
    echo "CVM (云服务器) 操作："
    echo "  get [format]                             - 列出当前地域 CVM 实例（json/tsv/human）"
    echo "  get-all [format]                         - 遍历全部地域列出实例（带地域列，约 40 秒）"
    echo "  get-detail [<实例ID>] [format]           - 查看实例详情（实例ID可选，fzf 选择）"
    echo "  set [<实例ID>] [<新名称>]                - 修改实例名称"
    echo "  start [<实例ID>]                         - 启动实例"
    echo "  stop [<实例ID>]                          - 停止实例（按量计费默认关机不收费）"
    echo "  reboot [<实例ID>]                        - 重启实例"
    echo "  del [<实例ID>] [--release-disks]         - 销毁实例（--release-disks 一并释放非弹性数据盘）"
    echo "  ssh [<实例ID>] [命令...]                 - SSH 登录实例，指定命令则远程执行"
    echo "  run <命令> [选项]                        - 用 TAT 在批量实例上执行命令（仅 RUNNING）"
    echo "       --regions ap-a,ap-b   跨地域批量（默认当前地域）"
    echo "       --ids ins-a,ins-b     只对指定实例"
    echo "       --timeout 600         单条命令超时秒数（默认 600，最大 86400）"
    echo "       --user <用户名>       以指定用户执行（默认 root）"
    echo "       --dry-run             只列出目标实例，不执行"
    echo "       --ignore-errors       有实例失败也返回 0"
    echo "  regions                                  - 列出 CVM 支持的地域"
    echo "  get-key [format]                         - 列出 SSH 密钥对"
    echo "  add-key [<名称>]                         - 创建密钥对（腾讯云生成私钥，自动落盘 600）"
    echo "  set-key [<名称>] [<公钥|文件|github:用户>] - 导入密钥对（公钥内容/本地文件/GitHub）"
    echo "  del-key [<密钥ID|名称>]                  - 删除密钥对"
    echo "  key-attach [<实例ID>] [<密钥ID|名称>]     - 绑定密钥到实例（运行中会提示强制关机）"
    echo "  key-detach [<实例ID>] [<密钥ID|名称>]     - 解绑实例密钥（运行中会提示强制关机）"
    echo
    echo "示例："
    echo "  $0 cvm get"
    echo "  $0 cvm get-all"
    echo "  $0 cvm get json | jq '.InstanceSet[].InstanceId'"
    echo "  $0 cvm get-detail ins-xxxxxxxx"
    echo "  $0 cvm stop ins-xxxxxxxx"
    echo "  $0 cvm ssh ins-xxxxxxxx"
    echo "  $0 cvm ssh ins-xxxxxxxx 'df -h'"
    echo "  $0 cvm add-key my-key"
    echo "  $0 cvm set-key my-key github:username"
    echo "  $0 cvm key-attach ins-xxxxxxxx my-key"
    echo
    echo "注意：无参数时通过 fzf 交互选择；密钥私钥保存在 data/keys/tencent/<profile>/<地域>/。"
}

handle_cvm_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) cvm_list "$@" ;;
    get-all) cvm_list_all "$@" ;;
    get-detail) cvm_describe "$@" ;;
    set) cvm_set "$@" ;;
    start) cvm_start "$@" ;;
    stop) cvm_stop "$@" ;;
    reboot) cvm_reboot "$@" ;;
    del) cvm_terminate "$@" ;;
    ssh) cvm_ssh "$@" ;;
    run) cvm_run "$@" ;;
    regions) cvm_regions "$@" ;;
    get-key) cvm_key_list "$@" ;;
    add-key) cvm_key_create "$@" ;;
    set-key) cvm_key_import "$@" ;;
    del-key) cvm_key_delete "$@" ;;
    key-attach) cvm_key_attach "$@" ;;
    key-detach) cvm_key_detach "$@" ;;
    help | -h | --help) show_cvm_help ;;
    *)
        echo "错误：未知的 CVM 操作：$operation" >&2
        show_cvm_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量实例（DescribeInstances 单页上限 100）
# 用法: cvm_describe_all_instances [地域]   # 不传地域则用全局 region
# 契约: stdout 为 {"InstanceSet":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
cvm_describe_all_instances() {
    local region_arg=${1:-${region:-}}
    local offset=0 merged='{"InstanceSet":[],"TotalCount":0}' page total api_args

    while :; do
        api_args=(--Offset "$offset" --Limit "$CVM_PAGE_SIZE")
        [ -n "$region_arg" ] && api_args+=(--region "$region_arg")
        if ! page=$(call_tencent_api cvm DescribeInstances "${api_args[@]}" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "$page" \
            '.InstanceSet += $page.InstanceSet | .TotalCount = $page.TotalCount' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + CVM_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 密钥 ID -> 名称 映射（供列表展示绑定密钥）
_cvm_key_map() {
    local keys
    keys=$(call_tencent_api cvm DescribeKeyPairs 2>/dev/null) || keys='{"KeyPairSet":[]}'
    jq -c '[.KeyPairSet[]? | {key: .KeyId, value: (.KeyName // .KeyId)}] | from_entries' <<<"$keys"
}

# 实例行 jq 过滤器（10 列 TSV；$keys 为密钥映射）
_cvm_instance_jq() {
    cat <<'JQ'
.InstanceSet[] |
. as $i |
(($i.LoginSettings.KeyIds // []) | first) as $kid |
[
    $i.InstanceId,
    ($i.InstanceName // "-"),
    ($i.InstanceState // "-"),
    ($i.InstanceType // "-"),
    ($i.PublicIpAddresses[0] // "-"),
    ($i.PrivateIpAddresses[0] // "-"),
    ($i.Placement.Zone // "-"),
    (if (($i.ExpiredTime // "") | test("^0001")) or (($i.ExpiredTime // "") == "") then "-" else $i.ExpiredTime[0:10] end),
    ($i.InstanceChargeType // "-"),
    (if $kid then ($keys[$kid] // $kid) else "-" end)
]
JQ
}

_CVM_LIST_HEADER="实例ID\t名称\t状态\t规格\t公网IP\t私网IP\t可用区\t到期时间\t计费\t密钥"
# human 表头按终端显示宽度（CJK 记 2 列）手工对齐，与 _CVM_LIST_AKW 的列宽一致
_CVM_LIST_HUMAN_HEADER="实例ID               名称               状态      规格            公网IP         私网IP         可用区      到期时间     计费       密钥"
_CVM_LIST_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-21s  %-18s  %-9s  %-14s  %-15s  %-15s  %-11s  %-11s  %-9s  %s\n", $1, substr($2,1,16), $3, substr($4,1,12), $5, $6, $7, $8, $9, $10}'

# 解析实例 ID（已给出则直通，否则 fzf 选择），stdout 只有实例 ID
# 用法: id=$(_cvm_resolve_instance_id <当前值> <提示语>) || return 1
_cvm_resolve_instance_id() {
    local current=$1 prompt=$2 all candidates
    if ! all=$(cvm_describe_all_instances); then
        echo "错误：无法获取 CVM 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(echo "$all" | jq -r '.InstanceSet[] | "\(.InstanceId) (\(.InstanceName // "无名称")) [\(.InstanceState)]"')
    resolve_from_candidates "$current" "$prompt" "错误：当前地域没有 CVM 实例。" "$candidates"
}

# 解析密钥 ID（接受空/KeyId/KeyName），stdout 只有 KeyId
# 用法: kid=$(_cvm_resolve_key_id <当前值> <提示语>) || return 1
_cvm_resolve_key_id() {
    local current=$1 prompt=$2 keys kid
    if ! keys=$(call_tencent_api cvm DescribeKeyPairs 2>/dev/null); then
        echo "错误：无法获取密钥对列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    if [ -n "$current" ]; then
        if [[ "$current" == skey-* ]]; then
            echo "$current"
            return 0
        fi
        kid=$(echo "$keys" | jq -r --arg n "$current" '.KeyPairSet[]? | select(.KeyName == $n) | .KeyId' | head -1)
        if [ -z "$kid" ]; then
            echo "错误：找不到名为 $current 的密钥对。" >&2
            return 1
        fi
        echo "$kid"
        return 0
    fi

    resolve_from_candidates "" "$prompt" "错误：当前地域没有 SSH 密钥对。" \
        "$(echo "$keys" | jq -r '.KeyPairSet[]? | "\(.KeyId) (\(.KeyName)) [\(.CreatedTime[0:10])]"')"
}

# 密钥名对应的本地私钥路径
_cvm_key_file() {
    echo "${SCRIPT_DATA}/keys/tencent/${profile:-default}/${region:-unknown}/${1}.pem"
}

# 查询实例关键属性（状态/计费/公网IP/登录信息）
# 用法: info=$(_cvm_instance_info <实例ID>) || return 1
_cvm_instance_info() {
    local id=$1 result
    if ! result=$(call_tencent_api cvm DescribeInstances --InstanceIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取实例 $id 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(echo "$result" | jq -r '.TotalCount // 0')" = "0" ]; then
        echo "错误：实例 $id 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    echo "$result" | jq -c '.InstanceSet[0]'
}

# ---------- 实例 ----------

cvm_list() {
    local format=${1:-human}
    local result keymap rows

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if ! result=$(cvm_describe_all_instances); then
        echo "错误：无法获取 CVM 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    keymap=$(_cvm_key_map)
    rows=$(echo "$result" | jq -r --argjson keys "$keymap" "$(_cvm_instance_jq) | @tsv")

    case "$format" in
    json) echo "$result" ;;
    tsv)
        echo -e "$_CVM_LIST_HEADER"
        echo "$rows"
        ;;
    human)
        echo "列出 CVM 实例（地域 ${region:-未知}，共 $(jq -r '.TotalCount // 0' <<<"$result") 台）："
        if [ -z "$rows" ]; then
            echo "没有找到 CVM 实例。"
        else
            echo "$_CVM_LIST_HUMAN_HEADER"
            echo "$rows" | awk "$_CVM_LIST_AKW"
        fi
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "cvm" "get" "$result" "$format"
}

cvm_list_all() {
    local format=${1:-human}
    local regions r result keymap total=0 rows="" all='[]'

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! regions=$(call_tencent_api cvm DescribeRegions 2>/dev/null); then
        echo "错误：无法获取地域列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    keymap=$(_cvm_key_map)
    for r in $(echo "$regions" | jq -r '.RegionSet[]?.Region'); do
        if ! result=$(cvm_describe_all_instances "$r"); then
            echo "警告：地域 $r 查询失败，已跳过。" >&2
            continue
        fi
        [ "$(jq -r '.TotalCount // 0' <<<"$result")" -eq 0 ] && continue
        total=$((total + $(jq -r '.TotalCount' <<<"$result")))
        all=$(jq -c --arg r "$r" --argjson p "$result" \
            '. + [{Region: $r, TotalCount: $p.TotalCount, InstanceSet: $p.InstanceSet}]' <<<"$all")
        if [ "$format" != "json" ]; then
            local prog
            prog="$(_cvm_instance_jq) | [\$r] + . | @tsv"
            rows+="$(echo "$result" | jq -r --arg r "$r" --argjson keys "$keymap" "$prog" 2>/dev/null)"$'\n'
        fi
    done

    case "$format" in
    json) echo "$all" | jq '.' ;;
    tsv)
        echo -e "地域\t$_CVM_LIST_HEADER"
        printf '%s' "$rows"
        ;;
    human)
        echo "全地域 CVM 实例（共 ${total} 台）："
        if [ -z "$rows" ]; then
            echo "没有找到 CVM 实例。"
        else
            echo "地域         $_CVM_LIST_HUMAN_HEADER"
            echo "$rows" | awk 'BEGIN {FS="\t"} NF == 0 {next} {printf "%-12s  %-21s  %-18s  %-9s  %-14s  %-15s  %-15s  %-11s  %-11s  %-9s  %s\n", $1, $2, substr($3,1,16), $4, substr($5,1,12), $6, $7, $8, $9, $10, $11}'
        fi
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "cvm" "get-all" "$rows" "$format"
}

cvm_describe() {
    local instance_id=$1
    local format=${2:-human}
    local id info

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_cvm_resolve_instance_id "$instance_id" "选择要查看的 CVM 实例") || return 1
    info=$(_cvm_instance_info "$id") || return 1

    case "$format" in
    json) echo "$info" | jq '.' ;;
    tsv)
        echo -e "$_CVM_LIST_HEADER"
        echo "{\"InstanceSet\":[$info]}" | jq -r --argjson keys "$(_cvm_key_map)" "$(_cvm_instance_jq) | @tsv"
        ;;
    human)
        jq -r '
            "实例ID     : \(.InstanceId)",
            "名称       : \(.InstanceName // "-")",
            "状态       : \(.InstanceState // "-")",
            "规格       : \(.InstanceType // "-")",
            "系统       : \(.OsName // "-")",
            "镜像ID     : \(.ImageId // "-")",
            "可用区     : \(.Placement.Zone // "-")",
            "公网IP     : \((.PublicIpAddresses // []) | join(", ") | if . == "" then "-" else . end)",
            "私网IP     : \((.PrivateIpAddresses // []) | join(", ") | if . == "" then "-" else . end)",
            "VPC/子网   : \((.VirtualPrivateCloud.VpcId // "-")) / \((.VirtualPrivateCloud.SubnetId // "-"))",
            "安全组     : \((.SecurityGroupIds // []) | join(", ") | if . == "" then "-" else . end)",
            "登录用户   : \(.DefaultLoginUser // "-")  端口: \(.DefaultLoginPort // 22)",
            "绑定密钥   : \((.LoginSettings.KeyIds // []) | join(", ") | if . == "" then "-" else . end)",
            "计费方式   : \(.InstanceChargeType // "-")",
            "到期时间   : \(if (.ExpiredTime // "") | test("^0001") then "-" else (.ExpiredTime // "-") end)",
            "创建时间   : \(.CreatedTime // "-")"
        ' <<<"$info"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "cvm" "describe" "$info" "$format"
}

cvm_start() {
    local instance_id id
    id=$(_cvm_resolve_instance_id "$1" "选择要启动的 CVM 实例") || return 1
    echo "启动 CVM 实例：$id"
    call_api_logged "cvm" "start" "错误：启动实例 $id 失败。" -- \
        cvm StartInstances --InstanceIds "$(jq -nc --arg i "$id" '[$i]')"
}

cvm_stop() {
    local instance_id id info charge_mode stop_args
    id=$(_cvm_resolve_instance_id "$1" "选择要停止的 CVM 实例") || return 1
    info=$(_cvm_instance_info "$id") || return 1
    charge_mode=$(jq -r '.InstanceChargeType // ""' <<<"$info")

    stop_args=(--InstanceIds "$(jq -nc --arg i "$id" '[$i]')")
    # 按量计费实例关机默认继续收费（KEEP_CHARGING），显式改为关机不收费
    [[ "$charge_mode" == POSTPAID* ]] && stop_args+=(--StoppedMode STOP_CHARGING)

    echo "停止 CVM 实例：${id}（状态 $(jq -r '.InstanceState // "-"' <<<"$info")）"
    call_api_logged "cvm" "stop" "错误：停止实例 $id 失败。" -- cvm StopInstances "${stop_args[@]}"
}

cvm_reboot() {
    local id
    id=$(_cvm_resolve_instance_id "$1" "选择要重启的 CVM 实例") || return 1
    echo "重启 CVM 实例：$id"
    call_api_logged "cvm" "reboot" "错误：重启实例 $id 失败。" -- \
        cvm RebootInstances --InstanceIds "$(jq -nc --arg i "$id" '[$i]')"
}

cvm_terminate() {
    local instance_id=$1
    local release_disks=false id info name
    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --release-disks) release_disks=true ;;
        *)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        esac
        shift
    done

    id=$(_cvm_resolve_instance_id "$instance_id" "选择要销毁的 CVM 实例") || return 1
    info=$(_cvm_instance_info "$id") || return 1
    name=$(jq -r '.InstanceName // "-"' <<<"$info")

    confirm_action "销毁 CVM 实例 ${id}（${name}），数据不可恢复；系统盘与弹性公网IP一并释放" || return 1

    local args=(--InstanceIds "$(jq -nc --arg i "$id" '[$i]')")
    [ "$release_disks" = true ] && args+=(--ReleasePrepaidDataDisks true)

    echo "销毁 CVM 实例：$id"
    call_api_del_logged "cvm" "$id" "CVM实例" "错误：销毁实例 $id 失败。" -- \
        cvm TerminateInstances "${args[@]}"
}

cvm_ssh() {
    local instance_id=$1
    local -a remote_cmd
    shift || true
    remote_cmd=("$@")

    local id info ip port user kid key_name key_file
    id=$(_cvm_resolve_instance_id "$instance_id" "选择要 SSH 登录的 CVM 实例") || return 1
    info=$(_cvm_instance_info "$id") || return 1

    ip=$(jq -r '(.PublicIpAddresses // [])[0] // ""' <<<"$info")
    if [ -z "$ip" ]; then
        echo "错误：实例 $id 没有公网 IP，无法直连 SSH（可先绑定 EIP 或走跳板机）。" >&2
        return 1
    fi

    port=$(jq -r '.DefaultLoginPort // 22' <<<"$info")
    user=$(jq -r '.DefaultLoginUser // "root"' <<<"$info")
    kid=$(jq -r '(.LoginSettings.KeyIds // [])[0] // ""' <<<"$info")

    local ssh_args=(-p "$port" -o StrictHostKeyChecking=accept-new)
    if [ -n "$kid" ]; then
        key_name=$(call_tencent_api cvm DescribeKeyPairs --KeyIds "$(jq -nc --arg k "$kid" '[$k]')" 2>/dev/null |
            jq -r '.KeyPairSet[0].KeyName // ""')
        key_file=$(_cvm_key_file "$key_name")
        if [ -f "$key_file" ]; then
            ssh_args+=(-i "$key_file")
        else
            echo "警告：实例绑定了密钥 ${key_name:-$kid}，但本地私钥不存在：$key_file" >&2
            echo "      将按默认 SSH 密钥/密码方式登录。" >&2
        fi
    fi

    echo "SSH 连接：${user}@${ip}:${port}"
    if [ ${#remote_cmd[@]} -gt 0 ]; then
        ssh "${ssh_args[@]}" "${user}@${ip}" "${remote_cmd[@]}"
    else
        ssh "${ssh_args[@]}" "${user}@${ip}"
    fi
}

cvm_regions() {
    local result
    if ! result=$(call_tencent_api cvm DescribeRegions); then
        echo "错误：无法获取地域列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    format_output "$result" "${1:-human}" "cvm" "regions" \
        "地域\t名称\t状态" \
        '.RegionSet[]? | [.Region, .RegionName, .RegionState] | @tsv' \
        'BEGIN {FS="\t"} {printf "%-16s  %-12s  %s\n", $1, $2, $3}' \
        "没有找到地域。" "CVM 支持的地域：" \
        '地域             名称         状态'
}

# ---------- SSH 密钥对 ----------

cvm_key_list() {
    local format=${1:-human}
    local result
    if ! result=$(call_tencent_api cvm DescribeKeyPairs); then
        echo "错误：无法获取 SSH 密钥对列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "cvm" "get-key" \
        "密钥ID\t名称\t创建时间\t描述" \
        '.KeyPairSet[]? | [.KeyId, .KeyName, (.CreatedTime[0:19]), (if (.Description // "") == "" then "-" else .Description end)] | @tsv' \
        'BEGIN {FS="\t"} {printf "%-18s  %-18s  %-20s  %s\n", $1, $2, $3, $4}' \
        "没有找到 SSH 密钥对。" "列出 SSH 密钥对：" \
        '密钥ID              名称                 创建时间               描述'
}

cvm_key_create() {
    local key_name=$1 result key_file
    if [ -z "$key_name" ]; then
        echo "错误：需要提供密钥对名称。" >&2
        echo "用法：$0 cvm add-key <名称>" >&2
        return 1
    fi
    _cvm_validate_key_name "$key_name" || return 1

    echo "创建 SSH 密钥对：$key_name"
    # ProjectId 文档标可选，但 tccli 3.1.205 会把它当必填参数校验，故显式传 0（默认项目）
    if ! result=$(call_tencent_api cvm CreateKeyPair --KeyName "$key_name" --ProjectId 0); then
        echo "错误：创建密钥对失败。" >&2
        return 1
    fi

    key_file=$(_cvm_key_file "$key_name")
    mkdir -p "$(dirname "$key_file")"
    (umask 077 && echo "$result" | jq -r '.KeyPair.PrivateKey' >"$key_file")
    chmod 600 "$key_file"

    echo "$result" | jq 'del(.KeyPair.PrivateKey)'
    echo "私钥已保存：${key_file}（权限 600，腾讯云不再提供第二次下载）"
    log_result "${profile:-}" "${region:-}" "cvm" "add-key" "$result"
}

cvm_key_import() {
    local key_name=$1
    local source=$2
    local public_key=""

    if [ -z "$key_name" ]; then
        echo "错误：需要提供密钥对名称。" >&2
        echo "用法：$0 cvm set-key <名称> <公钥内容|公钥文件|github:用户名>" >&2
        return 1
    fi
    if [ -z "$source" ]; then
        echo "错误：需要提供公钥内容、公钥文件路径或 github:用户名。" >&2
        return 1
    fi
    _cvm_validate_key_name "$key_name" || return 1

    case "$source" in
    github:*)
        local github_user=${source#github:}
        echo "从 GitHub 获取公钥：https://github.com/${github_user}.keys"
        public_key=$(curl -fsSL "https://github.com/${github_user}.keys" 2>/dev/null | head -1)
        if [ -z "$public_key" ]; then
            echo "错误：无法从 GitHub 获取公钥，请检查用户名。" >&2
            return 1
        fi
        ;;
    *ssh-* | *ecdsa-*)
        public_key=$source
        ;;
    *)
        if [ -f "$source" ]; then
            public_key=$(head -1 "$source")
        else
            echo "错误：既不是公钥内容，也不是存在的文件：$source" >&2
            return 1
        fi
        ;;
    esac

    if ! [[ "$public_key" =~ ^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com)[[:space:]] ]]; then
        echo "错误：公钥格式无效，应以 ssh-rsa / ssh-ed25519 / ecdsa-sha2-nistp256 等开头。" >&2
        return 1
    fi

    echo "导入 SSH 密钥对：$key_name"
    call_api_logged "cvm" "set-key" "错误：导入密钥对失败。" -- \
        cvm ImportKeyPair --KeyName "$key_name" --ProjectId 0 --PublicKey "$public_key"
}

cvm_key_delete() {
    local key_id
    key_id=$(_cvm_resolve_key_id "$1" "选择要删除的 SSH 密钥对") || return 1

    local key_name
    key_name=$(call_tencent_api cvm DescribeKeyPairs --KeyIds "$(jq -nc --arg k "$key_id" '[$k]')" 2>/dev/null |
        jq -r '.KeyPairSet[0].KeyName // "-"')

    confirm_action "删除 SSH 密钥对 ${key_name}（${key_id}），已绑定实例将失去该密钥登录能力" || return 1

    echo "删除 SSH 密钥对：$key_id"
    call_api_del_logged "cvm" "$key_id" "SSH密钥对($key_name)" "错误：删除密钥对失败。" -- \
        cvm DeleteKeyPairs --KeyIds "$(jq -nc --arg k "$key_id" '[$k]')" || return 1

    # 本地私钥同步清理，避免留下已失效的凭证文件
    local key_file
    key_file=$(_cvm_key_file "$key_name")
    if [ -f "$key_file" ]; then
        rm -f "$key_file"
        echo "已删除本地私钥：$key_file"
    fi
}

# 绑定/解绑共用：实例未关机时需二次确认强制关机
# 用法: _cvm_key_bind <attach|detach> <实例ID> <密钥ID|名称>
_cvm_key_bind() {
    local action=$1 instance_arg=$2 key_arg=$3
    local id kid info state force=false api_msg

    id=$(_cvm_resolve_instance_id "$instance_arg" "选择目标 CVM 实例") || return 1
    kid=$(_cvm_resolve_key_id "$key_arg" "选择 SSH 密钥对") || return 1
    info=$(_cvm_instance_info "$id") || return 1
    state=$(jq -r '.InstanceState // ""' <<<"$info")

    if [ "$state" != "STOPPED" ]; then
        echo "实例 $id 当前状态为 ${state}，绑定/解绑要求实例已关机。" >&2
        confirm_action "强制关机后再执行（实例关机，操作完成后需手动启动）" || return 1
        force=true
    fi

    if [ "$action" = "attach" ]; then
        api_msg="错误：绑定密钥失败。"
        echo "绑定密钥 $kid 到实例 $id"
        call_api_logged "cvm" "key-attach" "$api_msg" -- \
            cvm AssociateInstancesKeyPairs \
            --InstanceIds "$(jq -nc --arg i "$id" '[$i]')" \
            --KeyIds "$(jq -nc --arg k "$kid" '[$k]')" \
            --ForceStop "$force"
    else
        api_msg="错误：解绑密钥失败。"
        echo "从实例 $id 解绑密钥 $kid"
        call_api_logged "cvm" "key-detach" "$api_msg" -- \
            cvm DisassociateInstancesKeyPairs \
            --InstanceIds "$(jq -nc --arg i "$id" '[$i]')" \
            --KeyIds "$(jq -nc --arg k "$kid" '[$k]')" \
            --ForceStop "$force"
    fi
}

cvm_key_attach() {
    _cvm_key_bind attach "$1" "$2"
}

cvm_key_detach() {
    _cvm_key_bind detach "$1" "$2"
}

# 修改实例名称
# 用法: set [<实例ID>] [<新名称>]
cvm_set() {
    local instance_id new_name=${2:-}

    instance_id=$(_cvm_resolve_instance_id "$1" "选择要改名的 CVM 实例") || return 1
    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的实例名称: " new_name
        if [ -z "${new_name}" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    echo "修改实例名称：${instance_id} -> ${new_name}"
    call_api_logged "cvm" "set" "错误：修改实例名称失败。" -- \
        cvm ModifyInstancesAttribute \
        --InstanceIds "$(jq -nc --arg i "${instance_id}" '[$i]')" \
        --InstanceName "${new_name}"
}

# ---------- 批量执行（TAT 自动化助手） ----------

# 在批量实例上执行命令：按地域分别提交 TAT RunCommand，再轮询执行结果
# 用法: run <命令> [--regions r1,r2] [--ids i1,i2] [--timeout 秒] [--user 用户名]
#                 [--command-type SHELL|POWERSHELL|BAT] [--dry-run]
# 说明:
# - 先用 DescribeAutomationAgentStatus 过滤：agent 必须 Online，且 Linux 对应 SHELL、
#   Windows 对应 POWERSHELL/BAT（TAT 只要批次里有一台不匹配就整批拒绝）
# - 只挑 RUNNING 实例；单次上限 100 台，超过自动分批
# - 命令以 base64 传入；默认 root、工作目录 /root
# - 任一实例非 SUCCESS 时整体退出码为 1
cvm_run() {
    local command=${1:-}
    shift || true
    local regions_arg="" ids_arg="" timeout=600 run_user="" dry_run=false command_type=SHELL
    local ignore_errors=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --regions) regions_arg=$2; shift ;;
        --ids) ids_arg=$2; shift ;;
        --timeout) timeout=$2; shift ;;
        --user) run_user=$2; shift ;;
        --command-type) command_type=${2^^}; shift ;;
        --dry-run) dry_run=true ;;
        --ignore-errors) ignore_errors=true ;;
        *)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        esac
        shift
    done

    if [ -z "${command}" ]; then
        echo "错误：需要执行的命令。" >&2
        echo "用法：$0 cvm run '<命令>' [--regions r1,r2] [--ids i1,i2] [--timeout 600] [--command-type SHELL] [--dry-run]" >&2
        return 1
    fi
    case "${command_type}" in
    SHELL | POWERSHELL | BAT) ;;
    *)
        echo "错误：--command-type 只支持 SHELL / POWERSHELL / BAT。" >&2
        return 1
        ;;
    esac
    if ! [[ "${timeout}" =~ ^[0-9]+$ ]] || [ "${timeout}" -lt 1 ] || [ "${timeout}" -gt 86400 ]; then
        echo "错误：--timeout 需为 1-86400 的整数。" >&2
        return 1
    fi

    # 命令类型与 agent 环境必须匹配
    local want_env=Linux
    [ "${command_type}" != "SHELL" ] && want_env=Windows

    local -a regions=()
    if [ -n "${regions_arg}" ]; then
        IFS=',' read -r -a regions <<<"${regions_arg}"
    else
        regions=("${region:-ap-guangzhou}")
    fi

    declare -A region_ids=() region_detail=()
    local -a run_regions=()
    local r all ids_filter agents keep_ids keep_detail skipped iid iname aenv astat

    for r in "${regions[@]}"; do
        if ! all=$(cvm_describe_all_instances "${r}"); then
            echo "警告：地域 ${r} 查询实例失败，跳过。" >&2
            continue
        fi
        if [ -n "${ids_arg}" ]; then
            ids_filter=$(jq -r --arg ids "${ids_arg}" \
                '.InstanceSet[]? | select(.InstanceId as $i | ($ids | split(",")) | index($i)) | "\(.InstanceId)\t\(.InstanceName // "-")"' <<<"${all}")
        else
            ids_filter=$(jq -r '.InstanceSet[]? | select(.InstanceState == "RUNNING") | "\(.InstanceId)\t\(.InstanceName // "-")"' <<<"${all}")
        fi
        if [ -z "${ids_filter}" ]; then
            echo "提示：地域 ${r} 没有可执行的目标实例（未指定 --ids 时只取 RUNNING）。" >&2
            continue
        fi

        # 查 agent 状态，按环境与在线状态过滤
        local ids_json
        ids_json=$(awk -F'\t' '{print $1}' <<<"${ids_filter}" | jq -R . | jq -sc .)
        if ! agents=$(call_tencent_api tat DescribeAutomationAgentStatus \
            --InstanceIds "${ids_json}" --region "${r}" 2>/dev/null); then
            echo "警告：地域 ${r} 查询 TAT agent 状态失败，跳过。" >&2
            continue
        fi

        unset agent_env agent_status
        declare -A agent_env=() agent_status=()
        while IFS=$'\t' read -r iid aenv astat; do
            [ -n "${iid}" ] && agent_env[$iid]=$aenv && agent_status[$iid]=$astat
        done < <(jq -r '.AutomationAgentSet[]? | "\(.InstanceId)\t\(.Environment // "Unknown")\t\(.AgentStatus // "Unknown")"' <<<"${agents}")

        keep_ids=""
        keep_detail=""
        skipped=""
        while IFS=$'\t' read -r iid iname; do
            [ -z "${iid}" ] && continue
            aenv=${agent_env[$iid]:-Unknown}
            astat=${agent_status[$iid]:-Unknown}
            if [ "${astat}" != "Online" ]; then
                skipped+="    ${iid} ${iname} — agent ${astat}"$'\n'
                continue
            fi
            if [ "${aenv}" != "${want_env}" ]; then
                skipped+="    ${iid} ${iname} — ${aenv}（需 ${want_env}）"$'\n'
                continue
            fi
            keep_ids+="${iid} "
            keep_detail+="${iid}"$'\t'"${iname}"$'\n'
        done <<<"${ids_filter}"

        if [ -n "${skipped}" ]; then
            echo "提示：地域 ${r} 跳过以下实例：" >&2
            printf '%s' "${skipped}" >&2
        fi
        if [ -z "${keep_ids}" ]; then
            echo "提示：地域 ${r} 过滤后没有可执行实例。" >&2
            continue
        fi

        region_ids[$r]=${keep_ids}
        region_detail[$r]=${keep_detail}
        run_regions+=("$r")
    done

    if [ ${#run_regions[@]} -eq 0 ]; then
        echo "错误：没有找到可执行的目标实例（类型 ${command_type} 需 ${want_env} + Agent Online）。" >&2
        return 1
    fi

    local total=0
    for r in "${run_regions[@]}"; do
        total=$((total + $(awk -F'\t' 'NF' <<<"${region_detail[$r]}" | wc -l | tr -d ' ')))
    done

    if [ "${dry_run}" = true ]; then
        echo "将要执行的目标（共 ${total} 台，dry-run 未执行）："
        echo "命令类型：${command_type}（目标环境 ${want_env}）"
        echo "命令：${command}"
        for r in "${run_regions[@]}"; do
            local cnt
            cnt=$(awk -F'\t' 'NF' <<<"${region_detail[$r]}" | wc -l | tr -d ' ')
            echo "  ${r}（${cnt} 台）："
            awk -F'\t' 'NF == 0 {next} {printf "    %-20s %s\n", $1, $2}' <<<"${region_detail[$r]}"
        done
        return 0
    fi

    local content_b64
    content_b64=$(printf '%s' "${command}" | base64 | tr -d '\n')

    local -a invocations=()
    local -a ids=() batch=()
    local offset inv submit_failed=0 one

    for r in "${run_regions[@]}"; do
        read -r -a ids <<<"${region_ids[$r]}"
        offset=0
        while [ "${offset}" -lt "${#ids[@]}" ]; do
            batch=("${ids[@]:offset:100}")
            offset=$((offset + 100))

            if inv=$(_cvm_run_submit "${r}" "${batch[@]}"); then
                invocations+=("${r}|${inv}")
                echo "已提交：${r}（${#batch[@]} 台）InvocationId=${inv}"
                continue
            fi

            # 整批被拒（常见：批次里混了 Windows / agent 离线）→ 拆成单台逐个提交
            if [ ${#batch[@]} -gt 1 ]; then
                echo "警告：地域 ${r} 整批提交被拒，改为逐台提交。" >&2
                for one in "${batch[@]}"; do
                    if inv=$(_cvm_run_submit "${r}" "${one}"); then
                        invocations+=("${r}|${inv}")
                        echo "  已提交：${r} ${one}"
                    else
                        echo "  跳过：${r} ${one}（提交失败）" >&2
                        submit_failed=$((submit_failed + 1))
                    fi
                done
            else
                echo "  跳过：${r} ${batch[0]}（提交失败）" >&2
                submit_failed=$((submit_failed + 1))
            fi
        done
    done

    if [ ${#invocations[@]} -eq 0 ]; then
        echo "错误：没有任何任务提交成功（失败 ${submit_failed} 台）。" >&2
        [ "${ignore_errors}" = true ] && return 0
        return 1
    fi
    if [ "${submit_failed}" -gt 0 ]; then
        echo "警告：${submit_failed} 台未能提交，已跳过。" >&2
    fi

    local deadline
    deadline=$(( $(date +%s) + timeout + 180 ))
    local failed=0 succeeded=0 entry region_name iv tasks pending

    for entry in "${invocations[@]}"; do
        region_name=${entry%%|*}
        iv=${entry##*|}
        echo
        echo "===== ${region_name} 执行结果（${iv}）====="

        while :; do
            if ! tasks=$(call_tencent_api tat DescribeInvocationTasks \
                --Filters "[{\"Name\":\"invocation-id\",\"Values\":[\"${iv}\"]}]" \
                --Limit 100 --region "${region_name}" 2>/dev/null); then
                echo "警告：查询 ${region_name} 执行结果失败。" >&2
                break
            fi
            pending=$(jq '[.InvocationTaskSet[]? | select(.TaskStatus == "RUNNING" or .TaskStatus == "PENDING")] | length' <<<"${tasks}")
            [ "${pending}" -eq 0 ] && break
            if [ "$(date +%s)" -ge "${deadline}" ]; then
                echo "警告：等待 ${region_name} 执行结果超时，以下为当前状态。" >&2
                break
            fi
            sleep 3
        done

        jq -r '.InvocationTaskSet[]? |
            "\(.TaskStatus)\t\(.InstanceId)\texit=\(.TaskResult.ExitCode // "-")\t\(.TaskResult.Output // "")"' \
            <<<"${tasks}" | while IFS=$'\t' read -r status instance_id exit_code output; do
            printf '  %-10s %-20s %s\n' "${status}" "${instance_id}" "${exit_code}"
            if [ -n "${output}" ]; then
                printf '%s' "${output}" | _cvm_b64_decode | sed 's/^/      /' | head -30
            fi
        done

        local ok bad
        ok=$(jq '[.InvocationTaskSet[]? | select(.TaskStatus == "SUCCESS")] | length' <<<"${tasks}")
        bad=$(jq '[.InvocationTaskSet[]? | select(.TaskStatus != "SUCCESS")] | length' <<<"${tasks}")
        succeeded=$((succeeded + ok))
        failed=$((failed + bad))
        echo "  汇总：成功 ${ok} / 未成功 ${bad}"
    done

    echo
    echo "总计：成功 ${succeeded} 台，未成功 ${failed} 台，未提交 ${submit_failed} 台"
    if [ $((failed + submit_failed)) -gt 0 ]; then
        [ "${ignore_errors}" = true ] && { echo "（--ignore-errors：忽略失败，退出码 0）"; return 0; }
        return 1
    fi
    return 0
}

# 提交一批 TAT 任务，成功时 stdout 只有 InvocationId
# 用法: inv=$(_cvm_run_submit <地域> <实例ID...>) || 失败
_cvm_run_submit() {
    local r=$1
    shift
    local ids_json submitted inv
    ids_json=$(printf '%s\n' "$@" | jq -R . | jq -sc .)

    local -a args=(--InstanceIds "${ids_json}" --CommandType "${command_type}" \
        --CommandName "deploy-sh" --Content "${content_b64}" \
        --Timeout "${timeout}" --SaveCommand false)
    [ -n "${run_user}" ] && args+=(--Username "${run_user}")

    if ! submitted=$(call_tencent_api tat RunCommand "${args[@]}" --region "${r}" 2>&1); then
        echo "  提交失败（${r}）：${submitted}" >&2
        return 1
    fi
    inv=$(jq -r '.InvocationId // empty' <<<"${submitted}")
    if [ -z "${inv}" ]; then
        echo "  提交未返回 InvocationId（${r}）：${submitted}" >&2
        return 1
    fi
    echo "${inv}"
}

# TAT 的 TaskResult.Output 是 base64；GNU 用 -d，BSD/macOS 用 -D
_cvm_b64_decode() {
    if printf 'aGVsbG8K' | base64 -d >/dev/null 2>&1; then
        base64 -d
    else
        base64 -D
    fi
}
