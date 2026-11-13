#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0

## rollout 判定测试：终态 pod 检查只覆盖当前 ReplicaSet
## 回归背景：2026-11-13 owen/wmdz-api 2 副本发布正常，但旧 RS 残留 9 小时的 Error pod
## 命中 instance 标签选择器，73s 就被判失败（离 180s 超时还早）。
setup() {
    source "${BATS_TEST_DIRNAME}/helper.bash"
    source "${REPO_ROOT}/lib/common.sh"
    source "${REPO_ROOT}/lib/deployment.sh"

    _msg() { printf '%s|%s\n' "$1" "$2" >&2; }
    ## 真实诊断函数会拉日志，判定逻辑测试里只关注选择器与结论
    _rollout_diagnostics() { printf 'DIAG\n' >&2; }

    G_NAMESPACE=main
    KT_LOG="${BATS_TEST_TMPDIR}/kubectl.log"
    KT_CALLS="${BATS_TEST_TMPDIR}/calls"
    : >"${KT_LOG}"
    echo 0 >"${KT_CALLS}"

    RS_NAME="replicaset.apps/wmdz-api-7c7f67fd9d"
    PODS_OUT=""
    ROLLOUT_FAILS=0

    kubectl() {
        printf '%s\n' "$*" >>"${KT_LOG}"
        case "$*" in
        *"rollout status"*)
            local n
            n=$(($(cat "${KT_CALLS}") + 1))
            echo "${n}" >"${KT_CALLS}"
            [ "${n}" -le "${ROLLOUT_FAILS}" ] && return 1
            return 0
            ;;
        *"get rs"*)
            [ -n "${RS_NAME}" ] && printf '%s\n' "${RS_NAME}"
            ;;
        *"get pods -l"*)
            [ -n "${PODS_OUT}" ] && printf '%s\n' "${PODS_OUT}"
            ;;
        esac
        return 0
    }
    KUBECTL_OPT=kubectl
}

@test "terminal pod check is scoped to the current ReplicaSet" {
    ROLLOUT_FAILS=1

    run _wait_kubernetes_rollout wmdz-api 30 1

    [ "${status}" -eq 0 ]
    grep -qF 'get pods -l app.kubernetes.io/instance=wmdz-api,pod-template-hash=7c7f67fd9d --no-headers' "${KT_LOG}"
}

@test "picks the newest ReplicaSet when several are listed" {
    ROLLOUT_FAILS=1
    RS_NAME="replicaset.apps/wmdz-api-84745648b6
replicaset.apps/wmdz-api-7c7f67fd9d"

    run _wait_kubernetes_rollout wmdz-api 30 1

    [ "${status}" -eq 0 ]
    grep -qF 'pod-template-hash=7c7f67fd9d' "${KT_LOG}"
    ! grep -qF 'pod-template-hash=84745648b6' "${KT_LOG}"
}

@test "a terminal pod of the current ReplicaSet still fails fast" {
    ROLLOUT_FAILS=99
    PODS_OUT="wmdz-api-7c7f67fd9d-abcde   0/1   Error   0   5s"

    run _wait_kubernetes_rollout wmdz-api 30 1

    [ "${status}" -eq 1 ]
    [[ "${output}" == *"pod in terminal state"* ]]
}

@test "falls back to the instance label when no ReplicaSet is found" {
    ROLLOUT_FAILS=1
    RS_NAME=""

    run _wait_kubernetes_rollout wmdz-api 30 1

    [ "${status}" -eq 0 ]
    grep -qF 'get pods -l app.kubernetes.io/instance=wmdz-api --no-headers' "${KT_LOG}"
}

@test "rollout timeout still fails with diagnostics" {
    ROLLOUT_FAILS=99

    run _wait_kubernetes_rollout wmdz-api 1 1

    [ "${status}" -eq 1 ]
    [[ "${output}" == *"DIAG"* ]]
}
