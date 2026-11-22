#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# TCR（容器镜像服务，企业版实例）

TCR_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_tcr_help() {
    echo "TCR (容器镜像服务) 操作："
    echo "  get [format]                                     - 列出当前地域企业版实例（json/tsv/human）"
    echo "  get-ns [<实例ID>] [format]                       - 列出命名空间"
    echo "  get-repo [<实例ID>] [<命名空间>] [format]         - 列出镜像仓库"
    echo "  get-tag [<实例ID>] [<命名空间>] [<仓库名>] [format] - 列出镜像 tag"
    echo "  add-ns [<实例ID>] <命名空间>                     - 创建命名空间（默认私有）"
    echo "  del-ns [<实例ID>] <命名空间>                     - 删除命名空间（需为空）"
    echo "  add-repo [<实例ID>] <命名空间> <仓库名>           - 创建镜像仓库"
    echo "  del-repo [<实例ID>] <命名空间> <仓库名>           - 删除镜像仓库（含全部镜像）"
    echo "  login [<实例ID>]                                 - 取临时登录凭证，打印 docker login 命令"
    echo
    echo "示例："
    echo "  $0 tcr get"
    echo "  $0 tcr get json | jq '.Registries[].RegistryId'"
    echo "  $0 tcr get-ns tcr-xxxxxxxx"
    echo "  $0 tcr get-repo tcr-xxxxxxxx my-ns"
    echo "  $0 tcr get-tag tcr-xxxxxxxx my-ns my-repo"
    echo "  $0 tcr add-ns tcr-xxxxxxxx my-ns"
    echo "  $0 tcr add-repo tcr-xxxxxxxx my-ns my-repo"
    echo "  $0 tcr del-repo tcr-xxxxxxxx my-ns my-repo"
    echo "  $0 tcr login tcr-xxxxxxxx"
    echo
    echo "注意："
    echo "  - get 只列企业版实例（DescribeInstances）；个人版实例无法通过该接口枚举，无实例时输出为空。"
    echo "  - login 用 CreateInstanceToken 申请临时凭证（有效期 1 小时），只打印命令，不执行 docker login。"
    echo "  - 无参数时通过 fzf 交互选择。"
}

handle_tcr_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) tcr_list "$@" ;;
    get-ns) tcr_ns_list "$@" ;;
    get-repo) tcr_repo_list "$@" ;;
    get-tag) tcr_tag_list "$@" ;;
    add-ns) tcr_ns_create "$@" ;;
    del-ns) tcr_ns_delete "$@" ;;
    add-repo) tcr_repo_create "$@" ;;
    del-repo) tcr_repo_delete "$@" ;;
    login) tcr_login "$@" ;;
    help | -h | --help) show_tcr_help ;;
    *)
        echo "错误：未知的 TCR 操作：${operation}" >&2
        show_tcr_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取当前地域企业版实例（DescribeInstances 单页上限 100）
# 契约: stdout 为 {"Registries":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
tcr_describe_all_instances() {
    local offset=0 page count total merged='{"Registries":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api tcr DescribeInstances --Offset "$offset" --Limit "$TCR_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        count=$(jq -r '(.Registries // []) | length' <<<"$page")
        merged=$(jq -c --argjson page "$page" \
            '.Registries += ($page.Registries // []) | .TotalCount = ($page.TotalCount // (.Registries | length))' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + TCR_PAGE_SIZE))
        [[ "$count" -eq 0 || "$offset" -ge "$total" ]] && break
    done

    echo "$merged"
}

# 分页拉取命名空间
# 用法: tcr_describe_all_namespaces <实例ID>
tcr_describe_all_namespaces() {
    local registry_id=$1
    local offset=0 page count total merged='{"NamespaceList":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api tcr DescribeNamespaces \
            --RegistryId "$registry_id" --Offset "$offset" --Limit "$TCR_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        count=$(jq -r '(.NamespaceList // []) | length' <<<"$page")
        merged=$(jq -c --argjson page "$page" \
            '.NamespaceList += ($page.NamespaceList // []) | .TotalCount = ($page.TotalCount // (.NamespaceList | length))' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + TCR_PAGE_SIZE))
        [[ "$count" -eq 0 || "$offset" -ge "$total" ]] && break
    done

    echo "$merged"
}

