#!/usr/bin/env bash
# shellcheck disable=SC2016
# -*- coding: utf-8 -*-

# RDS (关系型数据库) 相关函数 - 使用新框架重构

# 加载基础框架
# shellcheck source=/dev/null
[ -f "${SCRIPT_DIR}/base.sh" ] && source "${SCRIPT_DIR}/base.sh"

show_rds_help() {
    echo "RDS (关系型数据库) 操作："
    echo "  get [<实例ID>] [format]             - 列出 RDS 实例；指定实例ID则查询该实例详情（format: human/json/tsv）"
    echo "  add <名称> <引擎> <版本> <规格> [地域]  - 创建 RDS 实例"
    echo "  set [<实例ID>] [<新名称>] [地域]        - 更新 RDS 实例（实例ID和新名称都是可选的，可使用fzf选择）"
    echo "  del [<实例ID>] [地域]                   - 删除 RDS 实例（实例ID可选，可使用fzf选择）"
    echo "  add-acc <实例ID> <账号> <密码> [描述] - 创建数据库账号（顺带建同名库，字符集按引擎默认）"
    echo "  del-acc <实例ID> <账号>             - 删除数据库账号"
    echo "  get-acc <实例ID> [format]           - 列出数据库账号"
    echo "  set-acc <实例ID> <账号> <数据库名[,数据库名...]> [rw|ro] - 设置账号数据库权限（rw=读写 默认，ro=只读；支持多库）
                                         注意：PostgreSQL 该接口只支持 DBOwner，故 rw 映射为 DBOwner、ro 不支持"
    echo "  set-pass <实例ID> <账号> [新密码]       - 重置账号密码（省略密码则随机生成两段式 xxxxxxx-yyyyyyy）"
    echo "  get-db <实例ID> [format]                - 列出数据库"
    echo "  add-db <实例ID> <数据库名> [字符集]     - 创建数据库（字符集缺省按引擎：MySQL utf8mb4、PG UTF8,C,en_US.utf8、SQLServer Chinese_PRC_CI_AS）"
    echo "  del-db <实例ID> <数据库名>              - 删除数据库"
    echo "  get-bak [<实例ID>] [format]          - 列出实例备份集"
    echo "  del-bak [<实例ID>] [<备份ID>]        - 删除备份集（可用 fzf 选择；自动备份保留期内不可删）"
    echo "  get-ip [<实例ID>]                      - 列出实例 IP 白名单"
    echo "  set-ip <实例ID> <IP列表> [组名]         - 设置实例 IP 白名单（覆盖模式）"
    echo "  add-ip <实例ID> <IP列表>                - 追加 IP 到白名单"
    echo "  del-ip <实例ID> <IP列表>                - 从白名单删除指定 IP"
    echo "  clear-ip [<实例ID>] [组名]               - 清空实例 IP 白名单（保留 127.0.0.1），不指定组名则清空所有组"
    echo "  recovery-time [<实例ID>]                - 查询可恢复时间范围（需开启日志备份，显示本地时间）"
    echo "  restore-clone [实例ID] [备份ID|时间点] [新实例名] - 克隆实例恢复（Serverless）"
    echo "  restore-table <实例ID> <备份ID|时间点> <TableMeta> - 库表恢复到原实例（MySQL/PostgreSQL）"
    echo
    echo "示例："
    echo "  $0 rds get"
    echo "  $0 rds get json"
    echo "  $0 rds get pgm-xxx json        # 查看单个实例详情（DescribeDBInstances 按 ID 过滤）"
    echo "  $0 rds add my-rds MySQL 8.0 rds.mysql.x4.large"
    echo "  $0 rds set rm-xxx new-name"
    echo "  $0 rds del rm-xxx"
    echo "  $0 rds add-acc rm-xxx myuser mypassword '测试账号'"
    echo "  $0 rds del-acc rm-xxx myuser"
    echo "  $0 rds get-acc rm-xxx"
    echo "  $0 rds set-acc rm-xxx myuser mydb rw"
    echo "  $0 rds set-acc rm-xxx myuser mydb ro"
    echo "  $0 rds set-acc rm-xxx myuser mydb1,mydb2 ro   # 一次授权多个库；权限可省略（默认 rw）；库名可省略用 fzf Tab 多选"
    echo "  $0 rds set-pass rm-xxx myuser                  # 重置密码（回车随机生成）"
    echo "  $0 rds set-pass rm-xxx myuser 'NewPass123@'"
    echo "  $0 rds get-db rm-xxx"
    echo "  $0 rds add-db rm-xxx mydb utf8mb4"
    echo "  $0 rds del-db rm-xxx mydb"
    echo "  $0 rds get-bak rm-xxx"
    echo "  $0 rds del-bak rm-xxx 902xxxx"
    echo "  $0 rds get-ip rm-xxx"
    echo "  $0 rds set-ip rm-xxx '192.168.1.1,10.0.0.0/8'"
    echo "  $0 rds add-ip rm-xxx '58.213.75.137'"
    echo "  $0 rds del-ip rm-xxx '58.213.75.137'"
    echo "  $0 rds clear-ip rm-xxx"
    echo "  $0 rds clear-ip rm-xxx default"
    echo "  $0 rds recovery-time rm-xxx"
    echo "  $0 rds restore-clone                    # 交互选择实例、备份、可省略新实例名"
    echo "  $0 rds restore-table rm-xxx 902xxxx '[{\"type\":\"db\",\"name\":\"mydb\",\"newname\":\"mydb_restored\"}]'"
    echo ""
    echo "注意：对于所有带有可选参数的命令，如果未提供参数，将使用 fzf 交互式选择。"
}

handle_rds_commands() {
    local operation=${1:-get}
    shift

    case "$operation" in
    get) rds_list "$@" ;;
    add) rds_create "$@" ;;
    set) rds_update "$@" ;;
    del) rds_delete "$@" ;;
    add-acc) rds_account_create "$@" ;;
    del-acc) rds_account_delete "$@" ;;
    get-acc) rds_account_list "$@" ;;
    set-acc) rds_account_grant "$@" ;;
    set-pass) rds_account_password_set "$@" ;;
    get-db) rds_db_list "$@" ;;
    add-db) rds_db_create "$@" ;;
    del-db) rds_db_delete "$@" ;;
    get-bak | get-backup | backup-list) rds_backup_list "$@" ;;
    del-bak | del-backup) rds_backup_delete "$@" ;;
    get-ip) rds_ip_get "$@" ;;
    set-ip) rds_ip_set "$@" ;;
    add-ip) rds_ip_add "$@" ;;
    del-ip) rds_ip_del "$@" ;;
    clear-ip) rds_ip_clear "$@" ;;
    recovery-time) rds_recovery_time "$@" ;;
    restore-clone) rds_restore_clone "$@" ;;
    restore-table) rds_restore_table "$@" ;;
    help) show_rds_help ;;
    *)
        echo "错误：未知的 RDS 操作：$operation" >&2
        show_rds_help
        exit 1
        ;;
    esac
}

