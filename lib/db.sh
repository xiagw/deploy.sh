#!/usr/bin/env bash
# -*- coding: utf-8 -*-
# 运行时状态库（SQLite）：镜像台账、构建指纹、部署与阶段事件
# Author: xiagw <fxiaxiaoyu@gmail.com>
# License: GNU/GPL
#
# 单文件 ${G_DB}（默认 data/db/deploy.db），WAL + 5s busy timeout：
# 多个 job 并发写由 SQLite 事务串行化，不再需要外部文件锁，也没有"读全文件→mv"的丢更新问题。
# 与 data/cache 的区别：cache 可以整体清空（删了只是变慢）；这里放的是台账与审计，删了会丢历史。

_db_escape() {
    # SQL 字面量转义（单引号翻倍）。值都由本工具生成，转义只是兜底
    local v="${1:-}"
    printf '%s' "${v//\'/\'\'}"
}

_tag_epoch() {
    # 从 tag 取推送时间（秒）：t<ms> / <sha>-<ms> / 纯毫秒都取末尾数字段
    # 解析不出或早于 2000-01-01 时返回当前时间：宁可当"刚推的"，不误删
    local tag="${1:-}" digits=""
    if [[ "${tag}" =~ ([0-9]{10,})$ ]]; then
        digits="${BASH_REMATCH[1]}"
        [[ "${#digits}" -ge 13 ]] && digits=$((digits / 1000))
        if [[ "${digits}" -ge 946684800 ]]; then
            printf '%s' "${digits}"
            return 0
        fi
    fi
    date +%s
}

_db_migrate_image_index() {
    # 一次性导入旧的文本镜像索引（行格式 <flag> <owner> <branch> <ref>），导入后改名 .bak
    # owner=migrated 的行是上一次格式转换的残渣，任何项目都不认领，直接跳过
    local legacy="${G_DATA}/cache/image-refs.index"
    [[ -f "${legacy}" ]] || return 0
    local flag owner branch ref image tag epoch state rc=0
    {
        printf 'BEGIN;\n'
        while read -r flag owner branch ref; do
            [[ -n "${flag}" && -n "${ref}" ]] || continue
            [[ "${owner}" == "migrated" ]] && continue
            [[ "${flag}" =~ ^[0-9]+$ ]] || continue
            image="${ref%:*}"
            image="${image##*/}"
            tag="${ref##*:}"
            epoch="$(_tag_epoch "${tag}")"
            state="failed"
            [[ "${flag}" -gt 0 ]] && state="deployed"
            printf "INSERT OR IGNORE INTO image_ref(owner,branch,image,tag,ref,state,pushed_at) VALUES('%s','%s','%s','%s','%s','%s',%s);\n" \
                "$(_db_escape "${owner}")" "$(_db_escape "${branch}")" \
                "$(_db_escape "${image}")" "$(_db_escape "${tag}")" \
                "$(_db_escape "${ref}")" "${state}" "${epoch}"
        done <"${legacy}"
        printf 'COMMIT;\n'
    } | sqlite3 -cmd ".timeout 5000" "${G_DB}" >/dev/null 2>&1 || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        mv -f "${legacy}" "${legacy}.bak"
        _msg note "Migrated legacy image index → ${G_DB} (backup: ${legacy}.bak)"
    else
        _msg warn "Legacy image index migration failed, kept ${legacy}"
    fi
}

_db_migrate_build_state() {
    # 一次性导入旧的构建状态文件（行格式 <key> <field> <value>），导入后改名 .bak
    local legacy="${G_DATA}/cache/build-state.index"
    [[ -f "${legacy}" ]] || return 0
    local key field value rc=0
    {
        printf 'BEGIN;\n'
        while read -r key field value; do
            [[ -n "${key}" && -n "${field}" ]] || continue
            printf "INSERT OR IGNORE INTO build_state(key,field,value,updated_at) VALUES('%s','%s','%s',strftime('%%s','now'));\n" \
                "$(_db_escape "${key}")" "$(_db_escape "${field}")" "$(_db_escape "${value}")"
        done <"${legacy}"
        printf 'COMMIT;\n'
    } | sqlite3 -cmd ".timeout 5000" "${G_DB}" >/dev/null 2>&1 || rc=$?
    if [[ "${rc}" -eq 0 ]]; then
        mv -f "${legacy}" "${legacy}.bak"
        _msg note "Migrated legacy build state → ${G_DB} (backup: ${legacy}.bak)"
    else
        _msg warn "Legacy build state migration failed, kept ${legacy}"
    fi
}

_db_prune() {
    # 事件表回收：90 天外的旧事件直接删；stage_event 写入频繁，额外按条数封顶（保最近 2 万条）
    _db_run "DELETE FROM image_event  WHERE at < strftime('%s','now') - 7776000;" || true
    _db_run "DELETE FROM deploy_event WHERE at < strftime('%s','now') - 7776000;" || true
    _db_run "DELETE FROM stage_event  WHERE at < strftime('%s','now') - 7776000;" || true
    _db_run "DELETE FROM stage_event  WHERE id <= (SELECT IFNULL(max(id), 0) - 20000 FROM stage_event);" || true
}