# 分页拉取镜像仓库
# 用法: tcr_describe_all_repos <实例ID> <命名空间>
tcr_describe_all_repos() {
    local registry_id=$1 namespace=$2
    local offset=0 page count total merged='{"RepositoryList":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api tcr DescribeRepositories \
            --RegistryId "$registry_id" --NamespaceName "$namespace" \
            --Offset "$offset" --Limit "$TCR_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        count=$(jq -r '(.RepositoryList // []) | length' <<<"$page")
        merged=$(jq -c --argjson page "$page" \
            '.RepositoryList += ($page.RepositoryList // []) | .TotalCount = ($page.TotalCount // (.RepositoryList | length))' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + TCR_PAGE_SIZE))
        [[ "$count" -eq 0 || "$offset" -ge "$total" ]] && break
    done

    echo "$merged"
}

# 分页拉取镜像 tag
# 用法: tcr_describe_all_images <实例ID> <命名空间> <仓库名>
tcr_describe_all_images() {
    local registry_id=$1 namespace=$2 repo=$3
    local offset=0 page count total merged='{"ImageInfoList":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api tcr DescribeImages \
            --RegistryId "$registry_id" --NamespaceName "$namespace" --RepositoryName "$repo" \
            --Offset "$offset" --Limit "$TCR_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        count=$(jq -r '(.ImageInfoList // []) | length' <<<"$page")
        merged=$(jq -c --argjson page "$page" \
            '.ImageInfoList += ($page.ImageInfoList // []) | .TotalCount = ($page.TotalCount // (.ImageInfoList | length))' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + TCR_PAGE_SIZE))
        [[ "$count" -eq 0 || "$offset" -ge "$total" ]] && break
    done

    echo "$merged"
}

# 解析实例 ID（已提供则直通，否则 fzf 选择），stdout 只有实例 ID
# 用法: id=$(_tcr_resolve_instance_id <当前值> <提示语>) || return 1
_tcr_resolve_instance_id() {
    local current=$1 prompt=$2 all
    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(tcr_describe_all_instances); then
        echo "错误：无法获取 TCR 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "" "$prompt" "错误：当前地域没有 TCR 企业版实例。" \
        "$(echo "$all" | jq -r '.Registries[]? | "\(.RegistryId) (\(.RegistryName // "无名称")) [\(.Status // "-")]"')"
}

# 解析命名空间（已提供则直通，否则 fzf 选择）
# 用法: ns=$(_tcr_resolve_namespace <实例ID> <当前值> <提示语>) || return 1
_tcr_resolve_namespace() {
    local registry_id=$1 current=$2 prompt=$3 all
    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(tcr_describe_all_namespaces "$registry_id"); then
        echo "错误：无法获取实例 ${registry_id} 的命名空间列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "" "$prompt" "错误：实例 ${registry_id} 下没有命名空间。" \
        "$(echo "$all" | jq -r '.NamespaceList[]? | "\(.Name) (\(if .Public then "公开" else "私有" end))"')"
}

# 解析仓库名（已提供则直通，否则 fzf 选择）
# 用法: repo=$(_tcr_resolve_repo <实例ID> <命名空间> <当前值> <提示语>) || return 1
_tcr_resolve_repo() {
    local registry_id=$1 namespace=$2 current=$3 prompt=$4 all
    if [ -n "$current" ]; then
        echo "$current"
        return 0
    fi
    if ! all=$(tcr_describe_all_repos "$registry_id" "$namespace"); then
        echo "错误：无法获取 ${namespace} 下的仓库列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "" "$prompt" "错误：命名空间 ${namespace} 下没有镜像仓库。" \
        "$(echo "$all" | jq -r '.RepositoryList[]? | "\(.Name) (\(if .Public then "公开" else "私有" end))"')"
}

_TCR_INSTANCE_HEADER="实例ID\t名称\t类型\t状态\t地域\t公网域名\t创建时间"
_TCR_INSTANCE_HUMAN_HEADER="实例ID                 名称                类型          状态            地域          公网域名                            创建时间"
_TCR_INSTANCE_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-21s  %-18s  %-12s  %-14s  %-12s  %-34s  %s\n", $1, substr($2,1,16), $3, $4, $5, $6, $7}'

# ---------- 实例 ----------