# 使用新框架的列表函数
# rds get [<实例ID>] [format]：不带实例ID列出全部实例；指定实例ID则查询该单个实例（DescribeDBInstances 按 ID 过滤）
rds_list() {
    local instance_id=$1
    local format=${2:-human}

    # 兼容：仅传 format（如 `rds get json`），则第一个位置参数其实是输出格式
    if is_output_format "$instance_id"; then
        format=$instance_id
        instance_id=""
    fi

    local table_header="DBInstanceId\tDBInstanceDescription\tDBInstanceStatus\tEngine\tEngineVersion\tDBInstanceClass\tRegionId\tCreateTime"
    local jq_filter=".Items.DBInstance[] | [.DBInstanceId, .DBInstanceDescription, .DBInstanceStatus, .Engine, .EngineVersion, .DBInstanceClass, .RegionId, .CreateTime] | @tsv"
    local status_mapper='BEGIN {FS="\t"; OFS="\t"}
    {
        status = $3;
        if (status == "Running") status = "运行中";
        else if (status == "Stopped") status = "已停止";
        else status = "未知";
        printf "%-16s  %-18s  %-6s  %-6s  %-5s  %-17s  %-12s  %s\n", $1, $2, status, $4, $5, $6, $7, $8
    }'

    # 指定实例ID则按 ID 过滤，否则查当前 region 全部实例
    local api_args=("--biz-region-id" "${region:-}")
    if [ -n "$instance_id" ]; then
        api_args+=(--db-instance-id "$instance_id")
    fi

    local result
    if ! result=$(call_aliyun_api rds describe-db-instances "${api_args[@]}"); then
        echo "错误：无法获取 RDS 实例。请检查您的凭证和权限。" >&2
        return 1
    fi

    local title="列出 RDS 实例："
    [ -n "$instance_id" ] && title="RDS 实例 $instance_id ："

    format_output \
        "$result" \
        "$format" \
        "rds" \
        "get" \
        "$table_header" \
        "$jq_filter" \
        "$status_mapper" \
        "没有找到 RDS 实例。" \
        "$title"
}

# 使用新框架的创建函数
rds_create() {
    local name=$1 engine=$2 version=$3 class=$4

    # 如果没有提供参数，则使用 fzf 交互式选择
    if [ -z "$name" ] || [ -z "$engine" ] || [ -z "$version" ] || [ -z "$class" ]; then
        echo "使用 fzf 交互式模式创建 RDS 实例"

        # 输入名称
        if [ -z "$name" ]; then
            read -r -p "请输入 RDS 实例名称: " name
            if [ -z "$name" ]; then
                echo "错误：实例名称不能为空。" >&2
                return 1
            fi
        fi

        # 选择引擎
        if [ -z "$engine" ]; then
            echo "正在获取可用的数据库引擎..."
            local engine_result
            engine_result=$(call_aliyun_api rds describe-regions 2>/dev/null)
            local ret=$?
            if [ $ret -eq 0 ] && [ -n "$engine_result" ]; then
                # 获取支持的数据库引擎
                local engine_list="MySQL
PostgreSQL
SQLServer
MariaDB"
                echo "使用可用引擎列表。"
            else
                echo "警告：无法获取可用引擎，使用默认列表。" >&2
                local engine_list="MySQL
PostgreSQL
SQLServer"
            fi

            if type select_with_fzf >/dev/null 2>&1; then
                engine=$(select_with_fzf "选择数据库引擎" "$engine_list")
            else
                echo "错误：需要选择数据库引擎，但未找到交互式选择工具。" >&2
                return 1
            fi
        fi

        # 选择版本
        if [ -z "$version" ]; then
            echo "正在获取 $engine 引擎的可用版本..."
            local version_result
            version_result=$(call_aliyun_api rds describe-regions 2>/dev/null)
            local ret=$?

            local version_list
            case "$engine" in
            MySQL)
                if [ $ret -eq 0 ] && [ -n "$version_result" ]; then
                    version_list="8.0
5.7
5.6"
                else
                    version_list="8.0
5.7
5.6"
                fi
                ;;
            PostgreSQL)
                if [ $ret -eq 0 ] && [ -n "$version_result" ]; then
                    version_list="16.0
15.0
14.0
13.0"
                else
                    version_list="14.0
13.0
12.0"
                fi
                ;;
            SQLServer)
                if [ $ret -eq 0 ] && [ -n "$version_result" ]; then
                    version_list="2022
2019
2017
2016"
                else
                    version_list="2019
2017
2016"
                fi
                ;;
            MariaDB)
                if [ $ret -eq 0 ] && [ -n "$version_result" ]; then
                    version_list="10.11
10.6
10.5
10.4"
                else
                    version_list="10.5
10.4
10.3"
                fi
                ;;
            *)
                echo "错误：不支持的数据库引擎：$engine" >&2
                return 1
                ;;
            esac
            if type select_with_fzf >/dev/null 2>&1; then
                version=$(select_with_fzf "选择数据库版本" "$version_list")
            else
                echo "错误：需要选择数据库版本，但未找到交互式选择工具。" >&2
                return 1
            fi
        fi

        # 选择规格
        if [ -z "$class" ]; then
            echo "正在获取 $engine $version 的可用实例规格..."
            local class_result class_list
            class_result=$(call_aliyun_api rds describe-available-classes \
                --biz-region-id "${region:-}" \
                --engine "$engine" \
                --engine-version "$version" \
                --instance-charge-type "PostPaid" \
                --category "Basic" \
                --db-instance-storage-type "cloud_essd" \
                --zone-id "$(call_aliyun_api rds describe-zones --biz-region-id "${region:-}" 2>/dev/null | jq -r '.Zones.Zone[0].ZoneId')" 2>/dev/null)
            local ret=$?
            if [ $ret -eq 0 ] && [ -n "$class_result" ]; then
                class_list=$(echo "$class_result" | jq -r '.Items.DBInstanceClass[].DBInstanceClass' | sort -u)

                if [ -z "$class_list" ]; then
                    echo "警告：无法从 API 获取实例规格，使用备用列表。" >&2
                    case "$engine" in
                    MySQL | PostgreSQL)
                        class_list="rds.mysql.c1.small
rds.mysql.c1.medium
rds.mysql.c2.large
rds.mysql.c3.xlarge
rds.mysql.c4.2xlarge
rds.pg.c1.small
rds.pg.c1.medium
rds.pg.c2.large
rds.pg.c3.xlarge
rds.pg.c4.2xlarge"
                        ;;
                    SQLServer)
                        class_list="rds.mssql.c1.small
rds.mssql.c1.medium
rds.mssql.c2.large
rds.mssql.c3.xlarge
rds.mssql.c4.2xlarge"
                        ;;
                    MariaDB)
                        class_list="rds.maria.c1.small
rds.maria.c1.medium
rds.maria.c2.large
rds.maria.c3.xlarge"
                        ;;
                    esac
                fi
            else
                echo "警告：调用 DescribeAvailableClasses API 失败，使用备用列表。" >&2
                case "$engine" in
                MySQL | PostgreSQL)
                    class_list="rds.mysql.c1.small
rds.mysql.c1.medium
rds.mysql.c2.large
rds.mysql.c3.xlarge
rds.mysql.c4.2xlarge
rds.pg.c1.small
rds.pg.c1.medium
rds.pg.c2.large
rds.pg.c3.xlarge
rds.pg.c4.2xlarge"
                    ;;
                SQLServer)
                    class_list="rds.mssql.c1.small
rds.mssql.c1.medium
rds.mssql.c2.large
rds.mssql.c3.xlarge
rds.mssql.c4.2xlarge"
                    ;;
                MariaDB)
                    class_list="rds.maria.c1.small
rds.maria.c1.medium
rds.maria.c2.large
rds.maria.c3.xlarge"
                    ;;
                esac
            fi

            if type select_with_fzf >/dev/null 2>&1; then
                class=$(select_with_fzf "选择实例规格" "$class_list")
            else
                echo "错误：需要选择实例规格，但未找到交互式选择工具。" >&2
                return 1
            fi
        fi
    fi

    if ! validate_required_params "$name" "$engine" "$version" "$class" "错误：名称、引擎、版本和规格不能为空。"; then
        echo "用法：rds add <名称> <引擎> <版本> <规格> [地域]" >&2
        return 1
    fi

    echo "创建 RDS 实例："
    call_api_logged "rds" "create" "错误：RDS 实例创建失败。" \
        -- rds create-db-instance \
        --biz-region-id "$region" \
        --engine "$engine" \
        --engine-version "$version" \
        --db-instance-class "$class" \
        --db-instance-storage 20 \
        --db-instance-net-type Internet \
        --security-ip-list "0.0.0.0/0" \
        --pay-type Postpaid \
        --db-instance-description "$name"
}

