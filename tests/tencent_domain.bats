#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0
load_helper="${BATS_TEST_DIRNAME}/helper.bash"

## `_tencent_dnspod_domains`：腾讯云 DNSPod 域名列表分页取全
## 背景：证书续期原来调域名注册产品 domain DescribeDomainNameList，DNSPod 托管域名返回空
## （2026-12 oupire 账号 DomainSet=[]，实际 DNSPod 下有 2 个域名）；应查 dnspod DescribeDomainList
setup() {
    source "$load_helper"
    source "${REPO_ROOT}/lib/common.sh"
    source "${REPO_ROOT}/lib/system.sh"
    _msg() { printf '%s\n' "$*" >&2; }

    TCCLI_CALLS="${BATS_TEST_TMPDIR}/tccli.calls"
    : >"${TCCLI_CALLS}"
}

@test "lists every DNSPod domain across pages" {
    tccli() {
        printf '%s | sid=%s\n' "$*" "${TENCENTCLOUD_SECRET_ID:-}" >>"${TCCLI_CALLS}"
        case "$*" in
        *"--Offset 0"*) jq -nc '{DomainList: [range(100) | {Name: ("d" + (. | tostring) + ".com"), Status: "ENABLE", DNSStatus: ""}], DomainCountInfo: {DomainTotal: 101}}' ;;
        *"--Offset 100"*) printf '{"DomainList":[{"Name":"last.com","Status":"ENABLE","DNSStatus":""}],"DomainCountInfo":{"DomainTotal":101}}' ;;
        *) printf '{"DomainList":[],"DomainCountInfo":{"DomainTotal":101}}' ;;
        esac
    }
    run _tencent_dnspod_domains sid-1 skey-1
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | wc -l)" -eq 101 ]
    [[ "$output" == *"last.com"* ]]
    [ "$(wc -l <"${TCCLI_CALLS}")" -eq 2 ]
    grep -q "dnspod DescribeDomainList" "${TCCLI_CALLS}"
    grep -q "sid=sid-1" "${TCCLI_CALLS}"
}

@test "stops after the first page when total fits" {
    tccli() {
        printf '%s\n' "$*" >>"${TCCLI_CALLS}"
        printf '{"DomainList":[{"Name":"oupire.com"},{"Name":"woolshine.com"}],"DomainCountInfo":{"DomainTotal":2}}'
    }
    run _tencent_dnspod_domains sid skey
    [ "$status" -eq 0 ]
    [[ "$output" == *"woolshine.com"* ]]
    [[ "$output" != *"oupire.com"$'\n'* || "$output" == *"skip oupire.com"* ]]
    [ "$(wc -l <"${TCCLI_CALLS}")" -eq 1 ]
}

@test "skips paused or DNS-error domains and warns" {
    tccli() {
        printf '{"DomainList":[{"Name":"oupire.com","Status":"PAUSE","DNSStatus":"DNSERROR"},{"Name":"woolshine.com","Status":"ENABLE","DNSStatus":""}],"DomainCountInfo":{"DomainTotal":2}}'
    }
    run _tencent_dnspod_domains sid skey
    [ "$status" -eq 0 ]
    [ "$(printf '%s\n' "$output" | grep -cx 'woolshine.com')" -eq 1 ]
    [ "$(printf '%s\n' "$output" | grep -cx 'oupire.com')" -eq 0 ]
    [[ "$output" == *"skip oupire.com Status=PAUSE DNSStatus=DNSERROR"* ]]
}

@test "fails without credentials instead of calling tccli" {
    tccli() { printf '%s\n' "$*" >>"${TCCLI_CALLS}"; return 0; }
    run _tencent_dnspod_domains "" ""
    [ "$status" -eq 1 ]
    [ ! -s "${TCCLI_CALLS}" ]
    [[ "$output" == *"Missing Tencent SecretId/SecretKey"* ]]
}

@test "returns failure when tccli fails" {
    tccli() { return 1; }
    run _tencent_dnspod_domains sid skey
    [ "$status" -eq 1 ]
}
