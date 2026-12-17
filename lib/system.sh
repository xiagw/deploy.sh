#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2154
# -*- coding: utf-8 -*-
#
# System maintenance and cleanup operations module
# This module provides functions for system maintenance tasks like disk cleanup

check_crontab_execution() {
    # 检查当前 commit 是否已在 crontab 执行过
    # Returns:
    #   0 if execution should continue
    #   1 if execution should be skipped
    local script_data="$1" repo_id="$2" commit_sha="$3"
    ## Install crontab if not exists
    command -v crontab &>/dev/null || _install_packages cron
    [[ -z "$script_data" || -z "$repo_id" || -z "$commit_sha" ]] && {
        _msg error "Missing required parameters for check_crontab_execution"
        return 1
    }

    local cron_save_file
    cron_save_file="$(find "${script_data}" -name "crontab.${repo_id}.*" -print -quit)"

    if [[ -n "$cron_save_file" ]]; then
        local cron_save_id="${cron_save_file##*.}"
        if [[ "${commit_sha}" == "$cron_save_id" ]]; then
            _msg warn "No code changes detected. Skipping execution."
            return 1
        else
            rm -f "${script_data}/crontab.${repo_id}".*
        fi
    fi

    # Create new execution record
    touch "${script_data}/crontab.${repo_id}.${commit_sha}"
    return 0
}

system_clean_disk() {
    # 磁盘使用率超阈值时清理空间
    # Returns:
    #   0 if cleanup was successful or not needed
    #   1 if cleanup failed to free up space
    local disk_usage clean_disk_threshold="${ENV_DISK_THRESHOLD:-80}" aggressive=false disk_usage_after

    # Get disk usage more reliably
    disk_usage=$(df -P / | awk 'NR==2 {print int($5)}')

    if ((disk_usage < clean_disk_threshold)); then
        return 0
    fi

    _msg warn "Disk usage (${disk_usage}%) exceeds threshold (${clean_disk_threshold}%). Starting cleanup..."

    # Determine if we should use aggressive cleaning
    if ((disk_usage >= clean_disk_threshold + 10)); then
        aggressive=true
        _msg warn "Disk usage is critically high. Using aggressive cleaning."
    fi

    # Show cleanup plan in dry-run mode
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] system_clean_disk:"
        _msg note "   - docker image prune -f"
        _msg note "   - docker builder prune -f"
        _msg note "   - Remove images from ${ENV_DOCKER_REGISTRY}"
        $aggressive && _msg note "   - docker system prune -af --volumes (aggressive mode)"
        _msg note "2. Temporary files cleanup:"
        _msg note "   - Remove files older than 10 days from /tmp and /var/tmp"
        _msg note "3. Log files cleanup:"
        _msg note "   - Remove log files older than 30 days from /var/log"
        $aggressive && _msg note "4. Core dumps cleanup (aggressive mode):"
        $aggressive && _msg note "   - Remove all files from /var/crash"
        return 0
    fi

    # Clean up Docker images
    if command -v docker >/dev/null 2>&1; then
        _msg task "Cleaning up Docker resources..."
        docker image prune -f >/dev/null
        docker builder prune -f >/dev/null
        docker image ls --format '{{.Repository}}:{{.Tag}}' "${ENV_DOCKER_REGISTRY}" | grep -v '^$' | xargs docker rmi 2>/dev/null || true
        if $aggressive; then
            docker system prune -af --volumes >/dev/null
        fi
    fi

    # Clean up temporary files
    _msg task "Cleaning up temporary files..."
    ${use_sudo:-} find /tmp -type f -atime +10 -delete 2>/dev/null || true
    ${use_sudo:-} find /var/tmp -type f -atime +10 -delete 2>/dev/null || true

    # Clean up old log files
    _msg task "Cleaning up old log files..."
    ${use_sudo:-} find /var/log -type f -name "*.log" -mtime +30 -delete 2>/dev/null || true

    # Clean up old core dumps if aggressive
    if $aggressive; then
        _msg task "Cleaning up old core dumps..."
        ${use_sudo:-} find /var/crash -type f -delete 2>/dev/null || true
    fi

    # Final disk usage check
    disk_usage_after=$(df -P / | awk 'NR==2 {print int($5)}')

    if ((disk_usage_after >= disk_usage)); then
        _msg error "Cleanup did not free up space. Disk usage now: ${disk_usage_after}%"
    else
        _msg ok "Cleanup completed. Disk usage now: ${disk_usage_after}% (freed $((disk_usage - disk_usage_after))%)."
    fi
}