# 使用新框架的更新函数
rds_update() {
    local instance_id new_name=$2

    instance_id=$(_rds_resolve_instance_id "$1" "选择要更新的 RDS 实例") || return 1

    # 输入新名称
    if [ -z "$new_name" ]; then
        read -r -p "请输入新的实例名称: " new_name
        if [ -z "$new_name" ]; then
            echo "错误：新名称不能为空。" >&2
            return 1
        fi
    fi

    echo "更新 RDS 实例："
    call_api_logged "rds" "update" "错误：RDS 实例更新失败。" \
        -- rds modify-db-instance-description \
        --biz-region-id "$region" \
        --db-instance-id "$instance_id" \
        --db-instance-description "$new_name"
}

# 使用新框架的删除函数
rds_delete() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择要删除的 RDS 实例") || return 1

    if ! confirm_action "删除 RDS 实例：$instance_id"; then
        return 1
    fi

    call_api_del_logged "rds" "$instance_id" "RDS实例" "错误：RDS 实例删除失败。" \
        -- rds delete-db-instance \
        --db-instance-id "$instance_id" \
        --biz-region-id "$region"
}

# 创建数据库账号（保持原有逻辑，但使用框架函数）
rds_account_create() {
    local instance_id=$1
    local account_name=$2
    local password=$3
    local description=$4
    local instance_desc=""

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择要创建账号的 RDS 实例") || return 1

    # 如果没有提供账号名，则交互式输入
    if [ -z "$account_name" ]; then
        read -r -p "请输入账号名称: " account_name
        if [ -z "$account_name" ]; then
            echo "错误：账号名不能为空。" >&2
            return 1
        fi
    fi

    # 未提供密码则用 _gen_password 生成合规口令（7-7 两段式，自带 -）；手传的不做本地校验
    [ -n "$password" ] || password=$(_gen_password)

    # 如果没有提供描述，则交互式输入
    if [ -z "$description" ]; then
        read -r -p "请输入描述 (回车使用默认描述): " desc_input
        description=${desc_input:-"Created by CLI"}
    fi

    if ! validate_required_params "$instance_id" "$account_name" "错误：实例ID和账号名不能为空。"; then
        echo "用法：rds add-acc <实例ID> <账号> [密码] [描述]" >&2
        return 1
    fi

    # 先创建同名数据库；字符集按实例引擎取（不能写死 utf8mb4：PostgreSQL / SQL Server 不支持）
    local engine charset
    engine=$(_rds_instance_engine "$instance_id")
    charset=$(_rds_default_charset "$engine")
    echo "创建同名数据库（${engine:-引擎未知}，字符集 ${charset}）..."
    if ! rds_db_create "$instance_id" "$account_name" "$charset"; then
        echo "错误：数据库创建失败。"
        return 1
    fi

    echo "创建 RDS 账号："
    echo "实例ID: $instance_id"
    echo "实例名称: $instance_desc"
    echo "账号/密码: $account_name  /  $password"
    echo "描述: $description"

    local result
    result=$(call_aliyun_api rds create-account \
        --biz-region-id "$region" \
        --db-instance-id "$instance_id" \
        --account-name "$account_name" \
        --account-password "$password" \
        --account-description "$description" \
        --account-type Normal)
    local ret=$?
    if [ $ret -eq 0 ]; then
        echo "账号创建成功："
        echo "$result" | jq '.'

        # 等待账号创建完成
        echo "等待账号创建完成..."
        sleep 5

        # 自动设置默认权限（rw；PostgreSQL 会被映射为 DBOwner）
        if ! rds_account_grant "$instance_id" "$account_name" "$account_name" "rw"; then
            echo "警告：默认权限设置失败，请手动设置权限。"
        fi
        log_result "${profile:-}" "$region" "rds" "account-create" "$result"
    else
        echo "错误：账号创建失败。"
        echo "$result"
        return 1
    fi
}

# 私有解析器：RDS 账号名（需传入 instance_id）
_rds_resolve_account_name() {
    resolve_resource_id "$1" "${2:-选择 RDS 账号}" "错误：没有找到 RDS 账号。" \
        '.Accounts.DBInstanceAccount[] | "\(.AccountName) (\(.AccountDescription)) [\(.AccountStatus)]"' \
        -- rds describe-accounts --db-instance-id "$3" --biz-region-id "${region:-}"
}

# 私有解析器：RDS 数据库名（需传入 instance_id）
_rds_resolve_db_name() {
    resolve_resource_id "$1" "${2:-选择数据库}" "错误：没有找到数据库。" \
        '.Databases.Database[] | "\(.DBName) [\(.CharacterSetName)] [\(.DBStatus)]"' \
        -- rds describe-databases --db-instance-id "$3" --biz-region-id "${region:-}"
}

_rds_csv_normalize() {
    # 归一化逗号分隔列表：去空白、去空项，输出单行逗号分隔
    echo "$1" | tr ',' '\n' | tr -d ' ' | awk 'NF' | paste -sd, -
}

_rds_pick_db_names_multi() {
    # 多选数据库（fzf -m，Tab 多选）；唯一候选自动选中。stdout 输出逗号分隔库名
    local instance_id=$1
    local result cand picked
    if ! result=$(call_aliyun_api rds describe-databases --db-instance-id "${instance_id}" --biz-region-id "${region:-}" 2>/dev/null); then
        echo "错误：无法获取数据库列表。" >&2
        return 1
    fi
    cand=$(echo "${result}" | jq -r '.Databases.Database[] | "\(.DBName) [\(.CharacterSetName)] [\(.DBStatus)]"' 2>/dev/null)
    if [ -z "${cand}" ]; then
        echo "错误：该实例没有数据库。" >&2
        return 1
    fi
    if [ "$(echo "${cand}" | grep -c '[^[:space:]]')" -eq 1 ]; then
        echo "${cand}" | awk '{print $1}'
        return 0
    fi
    if ! picked=$(select_with_fzf "选择数据库（Tab 多选）" "${cand}" -m); then
        return 1
    fi
    echo "${picked}" | awk '{print $1}' | paste -sd, -
}

# 删除数据库账号（使用框架函数）
rds_account_delete() {
    local instance_id account_name=$2

    instance_id=$(_rds_resolve_instance_id "$1" "选择 RDS 实例") || return 1
    account_name=$(_rds_resolve_account_name "$account_name" "选择要删除的 RDS 账号" "$instance_id") || return 1
    account_name=$(echo "$account_name" | awk '{print $1}')

    if ! confirm_action "删除 RDS 账号：$account_name"; then
        return 1
    fi

    call_api_del_logged "rds" "$account_name" "RDS账号" "错误：账号删除失败。" \
        -- rds delete-account \
        --db-instance-id "$instance_id" \
        --account-name "$account_name" \
        --biz-region-id "$region"
}

