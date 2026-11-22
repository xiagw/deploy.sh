#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# 文件存储 CFS（NFS / CIFS 共享文件系统与挂载点）

CFS_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_cfs_help() {
    echo "CFS (文件存储) 操作："
    echo "  get [format]                                         - 列出文件系统（json/tsv/human）"
    echo "  add <名称> [协议] [VPC ID] [子网 ID] --zone <可用区> - 创建文件系统（必填参数缺失会逐项报错）"
    echo "  set [<文件系统ID>] [<新名称>]                         - 修改文件系统名称"
    echo "  del [<文件系统ID>]                                   - 删除文件系统（需二次确认）"
    echo "  get-mount [<文件系统ID>] [format]                    - 列出挂载点（文件系统ID可选，fzf 选择）"
    echo
    echo "add 参数："
    echo "  <名称>                - 必填，文件系统名称"
    echo "  [协议]                - 可选，NFS（默认）| CIFS；CIFS 仅部分地域/可用区支持"
    echo "  [VPC ID]              - 必填，文件系统必须创建在私有网络中"
    echo "  [子网 ID]             - 必填，必须与 VPC 同属当前地域"
    echo "  --zone <可用区>       - 必填，如 ap-guangzhou-3（CreateCfsFileSystem 的 Zone 无默认值）"
    echo "  --pgroup-id <ID>      - 可选，权限组，默认 pgroupbasic（腾讯云默认权限组）"
    echo "  --storage-type <类型> - 可选，SD 通用标准型（默认）| HP 通用性能型"
    echo
    echo "示例："
    echo "  $0 cfs get"
    echo "  $0 cfs get json | jq '.FileSystems[].FileSystemId'"
    echo "  $0 cfs add my-cfs NFS vpc-xxxxxxxx subnet-xxxxxxxx --zone ap-guangzhou-3"
    echo "  $0 cfs add my-cifs CIFS vpc-xxxxxxxx subnet-xxxxxxxx --zone ap-guangzhou-3"
    echo "  $0 cfs get-mount cfs-xxxxxxxx"
    echo "  $0 cfs del cfs-xxxxxxxx"
    echo
    echo "注意：无参数时通过 fzf 交互选择；VPC/子网 ID 从 '$0 vpc list' / '$0 vpc subnet-list' 获取。"
}

handle_cfs_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) cfs_list "$@" ;;
    add) cfs_create "$@" ;;
    set) cfs_set "$@" ;;
    del) cfs_delete "$@" ;;
    get-mount) cfs_mount_list "$@" ;;
    help | -h | --help) show_cfs_help ;;
    *)
        echo "错误：未知的 CFS 操作：${operation}" >&2
        show_cfs_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取全量文件系统（DescribeCfsFileSystems 翻页参数 Offset/Limit，页大小上限 100）
# 契约: stdout 为 {"FileSystems":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
cfs_describe_all() {
    local offset=0 page total merged='{"FileSystems":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api cfs DescribeCfsFileSystems \
            --Offset "$offset" --Limit "$CFS_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        merged=$(jq -c --argjson page "$page" \
            '.FileSystems += $page.FileSystems | .TotalCount = $page.TotalCount' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + CFS_PAGE_SIZE))
        [ "$offset" -ge "$total" ] && break
    done

    echo "$merged"
}

