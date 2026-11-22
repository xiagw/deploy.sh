#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# 通用工具：依赖检查、日志、数据落盘、服务总览

# 检查运行依赖
# 说明: 只校验命令与配置文件存在性，不读取密钥内容（`tccli configure list` 会明文回显
#       secretKey，禁止在脚本中使用）
check_dependencies() {
    local missing=() cmd
    for cmd in tccli jq; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done

    if [ ${#missing[@]} -gt 0 ]; then
        echo "错误：缺少依赖命令：${missing[*]}" >&2
        echo "安装 tccli：uv tool install tccli（或 brew install tccli）" >&2
        echo "安装 jq：brew install jq" >&2
        return 1
    fi

    if ! compgen -G "${HOME}/.tccli/*.credential" >/dev/null; then
        echo "错误：未找到腾讯云凭证（${HOME}/.tccli/*.credential）。" >&2
        echo "请先在控制台 https://console.cloud.tencent.com/cam/capi 创建密钥，然后执行：" >&2
        echo "  tccli configure set --profile <名称> secretId <SecretId> secretKey <SecretKey> region ap-guangzhou" >&2
        return 1
    fi
}

show_help() {
    echo "用法: $0 [--profile <配置名>] [--region <地域>] <服务> <操作> [参数...]"
    echo
    echo "可用服务:"
    echo "  cvm      - 云服务器（含 SSH 密钥对）"
    echo "  vpc      - 私有网络（含子网/安全组）"
    echo "  eip      - 弹性公网 IP"
    echo "  nat      - NAT 网关"
    echo "  clb      - 负载均衡"
    echo "  cdn      - 内容分发网络"
    echo "  teo      - EdgeOne 边缘安全加速（站点/加速域名/缓存）"
    echo "  ssl      - SSL 证书"
    echo "  dnspod   - DNS 解析（DNSPod）"
    echo "  cos      - 对象存储"
    echo "  cdb      - 云数据库 MySQL"
    echo "  cynosdb  - TDSQL-C MySQL"
    echo "  redis    - 云数据库 Redis"
    echo "  mongodb  - 云数据库 MongoDB"
    echo "  cfs      - 文件存储"
    echo "  tke      - 容器服务 Kubernetes"
    echo "  tcr      - 容器镜像服务"
    echo "  cam      - 访问管理（子用户/密钥/策略）"
    echo "  sms      - 短信"
    echo "  dts      - 数据传输服务"
    echo "  cls      - 日志服务"
    echo "  es       - Elasticsearch Service"
    echo "  config   - 配置管理（profile 增删改查）"
    echo "  list-all - 列出常用服务资源概览"
    echo
    echo "每个服务的具体操作和参数，请使用 '$0 <服务> help' 查看"
    echo
    echo "全局选项:"
    echo "  --profile <配置名>  使用指定的 profile（默认 default）"
    echo "  --region <地域>     指定操作的地域（默认取 profile 配置）"
}

# 保存 API 原始返回，便于事后排查
# 用法: save_data_file <profile> <region> <service> <operation> <数据> <文件名>
save_data_file() {
    local profile=$1
    local region=$2
    local service=$3
    local operation=$4
    local data=$5
    local filename=$6

    local data_dir="${SCRIPT_DATA:? ERR: SCRIPT_DATA empty}/cache/tencent/${profile}/${region}/${service}"
    local data_file="${data_dir}/${filename}"

    mkdir -p "$data_dir"
    echo "$data" >"$data_file"
    echo "数据已保存到文件: $data_file"
}

# 记录一次 API 调用（含完整返回体）
# 用法: log_result <profile> <region> <service> <operation> <结果> [format]
log_result() {
    local profile=$1
    local region=$2
    local service=$3
    local operation=$4
    local result=$5
    local format=${6:-human}

    local log_dir="${SCRIPT_DATA}/logs/tencent/${profile:-unknown}/${region:-unknown}"
    local log_file="${log_dir}/${service}.log"
    local timestamp
    timestamp=$(date "+%Y-%m-%d %H:%M:%S")

    mkdir -p "$log_dir"
    {
        echo "==== Execution: $timestamp - Operation: $operation - Format: $format ===="
        echo "$result" | jq '.' 2>/dev/null || echo "$result"
        echo "==== End: $timestamp - Operation: $operation ===="
        echo
    } >>"$log_file"
}

# 记录删除操作（成功/失败都写，供事后审计）
# 用法: log_delete_operation <profile> <region> <service> <资源ID> <资源类型> <状态> [结果]
log_delete_operation() {
    local profile=$1
    local region=$2
    local service=$3
    local resource_id=$4
    local resource_type=$5
    local status=$6
    local result=${7:-""}

    local log_dir="${SCRIPT_DATA}/logs/tencent/${profile:-unknown}/${region:-unknown}"
    local log_file="${log_dir}/${service}-delete.log"
    local timestamp
    timestamp=$(date "+%Y-%m-%d %H:%M:%S")

    mkdir -p "$log_dir"
    {
        echo "$timestamp | $status | $resource_type | $resource_id"
        if [ -n "$result" ]; then
            echo "$result" | jq '.' 2>/dev/null || echo "$result"
        fi
    } >>"$log_file"
}

# 常用服务资源概览（逐个调用各模块的 get，缺失模块或账号未开通只提示不中断）
list_all_services() {
    local entry svc op failed=()
    local services=(
        cvm:get vpc:get eip:get nat:get clb:get
        cdn:get ssl:get dnspod:get cos:get
        cdb:get cynosdb:get redis:get mongodb:get cfs:get
        tke:get tcr:get cam:get
        sms:get dts:get cls:get es:get
    )

    for entry in "${services[@]}"; do
        svc=${entry%%:*}
        op=${entry##*:}
        echo "================ ${svc} ================"
        if declare -F "handle_${svc}_commands" >/dev/null 2>&1; then
            "handle_${svc}_commands" "$op" || failed+=("$svc")
        else
            echo "${svc} 模块未实现"
            failed+=("$svc")
        fi
        echo
    done

    if [ ${#failed[@]} -gt 0 ]; then
        echo "以下服务查询失败（未开通 / 无权限 / 无资源）：${failed[*]}" >&2
    fi
}
