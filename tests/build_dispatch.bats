#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0

## 构建方式分派回归测试（_build_dispatch）
## 三个概念必须分清：
##   业务 Dockerfile（Dockerfile）→ 决定是否走镜像构建；Dockerfile.base 是基础镜像、Dockerfile.tests 是
##     测试镜像，都不能当业务镜像构建入口；
##   研发接管（git 跟踪 Dockerfile 或 Dockerfile.base）→ 只决定打一行提示还是完整接管清单；
##   只提交 Dockerfile.base 而无 Dockerfile → overlay 不再生成模板，必须报错，不能悄悄退回系统构建。
## 背景：上述判断曾共用一个变量，导致无自带 Dockerfile 的项目掉进系统构建、不推镜像，部署拉不到 tag。
setup() {
    source "${BATS_TEST_DIRNAME}/helper.bash"
    source "${REPO_ROOT}/lib/common.sh"
    source "${REPO_ROOT}/lib/repo.sh"
    source "${REPO_ROOT}/lib/build.sh"

    _msg() { printf '%s|%s\n' "$1" "$2" >&2; }

    G_REPO_DIR="${BATS_TEST_TMPDIR}/repo"
    G_REPO_NAME="j2159"
    G_REPO_BRANCH="main"
    G_DRY_RUN=false
    G_DEBUG_ON=false
    unset PROJECT_BUILD_METHOD PROJECT_PREFER_DOCKER

    mkdir -p "${G_REPO_DIR}"
    git -C "${G_REPO_DIR}" init -q .
    git -C "${G_REPO_DIR}" config user.email t@example.com
    git -C "${G_REPO_DIR}" config user.name t

    detect_repo_language() { echo "java:1.8:docker"; }
    check_docker_available() { return 0; }
    build_image() { printf 'BUILD_IMAGE_CALLED\n' >&2; return 0; }
    build_java() { printf 'SYSTEM_BUILD_CALLED\n' >&2; return 0; }
}

commit_file() {
    git -C "${G_REPO_DIR}" add "$1"
    git -C "${G_REPO_DIR}" commit -qm "add $1"
}

@test "generated Dockerfile (untracked) still builds an image and shows the takeover checklist" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile" # 工具 overlay 生成，未被 git 跟踪

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"BUILD_IMAGE_CALLED"* ]]
    [[ "${output}" == *"attempting Docker build"* ]]
    [[ "${output}" == *"研发可提交以下文件接管自动环节"* ]]
    [[ "${output}" != *"仓库已有 Dockerfile"* ]]
}

@test "tracked Dockerfile builds an image and prints the short hint only" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile"
    commit_file Dockerfile

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"BUILD_IMAGE_CALLED"* ]]
    [[ "${output}" == *"仓库已有 Dockerfile"* ]]
    [[ "${output}" != *"研发可提交以下文件接管自动环节"* ]]
}

@test "no Dockerfile falls back to the system build" {
    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"SYSTEM_BUILD_CALLED"* ]]
    [[ "${output}" == *"Using system command build for java"* ]]
    [[ "${output}" != *"BUILD_IMAGE_CALLED"* ]]
}

@test "Dockerfile.base only is an error, never a silent system build" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile.base"
    commit_file Dockerfile.base

    run _build_dispatch

    [ "${status}" -eq 1 ]
    [[ "${output}" == *"只提交了 Dockerfile.base"* ]]
    [[ "${output}" != *"BUILD_IMAGE_CALLED"* ]]
    [[ "${output}" != *"SYSTEM_BUILD_CALLED"* ]]
}

@test "Dockerfile.base plus Dockerfile counts as takeover and builds the image" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile.base"
    printf 'ARG BASE_IMAGE\nFROM scratch\n' >"${G_REPO_DIR}/Dockerfile"
    commit_file Dockerfile.base
    commit_file Dockerfile

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"BUILD_IMAGE_CALLED"* ]]
    [[ "${output}" == *"仓库已有 Dockerfile"* ]]
}

@test "PROJECT_PREFER_DOCKER=false forces the system build even with a Dockerfile" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile"
    commit_file Dockerfile
    export PROJECT_PREFER_DOCKER=false

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"SYSTEM_BUILD_CALLED"* ]]
    [[ "${output}" != *"BUILD_IMAGE_CALLED"* ]]
}

@test "PROJECT_BUILD_METHOD=docker builds an image even without a repo Dockerfile" {
    export PROJECT_BUILD_METHOD=docker

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"BUILD_IMAGE_CALLED"* ]]
    [[ "${output}" == *"Using configured build method: docker"* ]]
}

@test "PROJECT_BUILD_METHOD=system still allows a base-only repo" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile.base"
    commit_file Dockerfile.base
    export PROJECT_BUILD_METHOD=system

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"SYSTEM_BUILD_CALLED"* ]]
}