# 列出数据库账号（使用框架函数）
rds_account_list() {
    local instance_id=$1
    local format=${2:-human}

    if is_output_format "$instance_id"; then
        format=$instance_id
        instance_id=""
    fi

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择要查看账号的 RDS 实例") || return 1

    local table_header="AccountName\tAccountType\tAccountStatus\tAccountDescription\tDBName\tAccountPrivilege\tAccountPrivilegeDetail"
    local jq_filter=".Accounts.DBInstanceAccount[] |
        . as \$account |
        (.DatabasePrivileges.DatabasePrivilege // []) |
        if length > 0 then
            .[] | [
                \$account.AccountName,
                \$account.AccountType,
                \$account.AccountStatus,
                \$account.AccountDescription,
                .DBName,
                .AccountPrivilege,
                (.AccountPrivilegeDetail | split(\",\")[0:3] | join(\",\") + \"...\")
            ] | @tsv
        else
            [
                \$account.AccountName,
                \$account.AccountType,
                \$account.AccountStatus,
                \$account.AccountDescription,
                \"-\",
                \"-\",
                \"-\"
            ] | @tsv
        end"
    local status_mapper='BEGIN {FS="\t"; OFS="\t"} {printf "%-18s  %-10s  %-8s  %-20s  %-16s  %-10s  %s\n", $1, $2, $3, substr($4, 1, 18), $5, $6, $7}'

    local result
    result=$(call_aliyun_api rds describe-accounts --db-instance-id "$instance_id" --biz-region-id "$region" 2>/dev/null)
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：无法获取账号列表。" >&2
        return 1
    fi

    format_output \
        "$result" \
        "$format" \
        "rds" \
        "account-list" \
        "$table_header" \
        "$jq_filter" \
        "$status_mapper" \
        "没有找到账号。" \
        "列出 RDS 账号："
}

# 列出数据库（使用框架函数）
rds_db_list() {
    local instance_id=$1
    local format=${2:-human}

    if is_output_format "$instance_id"; then
        format=$instance_id
        instance_id=""
    fi

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择要查看数据库的 RDS 实例") || return 1

    local table_header="DBName\tCharacterSetName\tDBStatus\tDBDescription"
    local jq_filter=".Databases.Database[] | [.DBName, .CharacterSetName, .DBStatus, .DBDescription] | @tsv"
    local status_mapper='BEGIN {FS="\t"; OFS="\t"} {printf "%-18s  %-15s  %-8s  %s\n", $1, $2, $3, substr($4, 1, 20)}'

    local result
    result=$(call_aliyun_api rds describe-databases --db-instance-id "$instance_id" --biz-region-id "$region" 2>/dev/null)
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：无法获取数据库列表。" >&2
        return 1
    fi

    format_output \
        "$result" \
        "$format" \
        "rds" \
        "db-list" \
        "$table_header" \
        "$jq_filter" \
        "$status_mapper" \
        "没有找到数据库。" \
        "列出数据库："
}

# 创建数据库（使用框架函数）
rds_db_create() {
    local instance_id=$1
    local db_name=$2
    # 不预设默认字符集：空则下面按引擎取（PHP 的 utf8mb4 在 PG/SQL Server 上非法）
    local charset=${3:-}

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择要创建数据库的 RDS 实例") || return 1

    # 如果没有提供数据库名，则交互式输入
    if [ -z "$db_name" ]; then
        read -r -p "请输入数据库名: " db_name
        if [ -z "$db_name" ]; then
            echo "错误：数据库名不能为空。" >&2
            return 1
        fi
    fi

    # 字符集缺省按实例引擎取：MySQL 的 utf8mb4 在 PostgreSQL / SQL Server 上非法
    local engine
    engine=$(_rds_instance_engine "$instance_id")
    if [ -z "$charset" ]; then
        local charset_list=""
        case "$engine" in
        MySQL | MariaDB)
            charset_list="utf8mb4
utf8
gbk
latin1"
            ;;
        "SQL Server")
            charset_list="Chinese_PRC_CI_AS
Chinese_PRC_CS_AS
SQL_Latin1_General_CP1_CI_AS
SQL_Latin1_General_CP1_CS_AS
Chinese_PRC_BIN"
            ;;
        esac
        if [ -n "$charset_list" ] && type select_with_fzf >/dev/null 2>&1; then
            charset=$(select_with_fzf "选择字符集（${engine:-未知引擎}）" "$charset_list")
        fi
        if [ -z "$charset" ]; then
            charset=$(_rds_default_charset "$engine")
            echo "字符集采用引擎默认：${charset}（${engine:-引擎未知}）"
        fi
    fi

    if ! validate_required_params "$instance_id" "$db_name" "错误：实例ID和数据库名不能为空。"; then
        echo "用法：rds add-db <实例ID> <数据库名> [字符集]" >&2
        return 1
    fi

    echo "创建数据库："
    echo "实例ID: $instance_id"
    echo "数据库名: $db_name"
    echo "字符集: $charset"

    call_api_logged "rds" "db-create" "错误：数据库创建失败。" \
        -- rds create-database \
        --db-instance-id "$instance_id" \
        --db-name "$db_name" \
        --character-set-name "$charset" \
        --db-description "Created by CLI" \
        --biz-region-id "$region"
}

# 删除数据库（使用框架函数）
rds_db_delete() {
    local instance_id db_name=$2

    instance_id=$(_rds_resolve_instance_id "$1" "选择 RDS 实例") || return 1

    local raw_db
    raw_db=$(_rds_resolve_db_name "$db_name" "选择要删除的数据库" "$instance_id") || return 1
    db_name=$(echo "$raw_db" | awk '{print $1}')

    if ! confirm_action "删除数据库：$db_name"; then
        return 1
    fi

    call_api_del_logged "rds" "$db_name" "数据库" "错误：数据库删除失败。" \
        -- rds delete-database \
        --db-instance-id "$instance_id" \
        --db-name "$db_name" \
        --biz-region-id "$region"
}

# 设置账号数据库权限（使用框架函数）
rds_account_grant() {
    # 支持一次授权多个库：API 的 DBName 接受英文逗号分隔多库，AccountPrivilege 需按序给等量值
    local instance_id=$1
    local account_name=$2
    local db_names=$3
    local privilege=$4

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择 RDS 实例") || return 1

    local raw_acc
    raw_acc=$(_rds_resolve_account_name "$account_name" "选择 RDS 账号" "$instance_id") || return 1
    account_name=$(echo "$raw_acc" | awk '{print $1}')

    # 数据库：逗号分隔多库；未提供时 fzf 多选（Tab）
    local db_list
    if [ -n "${db_names}" ]; then
        db_list=$(_rds_csv_normalize "${db_names}")
    else
        db_list=$(_rds_pick_db_names_multi "${instance_id}") || return 1
    fi
    if [ -z "${db_list}" ]; then
        echo "错误：未选择数据库。" >&2
        return 1
    fi

    # 权限别名归一（rw / ro，兼容中英文全称）；实际 API 取值按引擎映射（PostgreSQL 只有 DBOwner）
    privilege=${privilege:-rw}
    case "${privilege}" in
    rw | RW | 读写 | readwrite | Readwrite | READWRITE | ReadWrite)
        privilege="rw"
        ;;
    ro | RO | 只读 | readonly | Readonly | READONLY | ReadOnly)
        privilege="ro"
        ;;
    *)
        echo "错误：权限仅支持 rw/ro（或 读写/只读、ReadWrite/ReadOnly）。" >&2
        return 1
        ;;
    esac

    local engine privilege_api
    engine=$(_rds_instance_engine "$instance_id")
    privilege_api=$(_rds_grant_privilege "${engine}" "${privilege}") || return 1

    # AccountPrivilege 需与 DBName 数量一致：同一权限按序重复 N 次
    local n_db privilege_list
    n_db=$(echo "${db_list}" | tr ',' '\n' | awk 'NF' | wc -l | tr -d ' ')
    privilege_list=$(awk -v p="${privilege_api}" -v n="${n_db}" 'BEGIN { for (i = 0; i < n; i++) printf "%s%s", (i ? "," : ""), p }')

    echo "设置账号权限："
    echo "实例ID: $instance_id"
    echo "账号名: $account_name"
    echo "数据库: $db_list"
    echo "权限: ${privilege_api}（${engine:-引擎未知}）"

    local result
    if call_api_logged "rds" "account-set" "错误：权限设置失败。" \
        -- rds grant-account-privilege \
        --db-instance-id "$instance_id" \
        --biz-region-id "$region" \
        --account-name "$account_name" \
        --db-name "$db_list" \
        --account-privilege "$privilege_list"; then
        echo "账号 $account_name 已被授予 ${privilege_api} 权限，可访问数据库 $db_list"
    fi
}

