#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0

## 构建方式分派测试（_build_dispatch）
## 契约：构建环节只看仓库里有没有 Dockerfile*，不关心它是研发提交的还是 overlay 生成的。
## 「是否研发接管」由 repo_overlay_files 在生成模板前判定，只影响覆盖/提示，不影响构建方式。
## 背景：两者曾混在一起判断，导致无自带 Dockerfile 的项目掉进系统构建、不推镜像，部署拉不到 tag。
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

    detect_repo_language() { echo "java:1.8:docker"; }
    check_docker_available() { return 0; }
    build_image() { printf 'BUILD_IMAGE_CALLED\n' >&2; return 0; }
    build_java() { printf 'SYSTEM_BUILD_CALLED\n' >&2; return 0; }
}

@test "Dockerfile present builds an image" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile"

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"BUILD_IMAGE_CALLED"* ]]
    [[ "${output}" == *"attempting Docker build"* ]]
}

@test "Dockerfile.base counts as a Dockerfile for dispatch" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile.base"

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"BUILD_IMAGE_CALLED"* ]]
}

@test "no Dockerfile at all falls back to the system build" {
    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"SYSTEM_BUILD_CALLED"* ]]
    [[ "${output}" == *"Using system command build for java"* ]]
    [[ "${output}" != *"BUILD_IMAGE_CALLED"* ]]
}

@test "PROJECT_PREFER_DOCKER=false forces the system build" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile"
    export PROJECT_PREFER_DOCKER=false

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"SYSTEM_BUILD_CALLED"* ]]
    [[ "${output}" != *"BUILD_IMAGE_CALLED"* ]]
}

@test "PROJECT_BUILD_METHOD=docker builds an image even without a Dockerfile" {
    export PROJECT_BUILD_METHOD=docker

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"BUILD_IMAGE_CALLED"* ]]
    [[ "${output}" == *"Using configured build method: docker"* ]]
}

@test "PROJECT_BUILD_METHOD=system skips Docker even with a Dockerfile" {
    printf 'FROM scratch\n' >"${G_REPO_DIR}/Dockerfile"
    export PROJECT_BUILD_METHOD=system

    run _build_dispatch

    [ "${status}" -eq 0 ]
    [[ "${output}" == *"SYSTEM_BUILD_CALLED"* ]]
    [[ "${output}" != *"BUILD_IMAGE_CALLED"* ]]
}
