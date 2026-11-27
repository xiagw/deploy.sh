#!/usr/bin/env bash
# shellcheck shell=bash
# shellcheck disable=SC1090,SC2034
bats_require_minimum_version 1.5.0
load_helper="${BATS_TEST_DIRNAME}/helper.bash"

## 镜像引用索引（image-refs.db，SQLite）测试
## image_ref: 每个 push 过的镜像一行，id 自增即推送序，state ∈ building / deployed / failed
## image_event: 清理与状态变更的审计流水
## 清理按 (owner,branch) 保留最近 ENV_IMAGE_KEEP_MAX 个 deployed 版本；
## state=building（正在跑的 run）永不作为候选 —— 并发发布时不会删掉别的 run 刚 push 的镜像
setup() {
    source "$load_helper"
    source "${REPO_ROOT}/lib/common.sh"
    source "${REPO_ROOT}/lib/db.sh"
    source "${REPO_ROOT}/lib/deployment.sh"
    ## _msg 依赖整个日志框架，此处用一个能捕获输出的 stub 便于断言
    _msg() { printf '%s\n' "$*" >&2; }

    G_DATA="${BATS_TEST_TMPDIR}/data"
    G_DB="${G_DATA}/db/deploy.db"
    unset G_DB_READY
    G_REPO_GROUP_PATH="my/proj"
    G_REPO_BRANCH="main"
    ENV_DOCKER_REGISTRY="registry.example.com/my"
    G_IMAGE_NAME="mm"
    G_IMAGE_TAG="t1000"
    ENV_IMAGE_KEEP_MAX=3
    G_DRY_RUN=false
    G_DEBUG_ON=false

    ## skopeo stub: 只记录调用，不触网；删除结果与"镜像是否仍在"可分别设定
    SKOPEO_LOG="${BATS_TEST_TMPDIR}/skopeo.log"
    : >"${SKOPEO_LOG}"
    SKOPEO_DELETE_RC=0
    REF_STILL_EXISTS=false
    skopeo() {
        printf '%s\n' "$*" >>"${SKOPEO_LOG}"
        case "$*" in
        delete*) return "${SKOPEO_DELETE_RC}" ;;
        esac
        return 0
    }
    _image_ref_exists() { [[ "${REF_STILL_EXISTS}" == true ]]; }

    ## kubectl stub：默认输出空列表 → _image_ref_in_use 判为"无法判断"(2)，回退索引规则
    ## 需要"集群在用"时设 KUBE_IMAGES
    KUBECTL_OPT=kubectl
    G_NAMESPACE=main
    KUBE_IMAGES=""
    kubectl() {
        case "$*" in
        *"get deploy,pods"*)
            [[ -n "${KUBE_IMAGES}" ]] && printf '%s\n' "${KUBE_IMAGES}"
            return 0
            ;;
        esac
        return 0
    }
}

## 便捷查询：db <sql>
db() { sqlite3 "${G_DB}" "$1"; }

## 便捷登记：seed <state> <ref> [pushed_at]
seed() {
    local state="${1}" ref="${2}" pushed="${3:-$(date +%s)}"
    _db_init
    local image="${ref%:*}" tag="${ref##*:}"
    image="${image##*/}"
    db "INSERT INTO image_ref(owner,branch,image,tag,ref,state,pushed_at) VALUES('my/proj','main','${image}','${tag}','${ref}','${state}',${pushed});" >/dev/null
}

@test "add registers a building row with push order" {
    _image_db_add "registry.example.com/my/mm:t1"
    [ "$(db "SELECT state||'|'||owner||'|'||branch||'|'||image||'|'||tag FROM image_ref WHERE ref='registry.example.com/my/mm:t1'")" = "building|my/proj|main|mm|t1" ]
}

@test "add is idempotent on the same ref" {
    _image_db_add "registry.example.com/my/mm:t1"
    _image_db_add "registry.example.com/my/mm:t1"
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 1 ]
}

@test "mark moves a row to deployed with a finish time" {
    _image_db_add "registry.example.com/my/mm:t1"
    _image_db_mark "registry.example.com/my/mm:t1" deployed
    [ "$(db "SELECT state||'|'||(finished_at IS NOT NULL) FROM image_ref WHERE ref='registry.example.com/my/mm:t1'")" = "deployed|1" ]
}

@test "mark failed is a terminal state" {
    _image_db_add "registry.example.com/my/mm:t1"
    _image_db_mark "registry.example.com/my/mm:t1" failed
    [ "$(db "SELECT state FROM image_ref WHERE ref='registry.example.com/my/mm:t1'")" = "failed" ]
}

@test "mark rejects unknown states" {
    _image_db_add "registry.example.com/my/mm:t1"
    run _image_db_mark "registry.example.com/my/mm:t1" building
    [ "$status" -ne 0 ]
}

@test "failed marking never invents a row for deploys without images" {
    _db_init
    _image_db_update "registry.example.com/my/mm:t9" failed
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 0 ]
}

@test "failed marking flips an existing building row to failed" {
    _image_db_add "registry.example.com/my/mm:t1"
    _image_db_update "registry.example.com/my/mm:t1" failed
    [ "$(db "SELECT state FROM image_ref WHERE ref='registry.example.com/my/mm:t1'")" = "failed" ]
}

@test "cleanup keeps the last N deployed rows and deletes the older one" {
    seed deployed registry.example.com/my/mm:t1
    seed deployed registry.example.com/my/mm:t2
    seed deployed registry.example.com/my/mm:t3
    seed deployed registry.example.com/my/mm:t4
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 3 ]
    [ "$(db "SELECT count(*) FROM image_ref WHERE ref='registry.example.com/my/mm:t1'")" -eq 0 ]
    grep -q "delete docker://registry.example.com/my/mm:t1" "${SKOPEO_LOG}"
}

