#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0
load_helper="${BATS_TEST_DIRNAME}/helper.bash"

## 运行时状态库（data/db/deploy.db）测试：构建指纹、阶段耗时、部署流水
setup() {
    source "$load_helper"
    source "${REPO_ROOT}/lib/common.sh"
    source "${REPO_ROOT}/lib/db.sh"
    source "${REPO_ROOT}/lib/build.sh"
    source "${REPO_ROOT}/lib/deployment.sh"
    _msg() { printf '%s\n' "$*" >&2; }

    G_DATA="${BATS_TEST_TMPDIR}/data"
    G_DB="${G_DATA}/db/deploy.db"
    unset G_DB_READY
    G_REPO_GROUP_PATH="my/proj"
    G_REPO_BRANCH="main"
    ENV_DOCKER_REGISTRY="registry.example.com/my"
    G_IMAGE_NAME="mm"
    G_IMAGE_TAG="t1795745661914"
    G_DRY_RUN=false
    _stage_start_ms=0
}

db() { sqlite3 "${G_DB}" "$1"; }

@test "build_state round-trips a value and overwrites on set" {
    build_state_set "app-main" base_md5 abc123
    [ "$(build_state_get "app-main" base_md5)" = "abc123" ]
    build_state_set "app-main" base_md5 def456
    [ "$(build_state_get "app-main" base_md5)" = "def456" ]
    [ "$(db "SELECT count(*) FROM build_state")" -eq 1 ]
}

@test "build_state keeps different keys and fields apart" {
    build_state_set "app-main" base_md5 a1
    build_state_set "app-develop" base_md5 a2
    build_state_set "app-main" yarn_md5 a3
    [ "$(build_state_get "app-main" base_md5)" = "a1" ]
    [ "$(build_state_get "app-develop" base_md5)" = "a2" ]
    [ "$(build_state_get "app-main" yarn_md5)" = "a3" ]
}

@test "build_state returns empty for an unknown key" {
    [ -z "$(build_state_get "nope-main" base_md5)" ]
}

@test "legacy build-state file is migrated once and renamed to .bak" {
    legacy="${G_DATA}/cache/build-state.index"
    mkdir -p "$(dirname "${legacy}")"
    cat >"${legacy}" <<EOF
app-main base_md5 deadbeef
app-main explained 1
EOF
    _db_init
    [ "$(build_state_get "app-main" base_md5)" = "deadbeef" ]
    [ "$(build_state_get "app-main" explained)" = "1" ]
    [ -f "${legacy}.bak" ]
    [ ! -f "${legacy}" ]
}

@test "stage_done records stage duration into stage_event" {
    _stage_label="构建"
    _stage_start_stage_ms=$(( $(_now_ms) - 4200 ))
    stage_done 0 '构建完成' 'build completed'
    [ "$(db "SELECT stage||'|'||rc||'|'||(duration_s >= 4) FROM stage_event WHERE stage='构建'")" = "构建|0|1" ]
}

@test "stage_done records failed stages too" {
    _stage_label="部署"
    _stage_start_stage_ms=$(( $(_now_ms) - 1000 ))
    stage_done 1 '部署失败' 'deployment failed'
    [ "$(db "SELECT rc FROM stage_event WHERE stage='部署'")" -eq 1 ]
}

@test "stage_done skips recording during dry-run" {
    _db_init
    G_DRY_RUN=true
    _stage_label="构建"
    _stage_start_stage_ms=$(_now_ms)
    stage_done 0 '构建完成' 'build completed'
    [ "$(db "SELECT count(*) FROM stage_event")" -eq 0 ]
}

@test "deploy_event records method, result and duration" {
    _db_deploy_event deploy_k8s 1 37 "registry.example.com/my/mm:t1"
    [ "$(db "SELECT method||'|'||result||'|'||duration_s||'|'||ref FROM deploy_event")" = "deploy_k8s|1|37|registry.example.com/my/mm:t1" ]
}

@test "stage_deploy marks the image deployed after a successful k8s deploy" {
    declare -a RUN_DEPLOY=()
    detect_repo_language() { printf 'java:17:docker\n'; }
    detect_deployment_method() { printf 'deploy_k8s\n'; }
    deploy_to_kubernetes() { G_DEPLOY_RESULT=0; }
    _clean_indexed_images() { return 0; }
    _image_db_add "registry.example.com/my/mm:t1795745661914"
    stage_deploy
    [ "$(db "SELECT state FROM image_ref WHERE ref='registry.example.com/my/mm:t1795745661914'")" = "deployed" ]
}

@test "stage_deploy marks the image failed when the deploy fails" {
    declare -a RUN_DEPLOY=()
    detect_repo_language() { printf 'java:17:docker\n'; }
    detect_deployment_method() { printf 'deploy_k8s\n'; }
    deploy_to_kubernetes() { G_DEPLOY_RESULT=1; return 1; }
    _clean_indexed_images() { return 0; }
    _image_db_add "registry.example.com/my/mm:t1795745661914"
    stage_deploy
    [ "$(db "SELECT state FROM image_ref WHERE ref='registry.example.com/my/mm:t1795745661914'")" = "failed" ]
}

@test "stage_deploy does not record an image for source-only deploys" {
    declare -a RUN_DEPLOY=()
    detect_repo_language() { printf 'php:8.4:docker\n'; }
    detect_deployment_method() { printf 'deploy_rsync_ssh\n'; }
    deploy_via_rsync_ssh() { G_DEPLOY_RESULT=0; }
    _clean_indexed_images() { return 0; }
    stage_deploy
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 0 ]
}