system_check() {
    # 系统环境检查和设置
    local -a pkgs
    _check_distribution

    pkgs=()

    case "${lsb_dist:-}" in
    debian | ubuntu | linuxmint)
        export DEBIAN_FRONTEND=noninteractive
        ## fix gitlab-runner exit error / 修复 gitlab-runner 退出错误
        [[ -f "$HOME"/.bash_logout ]] && mv -f "$HOME"/.bash_logout "$HOME"/.bash_logout.bak

        command -v apt-extracttemplates >/dev/null || pkgs+=(apt-utils)
        command -v git >/dev/null || pkgs+=(git)
        git lfs version >/dev/null 2>&1 || pkgs+=(git-lfs)
        command -v curl >/dev/null || pkgs+=(curl)
        command -v unzip >/dev/null || pkgs+=(unzip)
        command -v rsync >/dev/null || pkgs+=(rsync)
        command -v pip3 >/dev/null || pkgs+=(python3-pip)
        command -v shc >/dev/null || pkgs+=(shc)
        ;;
    centos | amzn | rhel | fedora)
        rpm -q epel-release >/dev/null || {
            if [ "${lsb_dist:-}" = amzn ]; then
                ${use_sudo:-} amazon-linux-extras install -y epel >/dev/null
            else
                _install_packages epel-release >/dev/null
            fi
        }
        command -v git >/dev/null || pkgs+=(git2u)
        git lfs version >/dev/null 2>&1 || pkgs+=(git-lfs)
        command -v curl >/dev/null || pkgs+=(curl)
        command -v unzip >/dev/null || pkgs+=(unzip)
        command -v rsync >/dev/null || pkgs+=(rsync)
        ;;
    alpine)
        command -v openssl >/dev/null || pkgs+=(openssl)
        command -v git >/dev/null || pkgs+=(git)
        git lfs version >/dev/null 2>&1 || pkgs+=(git-lfs)
        command -v curl >/dev/null || pkgs+=(curl)
        command -v unzip >/dev/null || pkgs+=(unzip)
        command -v rsync >/dev/null || pkgs+=(rsync)
        ;;
    macos)
        command -v openssl >/dev/null || pkgs+=(openssl)
        command -v git >/dev/null || pkgs+=(git)
        git lfs version >/dev/null 2>&1 || pkgs+=(git-lfs)
        command -v curl >/dev/null || pkgs+=(curl)
        command -v unzip >/dev/null || pkgs+=(unzip)
        command -v rsync >/dev/null || pkgs+=(rsync)
        ;;
    *)
        _msg error "Unsupported OS distribution. Exiting."
        return 1
        ;;
    esac

    if [ ${#pkgs[@]} -gt 0 ]; then
        _install_packages "${pkgs[@]}" >/dev/null
    fi
}

system_proxy() {
    # 设置系统代理
    case "$1" in
    0 | off | disable)
        _msg task "unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY"
        unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY no_proxy NO_PROXY
        ;;
    *)
        local default_no_proxy="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16"
        _msg task "Set proxy environment variables"
        [ -n "$ENV_HTTP_PROXY" ] && export http_proxy="$ENV_HTTP_PROXY" HTTP_PROXY="$ENV_HTTP_PROXY"
        [ -n "$ENV_SOCK_PROXY" ] && export socks_proxy="$ENV_SOCK_PROXY" SOCKS_PROXY="$ENV_SOCK_PROXY"
        if [ -n "$ENV_NO_PROXY" ]; then
            export no_proxy="$ENV_NO_PROXY" NO_PROXY="$ENV_NO_PROXY"
        else
            export no_proxy="$default_no_proxy" NO_PROXY="$default_no_proxy"
        fi
        if [ -n "$ENV_HTTPS_PROXY" ]; then
            export https_proxy="$ENV_HTTPS_PROXY" HTTPS_PROXY="$ENV_HTTPS_PROXY"
        elif [ -n "$ENV_HTTP_PROXY" ]; then
            export https_proxy="$ENV_HTTP_PROXY" HTTPS_PROXY="$ENV_HTTP_PROXY"
        fi
        if [ -n "$ENV_ALL_PROXY" ]; then
            export all_proxy="$ENV_ALL_PROXY" ALL_PROXY="$ENV_ALL_PROXY"
        elif [ -n "$ENV_HTTP_PROXY" ]; then
            export all_proxy="$ENV_HTTP_PROXY" ALL_PROXY="$ENV_HTTP_PROXY"
        fi
        ;;
    esac
}