rds_account_password_set() {
    # 重置账号密码（ResetAccountPassword）：未提供密码则用 _gen_password 生成合规口令
    local instance_id=$1
    local account_name=$2
    local password=$3

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择 RDS 实例") || return 1

    local raw_acc
    raw_acc=$(_rds_resolve_account_name "$account_name" "选择 RDS 账号" "$instance_id") || return 1
    account_name=$(echo "$raw_acc" | awk '{print $1}')

    [ -n "$password" ] || password=$(_gen_password)

    echo "重置账号密码："
    echo "实例ID: $instance_id"
    echo "账号名: $account_name"
    echo "新密码: $password"

    if call_api_logged "rds" "account-password" "错误：密码重置失败。" \
        -- rds reset-account-password \
        --biz-region-id "$region" \
        --db-instance-id "$instance_id" \
        --account-name "$account_name" \
        --account-password "$password"; then
        echo "账号 $account_name 密码已重置"
    fi
}

# 解析 RDS 实例 ID（未传入时用 fzf 选择）
_rds_resolve_instance_id() {
    resolve_resource_id "$1" "${2:-选择 RDS 实例}" "错误：没有找到 RDS 实例。" \
        '.Items.DBInstance[] | "\(.DBInstanceId) (\(.DBInstanceDescription // .DBInstanceId)) [\(.Engine) \(.EngineVersion)]"' \
        -- rds describe-db-instances --biz-region-id "$region"
}

_rds_instance_engine() {
    # 取实例引擎名（MySQL / MariaDB / PostgreSQL / SQL Server）；查不到则输出空，调用方按默认处理
    call_aliyun_api rds describe-db-instances --biz-region-id "$region" --db-instance-id "${1}" 2>/dev/null |
        jq -r '.Items.DBInstance[0].Engine // empty'
}

_rds_default_charset() {
    # 按引擎给出创建数据库的默认字符集（取值以 `aliyun rds create-database --help` 为准）：
    #   MySQL/MariaDB → utf8mb4；PostgreSQL → "UTF8,C,en_US.utf8"（PG 要求「字符集,Collate,Ctype」三段）；
    #   SQL Server → Chinese_PRC_CI_AS；引擎未知（查询失败）→ utf8mb4
    case "${1}" in
    PostgreSQL) echo "UTF8,C,en_US.utf8" ;;
    "SQL Server") echo "Chinese_PRC_CI_AS" ;;
    *) echo "utf8mb4" ;;
    esac
}

_rds_grant_privilege() {
    # 账号权限别名 → GrantAccountPrivilege 的 AccountPrivilege 取值（各引擎支持集不同，
    # 以 `aliyun rds grant-account-privilege --help` 为准）：
    #   MySQL/MariaDB、SQL Server：rw→ReadWrite、ro→ReadOnly
    #   PostgreSQL：只有 DBOwner（无独立只读）→ rw→DBOwner、ro 直接报错
    # 用法: _rds_grant_privilege <引擎> <rw|ro>；不支持时写 stderr 并返回非 0
    local engine=${1} want=${2}
    if [ "${engine}" = "PostgreSQL" ]; then
        if [ "${want}" = "rw" ]; then
            echo "DBOwner"
            return 0
        fi
        echo "错误：PostgreSQL 的账号权限仅支持 DBOwner（没有独立只读权限），无法授予 ro。" >&2
        return 1
    fi
    case "${want}" in
    rw) echo "ReadWrite" ;;
    ro) echo "ReadOnly" ;;
    *) return 1 ;;
    esac
}

# 列出实例备份集（DescribeBackups）
rds_backup_list() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择要查看备份的 RDS 实例")
    local ret=$?
    [ $ret -ne 0 ] && return 1
    local format=${2:-human}

    local table_header="BackupId\tBackupMode\tBackupStatus\tBackupStartTime\tBackupEndTime\tBackupType\tBackupMethod\tBackupSize\tMetaStatus"
    local jq_filter='.Items.Backup[]? | [.BackupId, .BackupMode, .BackupStatus, .BackupStartTime, .BackupEndTime, .BackupType, .BackupMethod, (.BackupSize // 0 | tostring), (.MetaStatus // "-")] | @tsv'
    local result
    result=$(call_aliyun_api rds describe-backups \
        --db-instance-id "$instance_id" \
        --biz-region-id "$region" \
        --page-size 30 \
        --page-number 1)
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：无法获取备份列表。" >&2
        echo "$result" >&2
        return 1
    fi

    local status_mapper='BEGIN {FS="\t"; OFS="\t"} {
        mode=$2; if(mode=="Manual") mode="手动"; else if(mode=="Automated") mode="自动";
        status=$3; if(status=="Success") status="成功"; else if(status=="Failed") status="失败";
        printf "%-12s  %-6s  %-6s  %s  %s  %-12s  %-8s  %s  %s\n", $1, mode, status, $4, $5, $6, $7, $8, $9
    }'
    format_output "$result" "$format" "rds" "get-bak" "$table_header" "$jq_filter" \
        "$status_mapper" "没有找到备份集。" "列出 RDS 实例备份：$instance_id" \
        "" '.Items.Backup | length'
}

# 删除备份集（仅手动备份或超出保留期的备份可删除）
rds_backup_delete() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择要清理备份的 RDS 实例")
    local ret=$?
    [ $ret -ne 0 ] && return 1
    local backup_id=$2

    if [ -z "$backup_id" ]; then
        backup_id=$(resolve_resource_id "" "选择要删除的备份集" "错误：没有找到备份集。" \
            '.Items.Backup[]? | "\(.BackupId) [\(.BackupMode)] [\(.BackupStatus)] \(.BackupEndTime) \((.BackupSize // 0 | tostring))B"' \
            -- rds describe-backups --db-instance-id "$instance_id" --biz-region-id "$region" \
            --page-size 50 --page-number 1) || return 1
    fi

    if ! validate_required_params "$instance_id" "$backup_id" "错误：实例ID和备份ID不能为空。"; then
        return 1
    fi

    confirm_action "您即将删除 RDS 实例 $instance_id 的备份集：$backup_id" || return 1

    echo "删除备份集："
    call_api_logged "rds" "del-bak" "错误：备份集删除失败（自动备份在保留期内不可删除）。" \
        -- rds delete-backup --db-instance-id "$instance_id" --backup-id "$backup_id" || return 1
    echo "备份集删除成功。"
}