tcr_list() {
    local format=${1:-human}
    local result

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(tcr_describe_all_instances); then
        echo "错误：无法获取 TCR 实例列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "tcr" "get" \
        "$_TCR_INSTANCE_HEADER" \
        '.Registries[]? | [
            .RegistryId,
            (.RegistryName // "-"),
            (.RegistryType // "-"),
            (.Status // "-"),
            (.RegionName // "-"),
            (.PublicDomain // "-"),
            (if .CreatedAt then (.CreatedAt | todate | sub("T"; " ") | .[0:19]) else "-" end)
        ] | @tsv' \
        "$_TCR_INSTANCE_AKW" \
        "没有找到 TCR 企业版实例（个人版实例不通过该接口枚举）。" \
        "列出 TCR 实例（地域 ${region:-未知}）：" \
        "$_TCR_INSTANCE_HUMAN_HEADER"
}

# ---------- 命名空间 ----------

tcr_ns_list() {
    local instance_id=$1
    local format=${2:-human}
    local id result

    if [ -z "${2:-}" ] && is_output_format "${1:-}"; then
        format=$1
        instance_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1
    if ! result=$(tcr_describe_all_namespaces "$id"); then
        echo "错误：无法获取实例 ${id} 的命名空间。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "tcr" "get-ns" \
        "命名空间\t公开\t创建时间\t命名空间ID" \
        '.NamespaceList[]? | [
            .Name,
            (if .Public then "公开" else "私有" end),
            (if .CreationTime then (.CreationTime | todate | sub("T"; " ") | .[0:19]) else "-" end),
            ((.NamespaceId // 0) | tostring)
        ] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-20s  %-6s  %-19s  %s\n", $1, $2, $3, $4}' \
        "实例 ${id} 下没有命名空间。" \
        "列出 TCR 命名空间（实例 ${id}）：" \
        "命名空间              公开    创建时间             命名空间ID"
}

tcr_ns_create() {
    local instance_id=$1
    local namespace=$2
    local id

    if [ -z "$namespace" ]; then
        echo "错误：需要提供命名空间名称。" >&2
        echo "用法：$0 tcr add-ns [实例ID] <命名空间>" >&2
        return 1
    fi

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1

    echo "创建 TCR 命名空间：${namespace}（实例 ${id}，私有）"
    # IsPublic 在文档中可选，但 tccli 3.1.205 按必填校验；显式传 false 表示私有命名空间
    call_api_logged "tcr" "add-ns" "错误：创建命名空间 ${namespace} 失败。" -- \
        tcr CreateNamespace --RegistryId "$id" --NamespaceName "$namespace" --IsPublic false
}

tcr_ns_delete() {
    local instance_id=$1
    local namespace=$2
    local id

    if [ -z "$namespace" ]; then
        echo "错误：需要提供命名空间名称。" >&2
        echo "用法：$0 tcr del-ns [实例ID] <命名空间>" >&2
        return 1
    fi

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1

    confirm_action "删除命名空间 ${namespace}（实例 ${id}）；接口要求命名空间内没有仓库，否则会失败" || return 1

    echo "删除 TCR 命名空间：${namespace}（实例 ${id}）"
    call_api_del_logged "tcr" "${id}/${namespace}" "TCR命名空间" \
        "错误：删除命名空间 ${namespace} 失败（请先删除其中的仓库）。" -- \
        tcr DeleteNamespace --RegistryId "$id" --NamespaceName "$namespace"
}

# ---------- 镜像仓库 ----------

tcr_repo_list() {
    local instance_id=$1
    local namespace=$2
    local format=${3:-human}
    local id

    if [ -z "${3:-}" ] && is_output_format "${2:-}"; then
        format=$2
        namespace=""
    fi
    if [ -z "${2:-}" ] && is_output_format "${1:-}"; then
        format=$1
        instance_id=""
        namespace=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1
    namespace=$(_tcr_resolve_namespace "$id" "$namespace" "选择命名空间") || return 1

    local result
    if ! result=$(tcr_describe_all_repos "$id" "$namespace"); then
        echo "错误：无法获取 ${namespace} 下的仓库列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "tcr" "get-repo" \
        "仓库名称\t命名空间\t公开\t创建时间\t更新时间\t描述" \
        '.RepositoryList[]? | [
            .Name,
            (.Namespace // "-"),
            (if .Public then "公开" else "私有" end),
            ((.CreationTime // "-") | .[0:19]),
            ((.UpdateTime // "-") | .[0:19]),
            (.BriefDescription // .Description // "-")
        ] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-24s  %-16s  %-6s  %-19s  %-19s  %s\n", $1, $2, $3, $4, $5, $6}' \
        "命名空间 ${namespace} 下没有镜像仓库。" \
        "列出 TCR 镜像仓库（实例 ${id}，命名空间 ${namespace}）：" \
        "仓库名称                  命名空间          公开    创建时间             更新时间             描述"
}

tcr_repo_create() {
    local instance_id=$1
    local namespace=$2
    local repo=$3
    local id

    if [ -z "$namespace" ] || [ -z "$repo" ]; then
        echo "错误：需要提供命名空间和仓库名。" >&2
        echo "用法：$0 tcr add-repo [实例ID] <命名空间> <仓库名>" >&2
        return 1
    fi

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1

    echo "创建 TCR 镜像仓库：${namespace}/${repo}（实例 ${id}）"
    call_api_logged "tcr" "add-repo" "错误：创建仓库 ${namespace}/${repo} 失败。" -- \
        tcr CreateRepository --RegistryId "$id" --NamespaceName "$namespace" --RepositoryName "$repo"
}

tcr_repo_delete() {
    local instance_id=$1
    local namespace=$2
    local repo=$3
    local id

    if [ -z "$namespace" ] || [ -z "$repo" ]; then
        echo "错误：需要提供命名空间和仓库名。" >&2
        echo "用法：$0 tcr del-repo [实例ID] <命名空间> <仓库名>" >&2
        return 1
    fi

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1

    confirm_action "删除镜像仓库 ${namespace}/${repo}（实例 ${id}），仓库内全部镜像 tag 一并删除且不可恢复" || return 1

    echo "删除 TCR 镜像仓库：${namespace}/${repo}（实例 ${id}）"
    call_api_del_logged "tcr" "${id}/${namespace}/${repo}" "TCR镜像仓库" \
        "错误：删除仓库 ${namespace}/${repo} 失败。" -- \
        tcr DeleteRepository --RegistryId "$id" --NamespaceName "$namespace" \
        --RepositoryName "$repo" --ForceDelete true
}

# ---------- 标签 ----------

tcr_tag_list() {
    local instance_id=$1
    local namespace=$2
    local repo=$3
    local format=${4:-human}
    local id

    if [ -z "${4:-}" ] && is_output_format "${3:-}"; then
        format=$3
        repo=""
    fi
    if [ -z "${3:-}" ] && is_output_format "${2:-}"; then
        format=$2
        namespace=""
        repo=""
    fi
    if [ -z "${2:-}" ] && is_output_format "${1:-}"; then
        format=$1
        instance_id=""
        namespace=""
        repo=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1
    namespace=$(_tcr_resolve_namespace "$id" "$namespace" "选择命名空间") || return 1
    repo=$(_tcr_resolve_repo "$id" "$namespace" "$repo" "选择镜像仓库") || return 1

    local result
    if ! result=$(tcr_describe_all_images "$id" "$namespace" "$repo"); then
        echo "错误：无法获取 ${namespace}/${repo} 的镜像 tag。请检查您的凭证和权限。" >&2
        return 1
    fi

    format_output "$result" "$format" "tcr" "get-tag" \
        "标签\t大小\t更新时间\t摘要" \
        '.ImageInfoList[]? | [
            .ImageVersion,
            (if .Size then ((((.Size / 1048576) * 100 | round) / 100) | tostring) + " MB" else "-" end),
            (.UpdateTime // "-"),
            (.Digest // "-")
        ] | @tsv' \
        'BEGIN {FS="\t"} NF == 0 {next} {printf "%-28s  %-12s  %-19s  %s\n", substr($1,1,26), $2, substr($3,1,19), substr($4,1,19)}' \
        "仓库 ${namespace}/${repo} 下没有镜像 tag。" \
        "列出 TCR 镜像 tag（实例 ${id}，${namespace}/${repo}）：" \
        "标签                          大小          更新时间             摘要"
}

# ---------- 登录 ----------

# 申请临时登录凭证并打印 docker login 命令（有效期 1 小时；不执行 docker login，不写日志以免泄露 Token）
tcr_login() {
    local instance_id=$1
    local id registry domain result token username exp_time

    id=$(_tcr_resolve_instance_id "$instance_id" "选择 TCR 实例") || return 1

    if ! registry=$(call_tencent_api tcr DescribeInstances \
        --Registryids "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取实例 ${id} 的访问域名。" >&2
        return 1
    fi
    domain=$(jq -r --arg i "$id" '.Registries[]? | select(.RegistryId == $i) | .PublicDomain // ""' <<<"$registry")
    if [ -z "$domain" ]; then
        echo "错误：实例 ${id} 未返回公网访问域名（可能未开启公网访问）。" >&2
        return 1
    fi

    # DescribeInstanceToken 只返回凭证 ID/状态，不含密钥明文；取临时凭证必须用 CreateInstanceToken
    if ! result=$(call_tencent_api tcr CreateInstanceToken --RegistryId "$id" --TokenType temp 2>/dev/null); then
        echo "错误：申请实例 ${id} 的临时登录凭证失败。" >&2
        return 1
    fi
    token=$(jq -r '.Token // ""' <<<"$result")
    username=$(jq -r '.Username // ""' <<<"$result")
    exp_time=$(jq -r '.ExpTime // 0' <<<"$result")
    if [ -z "$token" ]; then
        echo "错误：接口未返回登录凭证。" >&2
        return 1
    fi

    echo "docker login ${domain} -u ${username} -p ${token}"
    echo "提示：临时凭证有效期 1 小时（过期时间戳 ${exp_time}）；本命令只打印，不执行 docker login。" >&2
}
