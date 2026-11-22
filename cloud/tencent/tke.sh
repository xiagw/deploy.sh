#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# TKE（容器服务 Kubernetes）

TKE_PAGE_SIZE=100

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base_service.sh" ] && source "${SCRIPT_DIR}/base_service.sh"

show_tke_help() {
    echo "TKE (容器服务 Kubernetes) 操作："
    echo "  get [format]                              - 列出当前地域集群（json/tsv/human）"
    echo "  get-detail [<集群ID>] [format]            - 查看集群详情（集群ID可省略，fzf 选择）"
    echo "  set [<集群ID>] [<新名称>]                 - 修改集群名称"
    echo "  get-node [<集群ID>] [format]              - 列出集群节点"
    echo "  get-kubeconfig [<集群ID>] [--extranet]    - 输出 kubeconfig 到 stdout（--extranet 取外网访问配置）"
    echo "  add <名称> [选项]                         - 创建托管集群（选项见下，缺必填项直接报错）"
    echo "  del [<集群ID>] --retain-nodes|--terminate-nodes - 删除集群"
    echo
    echo "add 必填选项："
    echo "  --vpc-id <vpc-xxx>         集群 VPC"
    echo "  --subnet-id <subnet-xxx>   集群子网"
    echo "  --zone <ap-guangzhou-3>    节点机型所在可用区（CVM RunInstances 必填）"
    echo "  --instance-type <S5.MEDIUM4> 节点机型"
    echo "  --node-count <N>           节点数量（正整数）"
    echo "  --k8s-version <1.30.0>     Kubernetes 版本"
    echo "add 可选选项："
    echo "  --cluster-cidr <10.12.0.0/14>  容器网段（不传由 TKE 分配，不编造默认值）"
    echo "  --service-cidr <10.15.0.0/16>  Service 网段（同上）"
    echo "  --description <描述>"
    echo "  --cluster-type <MANAGED_CLUSTER|INDEPENDENT_CLUSTER>  默认 MANAGED_CLUSTER"
    echo
    echo "del 节点策略（必须显式二选一，无默认值）："
    echo "  --retain-nodes      节点仅移出集群，CVM 保留并继续计费"
    echo "  --terminate-nodes   销毁集群内按量计费 CVM（数据不可恢复）"
    echo
    echo "示例："
    echo "  $0 tke get"
    echo "  $0 tke get json | jq '.Clusters[].ClusterId'"
    echo "  $0 tke get-detail cls-xxxxxxxx"
    echo "  $0 tke get-node cls-xxxxxxxx"
    echo "  $0 tke get-kubeconfig cls-xxxxxxxx > ~/.kube/tke.yaml"
    echo "  $0 tke add my-cluster --vpc-id vpc-xxx --subnet-id subnet-xxx --zone ap-guangzhou-3 \\"
    echo "      --instance-type S5.MEDIUM4 --node-count 2 --k8s-version 1.30.0"
    echo "  $0 tke del cls-xxxxxxxx --retain-nodes"
    echo
    echo "注意：创建集群约 10 分钟以上；无参数时通过 fzf 交互选择。"
}

handle_tke_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) tke_list "$@" ;;
    get-detail) tke_describe "$@" ;;
    set) tke_set "$@" ;;
    get-node) tke_node_list "$@" ;;
    get-kubeconfig) tke_kubeconfig "$@" ;;
    add) tke_create "$@" ;;
    del) tke_delete "$@" ;;
    help | -h | --help) show_tke_help ;;
    *)
        echo "错误：未知的 TKE 操作：${operation}" >&2
        show_tke_help
        return 1
        ;;
    esac
}

# ---------- 内部工具 ----------

# 分页拉取当前地域全部集群（DescribeClusters 单页上限 100）
# 契约: stdout 为 {"Clusters":[...],"TotalCount":N}；失败返回 1 且不污染 stdout
tke_describe_all_clusters() {
    local offset=0 page count total merged='{"Clusters":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api tke DescribeClusters --Offset "$offset" --Limit "$TKE_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        count=$(jq -r '(.Clusters // []) | length' <<<"$page")
        merged=$(jq -c --argjson page "$page" \
            '.Clusters += ($page.Clusters // []) | .TotalCount = ($page.TotalCount // (.Clusters | length))' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + TKE_PAGE_SIZE))
        [[ "$count" -eq 0 || "$offset" -ge "$total" ]] && break
    done

    echo "$merged"
}