@test "cleanup never touches a building row of a concurrently running job" {
    ## 2026-11-24 owen/dynamic-template：A 的清理删掉 B 刚 push、1 秒后才部署的镜像
    seed deployed registry.example.com/my/mm:t1
    seed deployed registry.example.com/my/mm:t2
    seed deployed registry.example.com/my/mm:t3
    seed deployed registry.example.com/my/mm:t4
    seed building registry.example.com/my/mm:t5
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ "$(db "SELECT state FROM image_ref WHERE ref='registry.example.com/my/mm:t5'")" = "building" ]
    run ! grep -q "t5" "${SKOPEO_LOG}"
}

@test "cleanup never deletes this run's ref" {
    seed deployed registry.example.com/my/mm:t1
    seed building registry.example.com/my/mm:t1000
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ "$(db "SELECT count(*) FROM image_ref WHERE ref='registry.example.com/my/mm:t1000'")" -eq 1 ]
}

@test "cleanup leaves other projects' rows alone" {
    _db_init
    db "INSERT INTO image_ref(owner,branch,image,tag,ref,state,pushed_at) VALUES('other/proj','main','o','t1','registry.example.com/o:t1','failed',strftime('%s','now'));"
    seed deployed registry.example.com/my/mm:t1
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ "$(db "SELECT count(*) FROM image_ref WHERE owner='other/proj'")" -eq 1 ]
    [ ! -s "${SKOPEO_LOG}" ]
}

@test "cleanup keeps an image the cluster still references" {
    ENV_IMAGE_KEEP_MAX=1
    KUBE_IMAGES="registry.example.com/my/mm:t1"
    seed deployed registry.example.com/my/mm:t1
    seed deployed registry.example.com/my/mm:t2
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ ! -s "${SKOPEO_LOG}" ]
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 2 ]
    [[ "$output" == *"在用保留 1"* ]]
}

@test "cleanup keeps the row when deletion fails and the image still exists" {
    ENV_IMAGE_KEEP_MAX=1
    SKOPEO_DELETE_RC=1
    REF_STILL_EXISTS=true
    seed deployed registry.example.com/my/mm:t1
    seed deployed registry.example.com/my/mm:t2
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [[ "$output" == *"keep for retry"* ]]
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 2 ]
}

@test "cleanup drops the row when the image is already gone" {
    ENV_IMAGE_KEEP_MAX=1
    SKOPEO_DELETE_RC=1
    REF_STILL_EXISTS=false
    seed deployed registry.example.com/my/mm:t1
    seed deployed registry.example.com/my/mm:t2
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 1 ]
    [ "$(db "SELECT ref FROM image_ref")" = "registry.example.com/my/mm:t2" ]
}

@test "windows are per branch: develop rows do not consume main's window" {
    seed deployed registry.example.com/my/mm:m1
    seed deployed registry.example.com/my/mm:m2
    seed deployed registry.example.com/my/mm:m3
    db "INSERT INTO image_ref(owner,branch,image,tag,ref,state,pushed_at) VALUES('my/proj','develop','mm','d1','registry.example.com/my/mm:d1','deployed',strftime('%s','now'));"
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ ! -s "${SKOPEO_LOG}" ]
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 4 ]
}

@test "a stale building row is reaped after the TTL and becomes deletable" {
    ENV_IMAGE_KEEP_MAX=1
    seed deployed registry.example.com/my/mm:t2
    seed building registry.example.com/my/mm:t1 "$(($(date +%s) - 10800))"
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ "$(db "SELECT count(*) FROM image_ref WHERE ref='registry.example.com/my/mm:t1'")" -eq 0 ]
    [ "$(db "SELECT count(*) FROM image_event WHERE action='stale'")" -ge 1 ]
}

@test "cleanup writes an audit trail to image_event" {
    ENV_IMAGE_KEEP_MAX=1
    seed deployed registry.example.com/my/mm:t1
    seed deployed registry.example.com/my/mm:t2
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ "$(db "SELECT count(*) FROM image_event WHERE action='deleted' AND ref='registry.example.com/my/mm:t1'")" -eq 1 ]
}

@test "legacy text index is migrated once and renamed to .bak" {
    legacy="${G_DATA}/cache/image-refs.index"
    mkdir -p "$(dirname "${legacy}")"
    cat >"${legacy}" <<EOF
1 my/proj main registry.example.com/my/mm:a1
0 my/proj main registry.example.com/my/mm:a2
1 migrated dynamic-template-main registry.example.com/my/ei:t1791474107870
EOF
    _db_init
    [ "$(db "SELECT count(*) FROM image_ref")" -eq 2 ]
    [ "$(db "SELECT state FROM image_ref WHERE ref='registry.example.com/my/mm:a1'")" = "deployed" ]
    [ "$(db "SELECT state FROM image_ref WHERE ref='registry.example.com/my/mm:a2'")" = "failed" ]
    [ -f "${legacy}.bak" ]
    [ ! -f "${legacy}" ]
}

@test "cleanup prints one summary line when it deletes something" {
    ENV_IMAGE_KEEP_MAX=1
    seed deployed registry.example.com/my/mm:t1
    seed deployed registry.example.com/my/mm:t2
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [[ "$output" == *"删除 1"* ]]
    [[ "$output" == *"keep=1"* ]]
}

@test "cleanup stays silent when there is nothing to do" {
    seed deployed registry.example.com/my/mm:t1
    run _clean_indexed_images
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}
