#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0

## 构建方式分派回归测试（_build_dispatch）
## 关键约束：是否走 Docker 构建 与 是否打印接管清单 是两件事——
##   仓库里存在业务 Dockerfile（含工具 overlay 生成的）→ 必须走 Docker 构建并推送镜像；
##   只有研发提交并 git 跟踪的 Dockerfile 才认为"已接管"，此时才省略接管清单。
## 背景：两者曾共用同一个变量，导致没有自带 Dockerfile 的项目掉进系统构建、不推镜像，部署拉不到 tag。
setup() {
    source "${BATS_TEST_DIRNAME}/helper.bash"
    source "${REPO_ROOT}/lib/common.sh"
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

@test "Dockerfile.base alone does not count as a business Dockerfile" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile.base"
    commit_file Dockerfile.base

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"SYSTEM_BUILD_CALLED"* ]]
    [[ "${output}" == *"研发可提交以下文件接管自动环节"* ]]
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
