#!/usr/bin/env bash
# -*- coding: utf-8 -*-

# 配置管理（tccli profile 增删改查）
# tccli 把每个 profile 存成两个 JSON 文件：~/.tccli/<name>.credential（密钥）
# 与 ~/.tccli/<name>.configure（地域/输出等）。禁止手工拼写这两个文件，
# 一律通过 `tccli configure set/remove` 写入，否则 tccli 不认。

show_config_help() {
    echo "配置管理操作："
    echo "  list                                                     - 列出全部 profile"
    echo "  create <名称> <SecretId> <SecretKey> [地域]              - 新建 profile"
    echo "  update <名称> <SecretId> <SecretKey> [地域]              - 覆盖已有 profile"
    echo "  delete <名称>                                            - 删除 profile"
    echo
    echo "示例："
    echo "  $0 config list"
    echo "  $0 config create work AKIDxxxxxxxx yyyyyyyy ap-guangzhou"
    echo "  $0 config update work AKIDxxxxxxxx yyyyyyyy ap-beijing"
    echo "  $0 config delete work"
    echo
    echo "密钥获取：https://console.cloud.tencent.com/cam/capi（SecretKey 只显示一次）"
}

# 读取 profile 的地域，取不到时回退 ap-guangzhou
# 用法: read_config [profile]
read_config() {
    local target=${1:-default}
    local line
    line=$(tccli configure get region --profile "$target" 2>/dev/null)
    if [[ "$line" == *" = "* ]]; then
        echo "${line#* = }"
    else
        echo "ap-guangzhou"
    fi
}

# 列出 profile（secretId 只显示首尾，tccli 自身也会做掩码）
list_profiles() {
    local files=("${HOME}"/.tccli/*.credential)
    if [ ! -e "${files[0]}" ]; then
        echo "未找到任何 profile，请先执行：$0 config create <名称> <SecretId> <SecretKey> [地域]"
        return 1
    fi

    echo "腾讯云 profile 列表："
    echo "================================"
    printf "%-16s  %-14s  %s\n" "名称" "地域" "SecretId"
    local f name region secret_id
    for f in "${files[@]}"; do
        name=$(basename "$f" .credential)
        region=$(read_config "$name")
        secret_id=$(tccli configure get secretId --profile "$name" 2>/dev/null)
        secret_id=${secret_id#* = }
        printf "%-16s  %-14s  %s\n" "$name" "$region" "${secret_id:-"-"}"
    done
}

# 写入 profile（create 与 update 相同语义：全量覆盖 secretId/secretKey/region）
_save_profile() {
    local name=$1 secret_id=$2 secret_key=$3 region_id=${4:-ap-guangzhou}

    if ! tccli configure set --profile "$name" \
        secretId "$secret_id" secretKey "$secret_key" region "$region_id" >/dev/null; then
        echo "错误：写入 profile '$name' 失败。" >&2
        return 1
    fi
    echo "profile '$name' 已写入：地域 $region_id"
    echo "验证：$0 --profile $name cvm get"
}

create_profile() {
    local name=$1
    if [ -e "${HOME}/.tccli/${name}.credential" ]; then
        echo "错误：profile '$name' 已存在，请改用 update。" >&2
        return 1
    fi
    _save_profile "$@"
}

update_profile() {
    local name=$1
    if [ ! -e "${HOME}/.tccli/${name}.credential" ]; then
        echo "错误：profile '$name' 不存在，请改用 create。" >&2
        return 1
    fi
    _save_profile "$@"
}

delete_profile() {
    local name=$1
    if [ ! -e "${HOME}/.tccli/${name}.credential" ]; then
        echo "错误：profile '$name' 不存在。" >&2
        return 1
    fi
    if ! confirm_action "删除 profile '$name'（会同时删除其 credential 与 configure 文件）"; then
        return 1
    fi
    tccli configure remove --profile "$name" >/dev/null && echo "profile '$name' 已删除。"
}

handle_config_commands() {
    local operation=${1:-list}
    shift || true

    case "$operation" in
    list) list_profiles ;;
    create | update)
        if [ $# -lt 3 ]; then
            echo "错误：$operation 需要提供名称、SecretId、SecretKey。" >&2
            echo "用法：$0 config $operation <名称> <SecretId> <SecretKey> [地域]" >&2
            return 1
        fi
        "${operation}_profile" "$@"
        ;;
    delete)
        if [ $# -lt 1 ]; then
            echo "错误：delete 需要 profile 名称。" >&2
            echo "用法：$0 config delete <名称>" >&2
            return 1
        fi
        delete_profile "$1"
        ;;
    help | -h | --help) show_config_help ;;
    *)
        echo "错误：未知的 config 操作：$operation" >&2
        show_config_help
        return 1
        ;;
    esac
}