#
# Certificate management module for deployment script
# Handles SSL certificate operations using acme.sh

_aliyun_domain_list_once() {
    # 单轮取域名列表：每页上限 100，按 total 翻页取全；任一页取不到即返回 1 让调用方决定是否升级插件重试
    # 输出：每行一个域名
    local profile="${1:?profile required}" page=1 total=0 chunk domains=""
    while :; do
        chunk="$(aliyun --profile "${profile}" domain list --page "${page}" --limit 100 2>/dev/null)" || return 1
        [[ -n "${chunk}" ]] || return 1
        domains+="$(printf '%s' "${chunk}" | jq -r '.domains[]?.domain // empty')"$'\n'
        total="$(printf '%s' "${chunk}" | jq -r '.total // 0')"
        [[ "${total}" =~ ^[0-9]+$ ]] || total=0
        (( page * 100 >= total )) && break
        (( page >= 20 )) && break   # 2000 个域名的硬上限，防 total 异常导致死循环
        page=$((page + 1))
    done
    printf '%s\n' "${domains}" | awk 'NF'
}

_aliyun_domain_list() {
    # 列出阿里云账号下全部域名（走 domain 插件子命令）
    # 阿里云 3.5+ 拦截父 CLI 直调域名 OpenAPI（Domain.Cli.UseAliyunDomain），只能 `aliyun domain list`
    # 先直接调；失败（插件缺失/版本过旧被拦）时 `aliyun plugin install` 装或升到索引最新版后重试一次
    #   —— 重复 install 是幂等的，已是最新时不会产生变更；只在出错时才付这次网络开销
    # 两次都失败返回 1，由调用方打 error 并跳过阿里云域名（不静默）
    local profile="${1:?profile required}" result=""
    if result="$(_aliyun_domain_list_once "${profile}")"; then
        printf '%s\n' "${result}" | awk 'NF'
        return 0
    fi
    _msg note "aliyun domain list failed; installing/upgrading aliyun-cli-domain and retrying"
    aliyun plugin install --name aliyun-cli-domain >/dev/null 2>&1 || true
    if result="$(_aliyun_domain_list_once "${profile}")"; then
        printf '%s\n' "${result}" | awk 'NF'
        return 0
    fi
    _msg error "aliyun domain list still failing after plugin install/upgrade"
    return 1
}