# 文件系统行 jq 过滤器（8 列 TSV；容量按 GiB）
_cfs_list_jq() {
    cat <<'JQ'
.FileSystems[]? |
[
    .FileSystemId,
    (.FsName // "-"),
    (if .LifeCycleState == "available" then "AVAILABLE" elif .LifeCycleState == "creating" then "CREATING" elif .LifeCycleState == "mounting" then "MOUNTING" elif .LifeCycleState == "create_failed" then "FAILED" elif .LifeCycleState == "unserviced" then "UNSERVICED" elif .LifeCycleState == "upgrading" then "UPGRADING" elif .LifeCycleState == "deleting" then "DELETING" else (.LifeCycleState // "-") end),
    (.Protocol // "-"),
    ((((.SizeByte // 0) / 1073741824) * 10 | floor) / 10 | tostring),
    (if (.SizeLimit // 0) > 0 then (.SizeLimit | tostring) elif (.Capacity // 0) > 0 then (.Capacity | tostring) else "-" end),
    (if (.CreationTime // "") == "" then "-" else .CreationTime end),
    (.Zone // "-")
]
JQ
}

# 挂载点行 jq 过滤器（6 列 TSV）
_cfs_mount_jq() {
    cat <<'JQ'
.MountTargets[]? |
[
    .MountTargetId,
    (.IpAddress // "-"),
    (if .LifeCycleState == "available" then "AVAILABLE" elif .LifeCycleState == "creating" then "CREATING" elif .LifeCycleState == "deleting" then "DELETING" elif .LifeCycleState == "create_failed" then "FAILED" else (.LifeCycleState // "-") end),
    (.VpcId // "-"),
    (.SubnetId // "-"),
    (.NetworkInterface // "-")
]
JQ
}

_CFS_LIST_HEADER="文件系统ID\t名称\t状态\t协议\t已用(GiB)\t配额(GiB)\t创建时间\t可用区"
_CFS_LIST_HUMAN_HEADER="文件系统ID        名称                状态          协议     已用GiB     配额GiB     创建时间              可用区"
_CFS_LIST_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-16s  %-18s  %-12s  %-7s  %-10s  %-10s  %-20s  %s\n", $1, substr($2,1,16), $3, $4, $5, $6, $7, $8}'

_CFS_MOUNT_HEADER="挂载点ID\tIP 地址\t状态\tVPC\t子网\t网络"
_CFS_MOUNT_HUMAN_HEADER="挂载点ID         IP 地址           状态          VPC              子网             网络"
_CFS_MOUNT_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-15s  %-16s  %-12s  %-15s  %-15s  %s\n", $1, $2, $3, $4, $5, $6}'

# 解析文件系统 ID（已给出则直通，否则 fzf 选择），stdout 只有文件系统 ID
# 用法: id=$(_cfs_resolve_fs_id <当前值> <提示语>) || return 1
_cfs_resolve_fs_id() {
    local current=$1 prompt=$2 all candidates
    if ! all=$(cfs_describe_all); then
        echo "错误：无法获取 CFS 文件系统列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    candidates=$(echo "$all" | jq -r '.FileSystems[] |
        "\(.FileSystemId) (\(.FsName // "无名称")) [\(if .LifeCycleState == "available" then "可用" else (.LifeCycleState // "-") end)]"')
    resolve_from_candidates "$current" "$prompt" "错误：当前地域没有 CFS 文件系统。" "$candidates"
}

# 读取一个 flag 的值（缺失或下一项以 - 开头则报错）
# 用法: _cfs_flag_value <参数名> <剩余参数个数> <值>
_cfs_flag_value() {
    local name=$1 count=$2 value=$3
    if [ "$count" -lt 2 ] || [ -z "$value" ] || [[ "$value" == -* ]]; then
        echo "错误：${name} 需要一个值。" >&2
        return 1
    fi
    echo "$value"
}

# ---------- 文件系统 ----------

cfs_list() {
    local format=${1:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    if ! result=$(cfs_describe_all); then
        echo "错误：无法获取 CFS 文件系统列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "cfs" "get" \
        "$_CFS_LIST_HEADER" \
        "$(_cfs_list_jq) | @tsv" \
        "$_CFS_LIST_AKW" \
        "没有找到 CFS 文件系统。" \
        "列出 CFS 文件系统（地域 ${region:-未知}，共 $(jq -r '.TotalCount // 0' <<<"$result") 个）：" \
        "$_CFS_LIST_HUMAN_HEADER"
}

cfs_create() {
    local name="" protocol="NFS" vpc_id="" subnet_id=""
    local zone="" pgroup_id="pgroupbasic" storage_type="SD"
    local -a positional=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --zone) zone=$(_cfs_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --pgroup-id) pgroup_id=$(_cfs_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        --storage-type) storage_type=$(_cfs_flag_value "$1" "$#" "${2:-}") || return 1; shift ;;
        -*)
            echo "错误：未知参数：${1}" >&2
            echo "用法：$0 cfs add <名称> [协议] [VPC ID] [子网 ID] --zone <可用区>（详见 '$0 cfs help'）" >&2
            return 1
            ;;
        *) positional+=("$1") ;;
        esac
        shift
    done

    name=${positional[0]:-}
    [ ${#positional[@]} -ge 2 ] && protocol=${positional[1]}
    [ ${#positional[@]} -ge 3 ] && vpc_id=${positional[2]}
    [ ${#positional[@]} -ge 4 ] && subnet_id=${positional[3]}
    if [ ${#positional[@]} -gt 4 ]; then
        echo "错误：多余的位置参数：${positional[*]:4}" >&2
        return 1
    fi

    local missing=()
    [ -z "$name" ] && missing+=("<名称>")
    [ -z "$vpc_id" ] && missing+=("<VPC ID>")
    [ -z "$subnet_id" ] && missing+=("<子网 ID>")
    [ -z "$zone" ] && missing+=("--zone <可用区>")
    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：缺少必填参数（API CreateCfsFileSystem 要求，脚本不提供默认值）：" >&2
        printf '  %s\n' "${missing[@]}" >&2
        echo "用法：$0 cfs add <名称> [协议 NFS|CIFS] <VPC ID> <子网 ID> --zone <可用区>" >&2
        return 1
    fi

    case "$protocol" in
    NFS | CIFS) ;;
    *)
        echo "错误：协议只能是 NFS 或 CIFS（当前值：${protocol}）。" >&2
        return 1
        ;;
    esac
    case "$storage_type" in
    SD | HP) ;;
    *)
        echo "错误：--storage-type 只能是 SD（通用标准型）或 HP（通用性能型）。" >&2
        return 1
        ;;
    esac

    echo "创建 CFS 文件系统：${name}（协议 ${protocol}，${storage_type}，可用区 ${zone}，VPC ${vpc_id} / 子网 ${subnet_id}）"
    call_api_logged "cfs" "add" "错误：创建 CFS 文件系统失败。" -- \
        cfs CreateCfsFileSystem \
        --Zone "$zone" \
        --NetInterface VPC \
        --PGroupId "$pgroup_id" \
        --Protocol "$protocol" \
        --StorageType "$storage_type" \
        --FsName "$name" \
        --VpcId "$vpc_id" \
        --SubnetId "$subnet_id"
}

cfs_delete() {
    local file_system_id=$1
    local id detail name state

    id=$(_cfs_resolve_fs_id "$file_system_id" "选择要删除的 CFS 文件系统") || return 1
    if ! detail=$(call_tencent_api cfs DescribeCfsFileSystems --FileSystemId "$id" 2>/dev/null); then
        echo "错误：无法获取文件系统 ${id} 的信息。请检查您的凭证和权限。" >&2
        return 1
    fi
    name=$(jq -r '.FileSystems[0].FsName // "-"' <<<"$detail")
    state=$(jq -r '.FileSystems[0].LifeCycleState // "-"' <<<"$detail")

    confirm_action "删除 CFS 文件系统 ${id}（${name}，状态 ${state}），其上数据不可恢复，请先卸载所有挂载点" || return 1

    echo "删除 CFS 文件系统：${id}"
    call_api_del_logged "cfs" "$id" "CFS文件系统(${name})" "错误：删除文件系统 ${id} 失败。" -- \
        cfs DeleteCfsFileSystem --FileSystemId "$id"
}

# ---------- 挂载点 ----------

cfs_mount_list() {
    local fs_id=$1
    local format=${2:-human}
    local result

    # 允许省略文件系统 ID，直接以格式开头：get-mount json
    if is_output_format "$fs_id"; then
        format=$fs_id
        fs_id=""
    fi

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    fs_id=$(_cfs_resolve_fs_id "$fs_id" "选择要查看挂载点的 CFS 文件系统") || return 1

    if ! result=$(call_tencent_api cfs DescribeMountTargets --FileSystemId "$fs_id" 2>/dev/null); then
        echo "错误：无法获取文件系统 ${fs_id} 的挂载点列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "cfs" "get-mount" \
        "$_CFS_MOUNT_HEADER" \
        "$(_cfs_mount_jq) | @tsv" \
        "$_CFS_MOUNT_AKW" \
        "没有找到挂载点。" \
        "列出文件系统 ${fs_id} 的挂载点（共 $(jq -r '.NumberOfMountTargets // 0' <<<"$result") 个）：" \
        "$_CFS_MOUNT_HUMAN_HEADER"
}

# 修改文件系统名称
# 用法: set [<文件系统ID>] [<新名称>]
cfs_set() {
    local fs_id new_name=${2:-}

    fs_id=$(_cfs_resolve_fs_id "$1" "选择要改名的 CFS 文件系统") || return 1
    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的文件系统名称: " new_name
        if [ -z "${new_name}" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    echo "修改文件系统名称：${fs_id} -> ${new_name}"
    call_api_logged "cfs" "set" "错误：修改文件系统名称失败。" -- \
        cfs UpdateCfsFileSystemName --FileSystemId "${fs_id}" --FsName "${new_name}"
}