# 分页拉取集群节点（DescribeClusterInstances 单页上限 100）
# 用法: tke_describe_all_instances <集群ID>
tke_describe_all_instances() {
    local cluster_id=$1
    local offset=0 page count total merged='{"InstanceSet":[],"TotalCount":0}'

    while :; do
        if ! page=$(call_tencent_api tke DescribeClusterInstances \
            --ClusterId "$cluster_id" --Offset "$offset" --Limit "$TKE_PAGE_SIZE" 2>/dev/null); then
            return 1
        fi
        count=$(jq -r '(.InstanceSet // []) | length' <<<"$page")
        merged=$(jq -c --argjson page "$page" \
            '.InstanceSet += ($page.InstanceSet // []) | .TotalCount = ($page.TotalCount // (.InstanceSet | length))' <<<"$merged")
        total=$(jq -r '.TotalCount // 0' <<<"$merged")
        offset=$((offset + TKE_PAGE_SIZE))
        [[ "$count" -eq 0 || "$offset" -ge "$total" ]] && break
    done

    echo "$merged"
}

# 解析集群 ID（已提供则直通，否则 fzf 选择），stdout 只有集群 ID
# 用法: id=$(_tke_resolve_cluster_id <当前值> <提示语>) || return 1
_tke_resolve_cluster_id() {
    local current=$1 prompt=$2 all
    if ! all=$(tke_describe_all_clusters); then
        echo "错误：无法获取 TKE 集群列表。请检查您的凭证和权限。" >&2
        return 1
    fi
    resolve_from_candidates "$current" "$prompt" "错误：当前地域没有 TKE 集群。" \
        "$(echo "$all" | jq -r '.Clusters[]? | "\(.ClusterId) (\(.ClusterName // "无名称")) [\(.ClusterStatus // "-")]"')"
}

# 查询单个集群详情（DescribeClusters 按 ClusterIds 过滤）
# 用法: info=$(_tke_cluster_detail <集群ID>) || return 1
_tke_cluster_detail() {
    local id=$1 result
    if ! result=$(call_tencent_api tke DescribeClusters --ClusterIds "$(jq -nc --arg i "$id" '[$i]')" 2>/dev/null); then
        echo "错误：无法获取集群 ${id} 的详情。请检查您的凭证和权限。" >&2
        return 1
    fi
    if [ "$(jq -r '.TotalCount // 0' <<<"$result")" = "0" ]; then
        echo "错误：集群 ${id} 不存在或不在当前地域（${region:-未知}）。" >&2
        return 1
    fi
    jq -c '.Clusters[0]' <<<"$result"
}

# 集群列表行 jq 过滤器（7 列 TSV；网络类型优先取 Property.NetworkType，缺失时按 Cni 推断）
_tke_cluster_jq() {
    cat <<'JQ'
.Clusters[] |
[
    .ClusterId,
    (.ClusterName // "-"),
    (.ClusterStatus // "-"),
    (.ClusterVersion // "-"),
    ((.ClusterNodeNum // 0) | tostring),
    (((.Property // "{}") | fromjson? | .NetworkType) // (if (.ClusterNetworkSettings.Cni // false) then "VPC-CNI" else "GR" end)),
    ((.CreatedTime // "-") | sub("T"; " ") | .[0:19])
]
JQ
}

_TKE_CLUSTER_HEADER="集群ID\t名称\t状态\t版本\t节点数\t网络类型\t创建时间"
_TKE_CLUSTER_HUMAN_HEADER="集群ID                 名称                状态                  版本        节点数  网络类型    创建时间"
_TKE_CLUSTER_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-21s  %-18s  %-20s  %-10s  %-6s  %-10s  %s\n", $1, substr($2,1,16), $3, $4, $5, $6, $7}'

# 节点列表行 jq 过滤器（6 列 TSV）
_TKE_NODE_JQ='
.InstanceSet[] |
[
    .InstanceId,
    (.InstanceRole // "-"),
    (.InstanceState // "-"),
    (.LanIP // "-"),
    (.NodePoolId // "-"),
    ((.CreatedTime // "-") | sub("T"; " ") | .[0:19])
]'
_TKE_NODE_HEADER="节点ID\t角色\t状态\t内网IP\t节点池\t创建时间"
_TKE_NODE_HUMAN_HEADER="节点ID                 角色       状态         内网IP           节点池                   创建时间"
_TKE_NODE_AKW='BEGIN {FS="\t"} NF == 0 {next} {printf "%-21s  %-9s  %-11s  %-15s  %-23s  %s\n", $1, $2, $3, $4, substr($5,1,21), $6}'

# ---------- 集群 ----------

tke_list() {
    local format=${1:-human}
    local result total

    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi
    if ! result=$(tke_describe_all_clusters); then
        echo "错误：无法获取 TKE 集群列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    total=$(jq -r '.TotalCount // 0' <<<"$result")
    format_output "$result" "$format" "tke" "get" \
        "$_TKE_CLUSTER_HEADER" \
        "$(_tke_cluster_jq) | @tsv" \
        "$_TKE_CLUSTER_AKW" \
        "没有找到 TKE 集群。" \
        "列出 TKE 集群（地域 ${region:-未知}，共 ${total} 个）：" \
        "$_TKE_CLUSTER_HUMAN_HEADER"
}

tke_describe() {
    local cluster_id=$1
    local format=${2:-human}
    local id info

    if [ -z "${2:-}" ] && is_output_format "${1:-}"; then
        format=$1
        cluster_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_tke_resolve_cluster_id "$cluster_id" "选择要查看的 TKE 集群") || return 1
    info=$(_tke_cluster_detail "$id") || return 1

    case "$format" in
    json) echo "$info" | jq '.' ;;
    tsv)
        echo -e "$_TKE_CLUSTER_HEADER"
        echo "{\"Clusters\":[$info]}" | jq -r "$(_tke_cluster_jq) | @tsv"
        ;;
    human)
        jq -r '
            "集群ID     : \(.ClusterId)",
            "名称       : \(.ClusterName // "-")",
            "描述       : \(.ClusterDescription // "-")",
            "状态       : \(.ClusterStatus // "-")",
            "类型       : \(.ClusterType // "-")",
            "版本       : \(.ClusterVersion // "-")",
            "节点数     : \(.ClusterNodeNum // 0)  控制面节点: \(.ClusterMaterNodeNum // 0)",
            "网络类型   : \(((.Property // "{}") | fromjson? | .NetworkType) // (if (.ClusterNetworkSettings.Cni // false) then "VPC-CNI" else "GR" end))",
            "VPC        : \(.ClusterNetworkSettings.VpcId // "-")",
            "容器网段   : \(.ClusterNetworkSettings.ClusterCIDR // "-")",
            "Service网段: \(.ClusterNetworkSettings.ServiceCIDR // "-")",
            "运行时     : \(.ContainerRuntime // "-")/\(.RuntimeVersion // "-")",
            "系统       : \(.ClusterOs // "-")",
            "项目ID     : \(.ProjectId // 0)",
            "删除保护   : \(if (.DeletionProtection // false) then "开启" else "关闭" end)",
            "创建时间   : \((.CreatedTime // "-") | sub("T"; " ") | .[0:19])"
        ' <<<"$info"
        ;;
    esac

    log_result "${profile:-}" "${region:-}" "tke" "describe" "$info" "$format"
}

tke_node_list() {
    local cluster_id=$1
    local format=${2:-human}
    local id result total

    if [ -z "${2:-}" ] && is_output_format "${1:-}"; then
        format=$1
        cluster_id=""
    fi
    if ! is_output_format "$format"; then
        echo "错误：不支持的输出格式：${format}（可选 json/tsv/human）。" >&2
        return 1
    fi

    id=$(_tke_resolve_cluster_id "$cluster_id" "选择要列出节点的 TKE 集群") || return 1
    if ! result=$(tke_describe_all_instances "$id"); then
        echo "错误：无法获取集群 ${id} 的节点列表。请检查您的凭证和权限。" >&2
        return 1
    fi

    total=$(jq -r '.TotalCount // 0' <<<"$result")
    format_output "$result" "$format" "tke" "get-node" \
        "$_TKE_NODE_HEADER" \
        "$_TKE_NODE_JQ | @tsv" \
        "$_TKE_NODE_AKW" \
        "没有找到节点。" \
        "集群 ${id} 的节点（共 ${total} 台）：" \
        "$_TKE_NODE_HUMAN_HEADER"
}

# 输出 kubeconfig 到 stdout（含客户端证书，属敏感凭证，不写日志、不落盘）
tke_kubeconfig() {
    local cluster_id=$1
    local extranet=false id result kubeconfig
    shift || true
    while [[ $# -gt 0 ]]; do
        case "$1" in
        --extranet) extranet=true ;;
        *)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        esac
        shift
    done

    id=$(_tke_resolve_cluster_id "$cluster_id" "选择要获取 kubeconfig 的 TKE 集群") || return 1
    if ! result=$(call_tencent_api tke DescribeClusterKubeconfig --ClusterId "$id" --IsExtranet "$extranet"); then
        echo "错误：获取集群 ${id} 的 kubeconfig 失败。" >&2
        return 1
    fi

    kubeconfig=$(jq -r '.Kubeconfig // ""' <<<"$result")
    if [ -z "$kubeconfig" ]; then
        echo "错误：接口未返回 kubeconfig 内容。" >&2
        return 1
    fi

    printf '%s\n' "$kubeconfig"
    echo "提示：以上内容含集群访问证书，保存路径由你决定（如 ~/.kube/tke-${id}.yaml）；本命令不落盘、不写日志。" >&2
}

# 创建托管集群；缺必填项直接报错，不编造 VPC/子网/机型/版本等默认值
tke_create() {
    local cluster_name=$1
    shift || true

    local vpc_id="" subnet_id="" zone="" instance_type="" node_count="" k8s_version=""
    local cluster_cidr="" service_cidr="" description="" cluster_type="MANAGED_CLUSTER"

    if [ -z "$cluster_name" ]; then
        echo "错误：需要提供集群名称。" >&2
        echo "用法：$0 tke add <名称> --vpc-id <vpc> --subnet-id <subnet> --zone <可用区> --instance-type <机型> --node-count <N> --k8s-version <版本>" >&2
        return 1
    fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --vpc-id) vpc_id=${2:-} && shift ;;
        --subnet-id) subnet_id=${2:-} && shift ;;
        --zone) zone=${2:-} && shift ;;
        --instance-type) instance_type=${2:-} && shift ;;
        --node-count) node_count=${2:-} && shift ;;
        --k8s-version) k8s_version=${2:-} && shift ;;
        --cluster-cidr) cluster_cidr=${2:-} && shift ;;
        --service-cidr) service_cidr=${2:-} && shift ;;
        --description) description=${2:-} && shift ;;
        --cluster-type) cluster_type=${2:-} && shift ;;
        *)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        esac
        shift
    done

    local missing=()
    [ -z "$vpc_id" ] && missing+=("--vpc-id")
    [ -z "$subnet_id" ] && missing+=("--subnet-id")
    [ -z "$zone" ] && missing+=("--zone")
    [ -z "$instance_type" ] && missing+=("--instance-type")
    [ -z "$node_count" ] && missing+=("--node-count")
    [ -z "$k8s_version" ] && missing+=("--k8s-version")
    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：创建集群缺少必填参数：${missing[*]}" >&2
        echo "必填项：--vpc-id、--subnet-id、--zone、--instance-type、--node-count、--k8s-version" >&2
        echo "示例：$0 tke add my-cluster --vpc-id vpc-xxx --subnet-id subnet-xxx --zone ap-guangzhou-3 --instance-type S5.MEDIUM4 --node-count 2 --k8s-version 1.30.0" >&2
        return 1
    fi
    if ! [[ "$node_count" =~ ^[1-9][0-9]*$ ]]; then
        echo "错误：--node-count 必须是正整数，当前值：${node_count}" >&2
        return 1
    fi
    case "$cluster_type" in
    MANAGED_CLUSTER | INDEPENDENT_CLUSTER) ;;
    *)
        echo "错误：--cluster-type 只能是 MANAGED_CLUSTER 或 INDEPENDENT_CLUSTER。" >&2
        return 1
        ;;
    esac

    local payload
    payload=$(jq -nc \
        --arg name "$cluster_name" \
        --arg vpc "$vpc_id" \
        --arg subnet "$subnet_id" \
        --arg ver "$k8s_version" \
        --arg desc "$description" \
        --arg cidr "$cluster_cidr" \
        --arg svc "$service_cidr" \
        --arg ctype "$cluster_type" \
        --arg zone "$zone" \
        --arg itype "$instance_type" \
        --argjson count "$node_count" '
        {
            ClusterType: $ctype,
            ClusterCIDRSettings: ({ClusterCIDR: $cidr, ServiceCIDR: $svc} | with_entries(select(.value != ""))),
            ClusterBasicSettings: ({
                ClusterName: $name,
                ClusterVersion: $ver,
                VpcId: $vpc,
                SubnetId: $subnet,
                ClusterDescription: $desc
            } | with_entries(select(.value != ""))),
            RunInstancesForNode: [
                {
                    NodeRole: "WORKER",
                    RunInstancesPara: [
                        ({Placement: {ZoneId: $zone}, InstanceType: $itype, InstanceCount: $count} | tojson)
                    ]
                }
            ]
        }')

    echo "创建 TKE 集群：${cluster_name}（类型 ${cluster_type}，${node_count} 节点，可用区 ${zone}，版本 ${k8s_version}）"
    echo "请求参数："
    echo "$payload" | jq '.'
    confirm_action "创建集群会产生 CVM 与集群管理费用，创建过程约 10 分钟以上" || return 1

    call_api_logged "tke" "add" "错误：创建集群 ${cluster_name} 失败。" -- \
        tke CreateCluster --cli-input-json "$payload"
}

tke_delete() {
    local cluster_id=$1
    local mode="" id info name
    shift || true

    while [[ $# -gt 0 ]]; do
        case "$1" in
        --retain-nodes) mode="retain" ;;
        --terminate-nodes) mode="terminate" ;;
        *)
            echo "错误：未知参数：$1" >&2
            return 1
            ;;
        esac
        shift
    done

    if [ -z "$mode" ]; then
        echo "错误：删除集群必须显式指定节点处置方式，无默认值。" >&2
        echo "  --retain-nodes     节点仅移出集群，CVM 保留并继续计费" >&2
        echo "  --terminate-nodes  销毁集群内按量计费 CVM（数据不可恢复）" >&2
        return 1
    fi

    id=$(_tke_resolve_cluster_id "$cluster_id" "选择要删除的 TKE 集群") || return 1
    info=$(_tke_cluster_detail "$id") || return 1
    name=$(jq -r '.ClusterName // "-"' <<<"$info")

    local mode_desc="仅移出节点（CVM 保留计费）"
    [ "$mode" = "terminate" ] && mode_desc="销毁集群内按量计费 CVM（数据不可恢复）"

    confirm_action "删除 TKE 集群 ${id}（${name}）：集群内工作负载与配置将删除；节点策略 ${mode}，${mode_desc}" || return 1

    echo "删除 TKE 集群：${id}"
    call_api_del_logged "tke" "$id" "TKE集群(${name})" "错误：删除集群 ${id} 失败。" -- \
        tke DeleteCluster --ClusterId "$id" --InstanceDeleteMode "$mode"
}

# 修改集群名称
# 用法: set [<集群ID>] [<新名称>]
tke_set() {
    local cluster_id new_name=${2:-}

    cluster_id=$(_tke_resolve_cluster_id "$1" "选择要改名的 TKE 集群") || return 1
    if [ -z "${new_name}" ]; then
        read -r -p "请输入新的集群名称: " new_name
        if [ -z "${new_name}" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    echo "修改集群名称：${cluster_id} -> ${new_name}"
    call_api_logged "tke" "set" "错误：修改集群名称失败。" -- \
        tke ModifyClusterAttribute --ClusterId "${cluster_id}" --ClusterName "${new_name}"
}