_tencent_dnspod_domains() {
    # 列出腾讯云 DNSPod 账号下全部域名（证书续期用），每行一个
    # 必须查 dnspod DescribeDomainList：域名注册产品 domain DescribeDomainNameList 只列注册域名，
    #   DNSPod 托管域名返回空（2026-12 oupire 账号 DomainSet=[]，实际 DNSPod 下有 2 个域名）
    # AK 走环境变量传入 tccli，不执行 `tccli configure set`，避免覆盖本机 default profile
    # 分页：返回 DomainCountInfo.DomainTotal，Limit 100 翻到底（另设 20 页上限防异常死循环）
    local secret_id="${1:-}" secret_key="${2:-}" offset=0 limit=100 total=0 count=0 chunk domains=""
    if [[ -z "${secret_id}" || -z "${secret_key}" ]]; then
        _msg error "Missing Tencent SecretId/SecretKey in account file"
        return 1
    fi
    local skipped line
    while :; do
        chunk="$(TENCENTCLOUD_SECRET_ID="${secret_id}" TENCENTCLOUD_SECRET_KEY="${secret_key}" \
            tccli dnspod DescribeDomainList --Limit "${limit}" --Offset "${offset}" --output json 2>/dev/null)" || return 1
        [[ -n "${chunk}" ]] || return 1
        ## 只取 DNSPod 真能应答 DNS-01 的域名：
        ##   Status != ENABLE（如 PAUSE：解析被暂停，TXT 写进去不会对外生效）
        ##   DNSStatus == DNSERROR（NS 不指向 DNSPod，如域名已迁到 Cloudflare）
        ## 这类域名要在实际托管 DNS 的账号文件里续签，这里跳过并提示（写 stderr，别污染域名列表）
        domains+="$(printf '%s' "${chunk}" | jq -r '.DomainList[]? | select(.Status == "ENABLE") | select((.DNSStatus // "") != "DNSERROR") | .Name')"$'\n'
        skipped="$(printf '%s' "${chunk}" | jq -r '.DomainList[]? | select(.Status != "ENABLE" or ((.DNSStatus // "") == "DNSERROR")) | "\(.Name) Status=\(.Status) DNSStatus=\(.DNSStatus // "-")"')"
        if [[ -n "${skipped}" ]]; then
            while IFS= read -r line; do
                [[ -n "${line}" ]] && _msg warn "skip ${line} (DNS not served by DNSPod)" >&2
            done <<<"${skipped}"
        fi
        total="$(printf '%s' "${chunk}" | jq -r '.DomainCountInfo.DomainTotal // 0')"
        count="$(printf '%s' "${chunk}" | jq -r '.DomainList | length')"
        [[ "${total}" =~ ^[0-9]+$ ]] || total=0
        [[ "${count}" =~ ^[0-9]+$ ]] || count=0
        offset=$((offset + limit))
        (( offset >= total || count == 0 )) && break
        (( offset >= 2000 )) && break
    done
    printf '%s\n' "${domains}" | awk 'NF'
}

system_cert_renew() {
    # 续期 SSL 证书（内部函数）
    # This function handles the actual certificate renewal process
    ## RUN 单数组成员（-r/--renew-cert 触发，parse 组装），无守卫直接执行
    # 读取 ${HOME}/.acme.sh/account.conf.*.dns_* 账号文件；由 config_deploy_setup 在
    # G_DATA/.acme.sh 存在时链接 $HOME/.acme.sh，故 RUN 中须排在其之后
    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        exit 0
    fi
    if ${G_DRY_RUN:-false}; then
        _msg note "[dry-run] system_cert_renew:"
        _msg note "  install acme.sh + loop renew all certs (${acme_home:-~/.acme.sh})"
        exit 0
    fi

    _msg task "Renewing SSL certificates"

    local acme_home="${HOME}/.acme.sh"
    local acme_cmd="${acme_home}/acme.sh"
    local acme_cert_dest="${acme_home}/dest"
    local run_hook domains="" file dns_type random_minute api_head api_godaddy

    ## install acme.sh / 安装 acme.sh
    command -v crontab &>/dev/null || _install_packages cron
    _install_acme_official

    [ -d "$acme_cert_dest" ] || mkdir -p "$acme_cert_dest"

    ## 生成 reload.nginx 文件，用于触发 gitlab CI/CD 或自定义部署脚本
    local reload_nginx="$acme_home/reload.nginx"
    run_hook="$acme_home/hook.sh"
    echo "touch ${reload_nginx}" >"$run_hook"
    chmod +x "$run_hook"
    ## According to multiple different account files, loop renewal / 根据多个不同的账号文件,循环续签
    ## support multiple account.conf.* / 支持多账号
    ## 多个账号用文件名区分，例如： account.conf.xxx.dns_ali, account.conf.yyy.dns_cf
    for file in "${acme_home}"/account.conf.*.dns_*; do
        if [ -f "$file" ]; then
            _msg note "Found $file"
        else
            continue
        fi
        source "$file"
        dns_type="${file##*.}"

        case "${dns_type}" in
        dns_gd)
            _msg warn "dns type: Godaddy"
            api_head="Authorization: sso-key ${SAVED_GD_Key:-none}:${SAVED_GD_Secret:-none}"
            api_godaddy="https://api.godaddy.com/v1/domains"
            if [[ -z "$SAVED_GD_Key" || -z "$SAVED_GD_Secret" ]]; then
                _msg error "Missing Godaddy credentials in $file"
                continue
            fi
            export GD_Key="${SAVED_GD_Key}"
            export GD_Secret="${SAVED_GD_Secret}"
            domains="$(
                curl -fsSL -X GET -H "$api_head" "$api_godaddy" | jq -r '.[].domain' || true
            )"
            ;;
        dns_cf)
            _msg warn "dns type: cloudflare"
            if [ -n "$SAVED_Ali_Key" ]; then
                export Ali_Key=$SAVED_Ali_Key
            fi
            if [ -n "$SAVED_Ali_Secret" ]; then
                export Ali_Secret=$SAVED_Ali_Secret
            fi
            if [[ -n "$SAVED_CF_API_TOKEN" ]]; then
                export CF_API_TOKEN="$SAVED_CF_API_TOKEN"
            elif [[ -n "$SAVED_CF_Token" && -n "$SAVED_CF_Account_ID" ]]; then
                export CF_Token="$SAVED_CF_Token"
                export CF_Account_ID="$SAVED_CF_Account_ID"
            else
                _msg error "Missing Cloudflare credentials in $file"
                continue
            fi
            domains="$(
                curl -fsSL -X GET "https://api.cloudflare.com/client/v4/zones" \
                    -H "Authorization: Bearer ${CF_API_TOKEN:-$CF_Token}" \
                    -H "Content-Type: application/json" | jq -r '.result[].name' || true
            )"
            ;;
        dns_ali)
            _msg warn "dns type: aliyun"
            local profile_name="deploy_${profile_name:-$RANDOM}"
            _install_aliyun_cli
            aliyun configure set \
                --mode AK \
                --profile "${profile_name}" \
                --region "${SAVED_Ali_region:-none}" \
                --access-key-id "${SAVED_Ali_Key:-none}" \
                --access-key-secret "${SAVED_Ali_Secret:-none}"
            export Ali_Key=$SAVED_Ali_Key
            export Ali_Secret=$SAVED_Ali_Secret
            domains="$(_aliyun_domain_list "${profile_name}")" || domains=""
            ;;
        dns_tencent)
            _msg warn "dns type: tencent"
            _install_tencent_cli
            domains="$(_tencent_dnspod_domains "${SAVED_Tencent_SecretId:-}" "${SAVED_Tencent_SecretKey:-}")" || domains=""
            ;;
        dns_manual)
            ## 账号文件里的域名写法两种都支持：domains="a.com b.com" 或数组 domains=(a.com b.com)
            ## source 之后统一展开即可；不要再 sed 抠字面量（数组会带出括号变成 "(a.com)"）
            domains="${domains[*]:-}"
            _msg error "dns_manual account skipped: manual mode cannot auto-renew (${file}); migrate it to dns_ali / dns_cf / dns_gd / dns_tencent"
            continue
            ;;
        *)
            _msg warn "unknown dns type: ${dns_type} (supported: dns_ali / dns_cf / dns_gd / dns_tencent / dns_manual)"
            continue
            ;;
        esac

        ## single account may have multiple domains / 单个账号可能有多个域名
        if [[ -z "$domains" ]]; then
            _msg warn "No domains found, skipping."
            continue
        fi
        acme_cmd="${acme_home}/acme.sh --accountconf ${file}"
        for domain in ${domains}; do
            _msg note "Checking domain: $domain"
            if ${acme_cmd} --list | grep -qw "$domain"; then
                ## renew cert / 续签证书
                ${acme_cmd} --renew -d "${domain}" --reloadcmd "$run_hook" || true
            else
                ## create cert / 创建证书
                ${acme_cmd} --issue -d "${domain}" -d "*.${domain}" --dns "$dns_type" --renew-hook "$run_hook" || true
            fi
            ## install cert / 安装证书
            ${acme_cmd} --install-cert -d "${domain}" \
                --key-file "${acme_cert_dest}/${domain}.key" \
                --fullchain-file "$acme_cert_dest/${domain}.pem" || true
            ## 随机停顿 5-30分钟
            local random_minute
            random_minute=$((RANDOM % 26 + 5))
            _msg ok "sleep ${random_minute} minutes"
            sleep "${random_minute}"m
        done
    done
    ## deploy with acme_deploy / 自定义部署方式
    if [[ -f "${acme_home}/custom_deploy.sh" ]]; then
        _msg note "Found ${acme_home}/custom_deploy.sh"
        bash "${acme_home}/custom_deploy.sh"
    fi
    ## deploy with gitlab CI/CD / gitlab CI/CD 部署方式（项目名包含 nginx 的项目）
    if [ -f "$reload_nginx" ]; then
        rm -f "$reload_nginx"
        _msg ok "found $reload_nginx"
        ## 使用 glab CLI 触发 pipeline（本机有则直接用，没有则安装单二进制，免 python-gitlab/pipx）
        command -v glab >/dev/null || _install_glab
        local glab_cmd="glab"
        ## 如果定义了变量数组 ENV_NGINX_PROJECT_ID，则使用该数组中的项目 ID 创建 GitLab pipeline
        if [[ -n "${ENV_NGINX_PROJECT_ID[*]:-}" ]]; then
            for id in "${ENV_NGINX_PROJECT_ID[@]}"; do
                _msg note "create gitlab pipeline, project id is $id"
                $glab_cmd api --method POST "projects/${id}/pipeline" --field "ref=main" || true
                echo
            done
        else
            ## 否则使用 gitlab 搜索 nginx 项目
            _msg note "search nginx project in gitlab project list"
            local id
            while read -r id; do
                _msg note "create gitlab pipeline, project id is $id"
                $glab_cmd api --method POST "projects/${id}/pipeline" --field "ref=main" || true
                echo
            done < <($glab_cmd api "projects?search=nginx&simple=true" 2>/dev/null | jq -r '.[].id // empty' || true)
        fi
    else
        _msg warn "not found $reload_nginx, skip create giltab pipeline"
    fi
    _msg task "Certificate renewal completed"
    echo '================================================================'

    if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
        exit 0
    fi
    if ${exec_single_job:-false}; then
        exit 0
    fi
    ## 续签成功即返回 0；此前 `exit $?` 会取到最后一个 if 条件（false）的状态恒为 1
    exit 0
}

