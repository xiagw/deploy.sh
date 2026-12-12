#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0
load_helper="${BATS_TEST_DIRNAME}/helper.bash"

## `_aliyun_domain_list`：阿里云域名列表分页取全 + 插件自愈
## 背景：阿里云 CLI 3.5+ 拦截父 CLI 直调域名 OpenAPI（Domain.Cli.UseAliyunDomain），
## 只能走 `aliyun domain list` 插件子命令，每页上限 100；
## 插件缺失或版本过旧时自动 `aliyun plugin install` 并重试一次
setup() {
    source "$load_helper"
    source "${REPO_ROOT}/lib/common.sh"
    source "${REPO_ROOT}/lib/system.sh"
    _msg() { printf '%s\n' "$*" >&2; }

    ALIYUN_CALLS="${BATS_TEST_TMPDIR}/aliyun.calls"
    : >"${ALIYUN_CALLS}"
    PLUGIN_OK="${BATS_TEST_TMPDIR}/plugin.ok"
}

@test "collects every page until total is reached" {
    aliyun() {
        printf '%s\n' "$*" >>"${ALIYUN_CALLS}"
        case "$*" in
        *"plugin install"*) return 0 ;;
        *"--page 1"*) jq -nc '{domains: [range(100) | {domain: ("d" + (. | tostring) + ".com")}], total: 101}' ;;
        *"--page 2"*) printf '{"domains":[{"domain":"last.com"}],"total":101}' ;;
        *) printf '{"domains":[],"total":101}' ;;
        esac
    }
    run _aliyun_domain_list deploy_test
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 101 ]
    [[ "$output" == *"last.com"* ]]
    run ! grep -q "plugin install" "${ALIYUN_CALLS}"
}

@test "stops after the first page when total fits" {
    aliyun() {
        printf '%s\n' "$*" >>"${ALIYUN_CALLS}"
        printf '{"domains":[{"domain":"only.com"}],"total":1}'
    }
    run _aliyun_domain_list deploy_test
    [ "$status" -eq 0 ]
    [ "${lines[0]}" = "only.com" ]
    [ "$(grep -c "domain list" "${ALIYUN_CALLS}")" -eq 1 ]
}

@test "installs the plugin and retries when the first attempt fails" {
    aliyun() {
        printf '%s\n' "$*" >>"${ALIYUN_CALLS}"
        case "$*" in
        *"plugin install"*) : >"${PLUGIN_OK}" && return 0 ;;
        *"domain list"*)
            [ -f "${PLUGIN_OK}" ] || return 1
            printf '{"domains":[{"domain":"after.com"}],"total":1}'
            ;;
        esac
        return 0
    }
    run _aliyun_domain_list deploy_test
    [ "$status" -eq 0 ]
    [[ "$output" == *"after.com"* ]]
    [ "$(grep -c "plugin install" "${ALIYUN_CALLS}")" -eq 1 ]
    [[ "$output" != *"still failing"* ]]
}

@test "reports failure when the retry after plugin install also fails" {
    aliyun() {
        printf '%s\n' "$*" >>"${ALIYUN_CALLS}"
        case "$*" in
        *"plugin install"*) return 0 ;;
        esac
        return 1
    }
    run _aliyun_domain_list deploy_test
    [ "$status" -eq 1 ]
    [[ "$output" == *"still failing"* ]]
    [ "$(grep -c "plugin install" "${ALIYUN_CALLS}")" -eq 1 ]
}

@test "tolerates a malformed total without looping forever" {
    aliyun() {
        printf '%s\n' "$*" >>"${ALIYUN_CALLS}"
        printf '{"domains":[{"domain":"x.com"}],"total":"oops"}'
    }
    run _aliyun_domain_list deploy_test
    [ "$status" -eq 0 ]
    [ "$(grep -c "domain list" "${ALIYUN_CALLS}")" -eq 1 ]
}