_db_init() {
    # 建库建表（幂等，每进程只做一次）。表语义：
    #   image_ref    —— 每个 push 过的镜像一行，id 自增即推送序，state ∈ building/deployed/failed
    #   image_event  —— 镜像生命周期与清理动作的审计流水
    #   build_state  —— 构建指纹与提示标记（key=<repo>-<branch>, field=base_md5/yarn_md5/explained...）
    #   deploy_event —— 每次部署的结果、耗时、方式
    #   stage_event  —— 每个阶段的耗时（用来回答"这个项目慢在哪一段"）
    [[ "${G_DB_READY:-}" == "1" ]] && return 0
    if [[ -z "${G_DB:-}" ]]; then
        _msg warn "G_DB not set; state database disabled"
        return 1
    fi
    if ! command -v sqlite3 >/dev/null 2>&1; then
        _msg warn "sqlite3 not found; state database disabled"
        return 1
    fi
    mkdir -p "$(dirname "${G_DB}")"
    sqlite3 -cmd ".timeout 5000" "${G_DB}" <<'SQL' >/dev/null || return 1
PRAGMA journal_mode=WAL;
CREATE TABLE IF NOT EXISTS image_ref (
    id          INTEGER PRIMARY KEY,
    owner       TEXT NOT NULL,
    branch      TEXT NOT NULL,
    image       TEXT NOT NULL,
    tag         TEXT NOT NULL,
    ref         TEXT NOT NULL UNIQUE,
    state       TEXT NOT NULL,
    pushed_at   INTEGER NOT NULL,
    finished_at INTEGER
);
CREATE INDEX IF NOT EXISTS idx_image_ref_group ON image_ref(owner, branch, state, id);
CREATE TABLE IF NOT EXISTS image_event (
    id     INTEGER PRIMARY KEY,
    at     INTEGER NOT NULL,
    action TEXT NOT NULL,
    ref    TEXT,
    note   TEXT
);
CREATE TABLE IF NOT EXISTS build_state (
    key        TEXT NOT NULL,
    field      TEXT NOT NULL,
    value      TEXT,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (key, field)
);
CREATE TABLE IF NOT EXISTS deploy_event (
    id         INTEGER PRIMARY KEY,
    at         INTEGER NOT NULL,
    owner      TEXT NOT NULL,
    branch     TEXT NOT NULL,
    ref        TEXT,
    method     TEXT,
    result     INTEGER NOT NULL,
    duration_s INTEGER,
    note       TEXT
);
CREATE INDEX IF NOT EXISTS idx_deploy_event_owner ON deploy_event(owner, at);
CREATE TABLE IF NOT EXISTS stage_event (
    id         INTEGER PRIMARY KEY,
    at         INTEGER NOT NULL,
    owner      TEXT NOT NULL,
    branch     TEXT NOT NULL,
    stage      TEXT NOT NULL,
    rc         INTEGER NOT NULL,
    duration_s INTEGER
);
CREATE INDEX IF NOT EXISTS idx_stage_event_owner ON stage_event(owner, at);
SQL
    ## 表建好即置位：_db_prune/_db_run 会回头调 _db_init，先置位避免递归
    G_DB_READY=1
    _db_migrate_image_index
    _db_migrate_build_state
    _db_prune
}

_db_run() {
    # 执行写语句；失败返回非 0 由调用方决定是否 warn（台账是收尾动作，不能反过来把构建判失败）
    local sql="${1:?sql required}"
    _db_init >/dev/null 2>&1 || return 1
    sqlite3 -cmd ".timeout 5000" "${G_DB}" "${sql}" >/dev/null 2>&1
}

_db_query() {
    # 执行查询并输出结果行（失败静默，返回空）
    local sql="${1:?sql required}"
    _db_init >/dev/null 2>&1 || return 0
    sqlite3 -cmd ".timeout 5000" "${G_DB}" "${sql}" 2>/dev/null
}

_db_stage_event() {
    # 阶段耗时流水：stage=阶段名、rc=结果码、duration_s=本阶段耗时（秒）
    local stage="${1:?stage required}" rc="${2:-0}" duration_s="${3:-0}"
    [[ "${G_DRY_RUN:-false}" == true ]] && return 0
    _db_run "INSERT INTO stage_event(at, owner, branch, stage, rc, duration_s) VALUES(strftime('%s','now'),'$(_db_escape "${G_REPO_GROUP_PATH:-unknown}")','$(_db_escape "${G_REPO_BRANCH:-unknown}")','$(_db_escape "${stage}")',${rc},${duration_s});" || true
}

_db_deploy_event() {
    # 部署流水：method=部署方式、result=0/非0、duration_s=部署阶段耗时
    local method="${1:-unknown}" result="${2:-0}" duration_s="${3:-0}" ref="${4:-}"
    [[ "${G_DRY_RUN:-false}" == true ]] && return 0
    _db_run "INSERT INTO deploy_event(at, owner, branch, ref, method, result, duration_s) VALUES(strftime('%s','now'),'$(_db_escape "${G_REPO_GROUP_PATH:-unknown}")','$(_db_escape "${G_REPO_BRANCH:-unknown}")','$(_db_escape "${ref}")','$(_db_escape "${method}")',${result},${duration_s});" || true
}