system_install_tools() {
    # 无条件安装基础工具（jq）
    # In CI (GITHUB_ACTIONS=true), install all dependencies for validation
    # (jmeter/docker skipped since CI runs inside a container).
    # Other tools are installed on-demand via _install_* at point of use
    # (each _install_* function is idempotent — skips if already present).
    # Returns:
    #   0 if all installations were successful
    #   1 if any installation failed
    ## 基础工具安装
    command -v jq >/dev/null || _install_packages jq

    ## CI 测试：安装所有依赖组件（容器内跳过 jmeter/docker）
    if ${GITHUB_ACTIONS:-false}; then
        _install_aws
        _install_aliyun_cli
        _install_terraform
        _install_kubectl
        _install_helm
        _install_python_element
        _install_glab
    fi
}

check_docker_available() {
    # 检查 Docker 可用（命令存在 + daemon 在跑）；不可用返回 1
    if ! command -v docker &>/dev/null; then
        return 1
    fi
    # 检查 Docker daemon 是否运行
    if ! docker info &>/dev/null; then
        return 1
    fi
    return 0
}

check_k8s_available() {
    # 检查 k8s 可用：优先本机 kubectl，否则用容器化 kubectl 探测；连不上集群返回 1
    ## 本机有 kubectl 用本机（快），否则容器化探测（免安装）
    local kubectl_cmd
    if command -v kubectl &>/dev/null; then
        kubectl_cmd="kubectl"
    elif command -v docker &>/dev/null || command -v podman &>/dev/null; then
        ## 容器化探测：bitnami 镜像默认非 root，kubeconfig 挂到容器内可读路径并指定 KUBECONFIG
        kubectl_cmd="${G_DOCK:-docker} run --rm -e KUBECONFIG=/tmp/.kube/config -v ${HOME}/.kube:/tmp/.kube:ro bitnami/kubectl:latest"
        ## 镜像未拉取时先拉取（cluster-info 需要真实连接，镜像缺失会直接失败）
        "${G_DOCK:-docker}" pull -q bitnami/kubectl:latest >/dev/null 2>&1 || true
    else
        return 1
    fi
    # 检查 kubectl 是否能连接到集群
    if ! $kubectl_cmd cluster-info &>/dev/null; then
        return 1
    fi
    # 检查 helm 是否可用（可选，但推荐）
    if ! command -v helm &>/dev/null && ! command -v docker &>/dev/null; then
        _msg warn "Helm is not installed, but kubectl is available" >&2
        return 0 # kubectl 可用即可
    fi
    return 0
}

check_helm_charts_exist() {
    # 检查 Helm charts 目录是否存在（依次尝试多个可能位置）；不存在返回 1
    local release_name="${1:-}"
    local helm_dirs

    # 如果没有提供 release_name，尝试从环境变量获取
    [[ -z "$release_name" && -n "${G_REPO_NAME:-}" ]] && release_name="$(format_release_name 2>/dev/null || echo "${G_REPO_NAME}")"

    # 定义可能的 Helm charts 目录
    helm_dirs=(
        "${G_REPO_DIR}/helm/${release_name}"
        "${G_REPO_DIR}/docs/helm/${release_name}"
        "${G_REPO_DIR}/doc/helm/${release_name}"
        "${G_DATA}/helm/${G_REPO_GROUP_PATH_SLUG:-}/${G_NAMESPACE:-}/${release_name}"
        "${G_DATA}/helm/${G_REPO_GROUP_PATH_SLUG:-}/${release_name}"
        "${G_DATA}/helm/${release_name}"
    )

    # 检查是否有目录存在
    for dir in "${helm_dirs[@]}"; do
        [[ -n "$dir" && -d "$dir" ]] && return 0
    done

    return 1
}