# 时间解析顺序：先 macOS 原生 date，再 gdate，最后 fallback 到 date；任一成功即返回
_rds_local_to_utc() {
    local local_time="$1"
    [ -z "$local_time" ] && return 1
    local epoch out
    # 1. macOS 原生：/usr/bin/date 才支持 -j -f
    if [ "$(uname -s)" = "Darwin" ] && [ -x /usr/bin/date ]; then
        for fmt in "%Y-%m-%dT%H:%M:%S" "%Y-%m-%dT%H:%M" "%Y-%m-%d %H:%M:%S" "%Y-%m-%d %H:%M"; do
            epoch=$(/usr/bin/date -j -f "$fmt" "$local_time" +%s 2>/dev/null)
            if [ -n "$epoch" ] && [ "$epoch" -gt 0 ] 2>/dev/null; then
                out=$(/usr/bin/date -r "$epoch" -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
                [ -n "$out" ] && echo "$out" && return 0
            fi
        done
    fi
    # 2. gdate（GNU coreutils）
    if command -v gdate >/dev/null 2>&1; then
        epoch=$(gdate -d "$local_time" +%s 2>/dev/null)
        if [ -n "$epoch" ] && [ "$epoch" -gt 0 ] 2>/dev/null; then
            out=$(gdate -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
            [ -n "$out" ] && echo "$out" && return 0
        fi
    fi
    # 3. fallback：系统 date（GNU date -d）
    epoch=$(date -d "$local_time" +%s 2>/dev/null)
    if [ -n "$epoch" ] && [ "$epoch" -gt 0 ] 2>/dev/null; then
        out=$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)
        [ -n "$out" ] && echo "$out" && return 0
    fi
    return 1
}

# UTC -> 本地时间（展示用），输出 yyyy-MM-ddTHH:mm:ss（无 Z=本地）。顺序：macOS /usr/bin/date -> gdate -> date
_rds_utc_to_local() {
    local utc_time="$1"
    [ -z "$utc_time" ] && return 1
    local epoch out
    # 1. macOS 原生
    if [ "$(uname -s)" = "Darwin" ] && [ -x /usr/bin/date ]; then
        utc_time="${utc_time/Z/}"
        epoch=$(TZ=UTC /usr/bin/date -j -f "%Y-%m-%dT%H:%M:%S" "$utc_time" +%s 2>/dev/null)
        [ -z "$epoch" ] && epoch=$(TZ=UTC /usr/bin/date -j -f "%Y-%m-%d %H:%M:%S" "${utc_time/T/ }" +%s 2>/dev/null)
        if [ -n "$epoch" ] && [ "$epoch" -gt 0 ] 2>/dev/null; then
            out=$(/usr/bin/date -r "$epoch" "+%Y-%m-%dT%H:%M:%S" 2>/dev/null)
            [ -n "$out" ] && echo "$out" && return
        fi
    fi
    # 2. gdate
    if command -v gdate >/dev/null 2>&1; then
        epoch=$(gdate -d "$utc_time" +%s 2>/dev/null)
        if [ -n "$epoch" ] && [ "$epoch" -gt 0 ] 2>/dev/null; then
            out=$(gdate -d "@$epoch" +%Y-%m-%dT%H:%M:%S 2>/dev/null)
            [ -n "$out" ] && echo "$out" && return
        fi
    fi
    # 3. fallback：系统 date
    epoch=$(date -d "$utc_time" +%s 2>/dev/null)
    if [ -n "$epoch" ] && [ "$epoch" -gt 0 ] 2>/dev/null; then
        out=$(date -d "@$epoch" "+%Y-%m-%dT%H:%M:%S" 2>/dev/null)
        [ -n "$out" ] && echo "$out" && return
    fi
    echo "$1"
}

# 查询可恢复时间范围（DescribeLocalAvailableRecoveryTime）
rds_recovery_time() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择要查询可恢复时间的 RDS 实例")
    local ret=$?
    [ $ret -ne 0 ] && return 1

    local result
    result=$(call_aliyun_api rds describe-local-available-recovery-time --db-instance-id "$instance_id" --biz-region-id "$region")
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：无法获取可恢复时间范围。请确认实例已开启日志备份。" >&2
        echo "$result" >&2
        return 1
    fi

    local begin end begin_local end_local
    begin=$(echo "$result" | jq -r '.RecoveryBeginTime')
    end=$(echo "$result" | jq -r '.RecoveryEndTime')
    begin_local=$(_rds_utc_to_local "$begin")
    end_local=$(_rds_utc_to_local "$end")
    echo "实例: $instance_id"
    echo "可恢复时间范围（本地时间）: $begin_local ~ $end_local"
    echo "（API 用 UTC）: $begin ~ $end"
    echo "$result" | jq '.'
}

# 用 fzf 选择备份或时间点（返回选中的 BackupId 或 RestoreTime）
_rds_select_backup_or_time() {
    local instance_id=$1
    local backups_json
    backups_json=$(call_aliyun_api rds describe-backups --db-instance-id "$instance_id" --biz-region-id "$region" --page-size 50 --page-number 1 2>/dev/null)
    local ret=$?
    if [ $ret -ne 0 ] || [ -z "$backups_json" ]; then
        echo "错误：无法获取备份列表。" >&2
        return 1
    fi
    local list
    list="TIME_POINT	⏱ 按时间点恢复（输入本地时间）"
    local line
    while IFS= read -r line; do
        [ -n "$line" ] && list="$list"$'\n'"$line"
    done < <(echo "$backups_json" | jq -r '.Items.Backup[]? | "\(.BackupId)\t\(.BackupEndTime) \(.BackupMode) \(.BackupStatus)"' 2>/dev/null)
    if [ -z "$list" ] || [ "$list" = "TIME_POINT	⏱ 按时间点恢复（输入本地时间）" ]; then
        echo "没有可用备份，尝试按时间点恢复。" >&2
        list="TIME_POINT	⏱ 按时间点恢复（输入本地时间）"
    fi
    local choice
    if type select_with_fzf >/dev/null 2>&1; then
        choice=$(select_with_fzf "选择备份集或按时间点恢复" "$list")
    else
        echo "请选择备份或时间点（输入备份ID 或本地时间 yyyy-MM-dd HH:mm）：" >&2
        echo "$list" | head -20
        read -r choice
    fi
    [ -z "$choice" ] && return 1
    if [[ "$choice" == TIME_POINT* ]] || [[ "$choice" == *"按时间点恢复"* ]]; then
        local range_json
        range_json=$(call_aliyun_api rds describe-local-available-recovery-time --db-instance-id "$instance_id" --biz-region-id "$region" 2>/dev/null)
        local begin end
        begin=$(echo "$range_json" | jq -r '.RecoveryBeginTime // empty')
        end=$(echo "$range_json" | jq -r '.RecoveryEndTime // empty')
        if [ -n "$begin" ] && [ -n "$end" ]; then
            echo "可恢复时间范围（本地，无 Z）: $(_rds_utc_to_local "$begin") ~ $(_rds_utc_to_local "$end")" >&2
        fi
        read -r -p "输入恢复时间（无Z=本地 带Z=UTC，格式 yyyy-MM-ddTHH:mm:ss）: " restore_time
        if [ -z "$restore_time" ]; then
            echo "错误：未输入时间点。" >&2
            return 1
        fi
        local utc_time
        utc_time=$(_rds_local_to_utc "$restore_time")
        if [ -z "$utc_time" ]; then
            echo "错误：时间格式不正确。" >&2
            return 1
        fi
        echo "RESTORE_TIME:$utc_time"
    else
        local bid
        bid=$(echo "$choice" | awk '{print $1}')
        if [ -n "$bid" ] && [[ "$bid" =~ ^[0-9]+$ ]]; then
            echo "BACKUP_ID:$bid"
        else
            echo "错误：未识别备份ID。" >&2
            return 1
        fi
    fi
}

# 克隆实例恢复（CloneDBInstance）：按备份集或时间点恢复到新实例
rds_restore_clone() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择源 RDS 实例")
    local ret=$?
    [ $ret -ne 0 ] && return 1
    shift

    local backup_or_time=$1
    local new_name=$2

    # 未提供备份/时间点时用 fzf 选择
    if [ -z "$backup_or_time" ]; then
        local selection
        selection=$(_rds_select_backup_or_time "$instance_id")
        local ret=$?
        [ $ret -ne 0 ] && return 1
        if [[ "$selection" == RESTORE_TIME:* ]]; then
            backup_or_time="${selection#RESTORE_TIME:}"
        elif [[ "$selection" == BACKUP_ID:* ]]; then
            backup_or_time="${selection#BACKUP_ID:}"
        else
            echo "错误：未选择有效的备份或时间点。" >&2
            return 1
        fi
    fi

    # 新实例名可选：不填则自动生成（阿里云 API 的 DBInstanceDescription 为可选）
    if [ -z "$new_name" ]; then
        new_name="clone-${instance_id}-$(date +%Y%m%d-%H%M)"
        echo "未指定新实例名，使用: $new_name"
    fi

    local backup_id=""
    local restore_time=""
    if [[ "$backup_or_time" =~ ^[0-9]+$ ]]; then
        backup_id=$backup_or_time
    else
        restore_time=$backup_or_time
        # 若像本地时间（含空格或无 Z），转为 UTC
        if [[ "$restore_time" =~ [\ ] ]] || [[ "$restore_time" != *Z ]]; then
            local utc
            utc=$(_rds_local_to_utc "$restore_time")
            [ -n "$utc" ] && restore_time=$utc
        fi
    fi

    echo "克隆实例恢复：源 $instance_id -> 新实例 $new_name (Serverless)"
    if [ -n "$backup_id" ]; then
        echo "  使用备份集: $backup_id"
    else
        echo "  使用时间点: $restore_time"
    fi

    if ! confirm_action "将创建新 RDS Serverless 实例并产生费用"; then
        return 1
    fi

    # 仅需从源实例取 ZoneId（定价依赖）
    local src_json
    src_json=$(call_aliyun_api rds describe-db-instances --biz-region-id "$region" --db-instance-id "$instance_id" 2>/dev/null)
    local zone_id
    zone_id=$(echo "$src_json" | jq -r --arg id "$instance_id" '.Items.DBInstance[] | select(.DBInstanceId==$id) | .ZoneId // empty')

    # 最少参数：Serverless + VPC + ZoneId + ServerlessConfig
    local api_args=(
        --db-instance-id "$instance_id"
        --pay-type "Serverless"
        --instance-network-type "VPC"
        --db-instance-storage-type "general_essd"
        --db-instance-description "$new_name"
        --category "serverless_basic"
        --serverless-config '{"AutoPause":true,"SwitchForce":true}'
    )
    [ -n "$zone_id" ] && api_args+=(--zone-id "$zone_id")
    [ -n "$backup_id" ] && api_args+=(--backup-id "$backup_id")
    [ -n "$restore_time" ] && api_args+=(--restore-time "$restore_time")

    local result
    result=$(call_aliyun_api rds clone-db-instance --biz-region-id "$region" "${api_args[@]}")
    local ret=$?
    if [ $ret -eq 0 ]; then
        echo "克隆任务已提交："
        echo "$result" | jq '.'
        local new_id
        new_id=$(echo "$result" | jq -r '.DBInstanceId')
        [ -n "$new_id" ] && [ "$new_id" != "null" ] && echo "新实例 ID: $new_id"
        log_result "${profile:-}" "$region" "rds" "restore-clone" "$result"
    else
        echo "错误：克隆实例失败。" >&2
        echo "$result" >&2
        return 1
    fi
}

# 库表恢复到原实例（RestoreTable）：仅 MySQL/PostgreSQL，需开启日志备份
rds_restore_table() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择要恢复库表的 RDS 实例")
    local ret=$?
    [ $ret -ne 0 ] && return 1
    shift

    local backup_or_time=$1
    local table_meta=$2

    if [ -z "$backup_or_time" ]; then
        echo "用法: rds restore-table <实例ID> <备份ID|时间点> <TableMeta>" >&2
        echo "  TableMeta 为 JSON，例如只恢复库:" >&2
        echo '    [{"type":"db","name":"mydb","newname":"mydb_restored"}]' >&2
        echo "  恢复库及表（MySQL）:" >&2
        echo '    [{"type":"db","name":"mydb","newname":"mydb_restored","tables":[{"type":"table","name":"t1","newname":"t1_restored"}]}]' >&2
        echo "  时间点支持本地时间（如 yyyy-MM-dd HH:mm）。先使用 backup-list / recovery-time 确认。" >&2
        return 1
    fi

    local backup_id=""
    local restore_time=""
    if [[ "$backup_or_time" =~ ^[0-9]+$ ]]; then
        backup_id=$backup_or_time
    else
        restore_time=$backup_or_time
        if [[ "$restore_time" =~ [\ ] ]] || [[ "$restore_time" != *Z ]]; then
            local utc
            utc=$(_rds_local_to_utc "$restore_time")
            [ -n "$utc" ] && restore_time=$utc
        fi
    fi

    if [ -z "$table_meta" ]; then
        read -r -p "请输入 TableMeta JSON（恢复的库/表及新名称）: " table_meta
        if [ -z "$table_meta" ]; then
            echo "错误：TableMeta 不能为空。" >&2
            return 1
        fi
    fi

    if ! echo "$table_meta" | jq . >/dev/null 2>&1; then
        echo "错误：TableMeta 必须是合法 JSON。" >&2
        return 1
    fi

    local api_args=(
        --db-instance-id "$instance_id"
        --table-meta "$table_meta"
    )
    [ -n "$backup_id" ] && api_args+=(--backup-id "$backup_id")
    [ -n "$restore_time" ] && api_args+=(--restore-time "$restore_time")

    local result
    result=$(call_aliyun_api rds restore-table --biz-region-id "$region" "${api_args[@]}")
    local ret=$?
    if [ $ret -eq 0 ]; then
        echo "库表恢复任务已提交。"
        echo "$result" | jq '.'
        log_result "${profile:-}" "$region" "rds" "restore-table" "$result"
    else
        echo "错误：库表恢复失败。请确认实例已开启日志备份且备份集支持库表恢复（MetaStatus=OK）。" >&2
        echo "$result" >&2
        return 1
    fi
}

# 列出 IP 白名单（DescribeDBInstanceIPArrayList）
rds_ip_get() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择要查看白名单的 RDS 实例") || return 1

    echo "获取实例 $instance_id 的 IP 白名单："

    local result
    result=$(call_aliyun_api rds describe-db-instance-ip-array-list --db-instance-id "$instance_id" --biz-region-id "$region")
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：无法获取 IP 白名单信息。" >&2
        echo "$result" >&2
        return 1
    fi

    echo "白名单组名称      IP列表"
    echo "----------------  ----------------------------------------"
    echo "$result" | jq -r '.Items.DBInstanceIPArray[]? | select(. != null) | "\(.DBInstanceIPArrayName // "N/A")  \(.SecurityIPList // "N/A")"' |
        awk 'BEGIN {FS="  "; OFS="  "}
        {
            printf "%-16s  %s\n", $1, $2
        }'

    log_result "${profile:-}" "$region" "rds" "get-ip" "$result"
}

# 设置 IP 白名单（覆盖模式）
rds_ip_set() {
    local instance_id=$1
    local ips=$2
    local ip_array_name=$3

    if [ -z "$instance_id" ] || [ -z "$ips" ]; then
        echo "使用 fzf 交互式模式设置 IP 白名单（覆盖模式）"

        if [ -z "$instance_id" ]; then
            instance_id=$(_rds_resolve_instance_id "" "选择 RDS 实例") || return 1
        fi

        local current_whitelist
        current_whitelist=$(call_aliyun_api rds describe-db-instance-ip-array-list --db-instance-id "$instance_id" --biz-region-id "$region" 2>/dev/null)
        local ret=$?
        if [ $ret -eq 0 ] && [ -n "$current_whitelist" ]; then
            echo "当前实例的 IP 白名单："
            echo "$current_whitelist" | jq -r '.Items.DBInstanceIPArray[]? | select(. != null) | "\(.DBInstanceIPArrayName // "N/A")  \(.SecurityIPList // "N/A")"' |
                awk 'BEGIN {FS="  "; OFS="  "}
                {
                    printf "%-16s  %s\n", $1, $2
                }'
            echo ""
        fi

        if [ -z "$ip_array_name" ] && [ $ret -eq 0 ] && [ -n "$current_whitelist" ]; then
            local group_list
            group_list=$(echo "$current_whitelist" | jq -r '.Items.DBInstanceIPArray[]? | select(. != null) | "\(.DBInstanceIPArrayName // "Default")\t\(.SecurityIPList // "N/A")"' 2>/dev/null)
            if [ -n "$group_list" ]; then
                local choice
                if type select_with_fzf >/dev/null 2>&1; then
                    choice=$(select_with_fzf "选择要设置的 IP 组" "$group_list")
                else
                    echo "可用 IP 组：" >&2
                    echo "$group_list" | awk -F'\t' '{printf "%-20s  %s\n", $1, $2}' >&2
                    read -r -p "输入组名（留空=默认组）: " choice
                fi
                ip_array_name=$(echo "$choice" | awk '{print $1}')
            fi
        fi

        if [ -z "$ips" ]; then
            read -r -p "请输入新的 IP 列表（多个 IP 用逗号分隔，覆盖该组白名单）: " ips
            if [ -z "$ips" ]; then
                echo "错误：IP 列表不能为空。" >&2
                return 1
            fi
        fi
    fi

    if [ -z "$instance_id" ] || [ -z "$ips" ]; then
        echo "错误：实例 ID 和 IP 列表不能为空。" >&2
        echo "用法：rds set-ip <实例ID> <IP列表> [组名]" >&2
        return 1
    fi

    echo "正在设置实例 $instance_id 的 IP 白名单（覆盖模式）："
    echo "IP列表: $ips"
    if [ -n "$ip_array_name" ]; then
        echo "IP白名单组: $ip_array_name"
    fi

    local api_args=(
        --db-instance-id "$instance_id"
        --security-ips "$ips"
        --modify-mode "Cover"
    )
    if [ -n "$ip_array_name" ]; then
        api_args+=(--db-instance-ip-array-name "$ip_array_name")
    fi

    local result
    result=$(call_aliyun_api rds modify-security-ips --biz-region-id "$region" "${api_args[@]}")
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：设置 IP 白名单失败。" >&2
        echo "$result" >&2
        return 1
    fi

    echo "IP 白名单设置成功。"
    echo "$result" | jq '.'
    log_result "${profile:-}" "$region" "rds" "set-ip" "$result"
}

# 追加 IP 到白名单
rds_ip_add() {
    local instance_id=$1
    local ips=$2

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择 RDS 实例") || return 1

    if [ -z "$ips" ]; then
        read -r -p "请输入要追加的 IP 列表（多个 IP 用逗号分隔）: " ips
        if [ -z "$ips" ]; then
            echo "错误：IP 列表不能为空。" >&2
            return 1
        fi
    fi

    echo "正在追加 IP 到实例 $instance_id 的白名单："
    echo "IP列表: $ips"

    local result
    result=$(call_aliyun_api rds modify-security-ips \
        --biz-region-id "$region" \
        --db-instance-id "$instance_id" \
        --security-ips "$ips" \
        --modify-mode "Append")
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：追加 IP 白名单失败。" >&2
        echo "$result" >&2
        return 1
    fi

    echo "IP 白名单追加成功。"
    echo "$result" | jq '.'
    log_result "${profile:-}" "$region" "rds" "add-ip" "$result"
}

# 从白名单删除指定 IP
rds_ip_del() {
    local instance_id=$1
    local ips=$2

    instance_id=$(_rds_resolve_instance_id "$instance_id" "选择 RDS 实例") || return 1

    if [ -z "$ips" ]; then
        read -r -p "请输入要删除的 IP 列表（多个 IP 用逗号分隔）: " ips
        if [ -z "$ips" ]; then
            echo "错误：IP 列表不能为空。" >&2
            return 1
        fi
    fi

    confirm_action "即将从实例 $instance_id 的白名单删除：$ips" || return 1

    echo "正在从实例 $instance_id 的白名单删除：$ips"

    local result
    result=$(call_aliyun_api rds modify-security-ips \
        --biz-region-id "$region" \
        --db-instance-id "$instance_id" \
        --security-ips "$ips" \
        --modify-mode "Delete")
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：删除 IP 白名单失败。" >&2
        echo "$result" >&2
        return 1
    fi

    echo "IP 白名单删除成功。"
    echo "$result" | jq '.'
    log_result "${profile:-}" "$region" "rds" "del-ip" "$result"
}

# 清空 IP 白名单
rds_ip_clear() {
    local instance_id
    instance_id=$(_rds_resolve_instance_id "$1" "选择要清空白名单的 RDS 实例") || return 1
    shift
    local ip_array_name=$1

    if [ -z "$ip_array_name" ]; then
        local groups_json
        groups_json=$(call_aliyun_api rds describe-db-instance-ip-array-list --db-instance-id "$instance_id" --biz-region-id "$region" 2>/dev/null)
        local ret=$?
        if [ $ret -eq 0 ] && [ -n "$groups_json" ]; then
            local group_list
            group_list=$(echo "$groups_json" | jq -r '.Items.DBInstanceIPArray[]? | select(. != null) | "\(.DBInstanceIPArrayName // "Default")\t\(.SecurityIPList // "N/A")"' 2>/dev/null)
            if [ -n "$group_list" ]; then
                group_list="ALL	清除所有组"$'\n'"$group_list"
                local choice
                if type select_with_fzf >/dev/null 2>&1; then
                    choice=$(select_with_fzf "选择要清空的 IP 组" "$group_list")
                else
                    echo "可用 IP 组：" >&2
                    echo "$group_list" | awk -F'\t' '{printf "%-20s  %s\n", $1, $2}' >&2
                    read -r -p "输入组名（ALL=全部）: " choice
                fi
                if [ -z "$choice" ]; then
                    echo "错误：未选择 IP 组。" >&2
                    return 1
                fi
                ip_array_name=$(echo "$choice" | awk '{print $1}')
                [ "$ip_array_name" = "ALL" ] && ip_array_name=""
            fi
        fi
    fi

    confirm_action "您即将清空实例 $instance_id 的 IP 白名单${ip_array_name:+（组：$ip_array_name）}${ip_array_name:-（所有组）}" || return 1

    echo "正在清空实例 $instance_id 的 IP 白名单："

    local api_args=(
        --db-instance-id "$instance_id"
        --security-ips "127.0.0.1"
        --modify-mode "Cover"
    )
    [ -n "$ip_array_name" ] && api_args+=(--db-instance-ip-array-name "$ip_array_name")

    local result
    result=$(call_aliyun_api rds modify-security-ips --biz-region-id "$region" "${api_args[@]}")
    local ret=$?
    if [ $ret -ne 0 ]; then
        echo "错误：清空 IP 白名单失败。" >&2
        echo "$result" >&2
        return 1
    fi

    echo "IP 白名单已清空（保留 127.0.0.1 以维持基本访问）。"
    echo "$result" | jq '.'
    log_result "${profile:-}" "$region" "rds" "clear-ip" "$result"
}
