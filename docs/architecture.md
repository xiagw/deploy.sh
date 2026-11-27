# deploy.sh 架构说明（deploy.sh + lib/）

> 本文件从**功能 / 流程 / 逻辑 / 提示**四个维度梳理 deploy.sh 与其 lib/ 模块。
> 配套文档见文末「关联文档」。

---

## 1. 总览

deploy.sh 是一个 CI/CD 工具，既可手动运行，也可被 GitLab/Gitea/GitHub Actions/Jenkins 等平台调用。

核心设计：

- **单入口编排**：`deploy.sh` 是唯一主脚本，负责初始化、参数解析、阶段调度。
- **模块化功能库**：`lib/*.sh` 按关注点拆分为 11 个模块，由主脚本在运行时 `source`。
- **双配置源**：环境变量存于 `data/deploy.env`（`ENV_*` 前缀）；项目级配置存于 `data/conf/<namespace>/<project>.json`（JSON）。
- **两种运行模式**：`auto`（无参数，全流程）与 `spec`（带参数，只跑指定任务）。
- **同一仓库、多目标**：单次运行只执行一种部署方法；多目标走 GitLab 多 job。

### 目录布局

```
deploy.sh/
├── deploy.sh            # 主脚本（编排 + 参数解析 + 阶段调度）
├── lib/                 # 功能模块（被主脚本 source）
│   ├── common.sh        # 基础设施：日志/消息/i18n/时间/dry-run/环境检查/工具安装
│   ├── config.sh        # 配置管理：项目配置、deploy.env、dotfile 链接
│   ├── system.sh        # 系统维护：磁盘清理、GeoIP、证书续签、工具安装、环境探测
│   ├── repo.sh          # 仓库操作：文件覆盖、语言探测、git/svn
│   ├── test.sh          # 测试：单元/功能测试脚本执行
│   ├── analysis.sh      # 代码分析：SonarQube、PMD、ZAP、Gitleaks、Checkstyle 等
│   ├── style.sh         # 代码风格：各语言 linter
│   ├── build.sh         # 构建：buildx bake、各语言系统构建、docker login、buildpack
│   ├── deployment.sh    # 部署：k8s/rsync/ftp/sftp/oss/docker-compose/阿里云函数
│   ├── kubernetes.sh    # K8s：kubeconfig、helm chart、PV/PVC、基础镜像构建
│   ├── notify.sh        # 通知：企业微信/Telegram/Element/Email/Zoom/飞书
│   └── element.py       # Element 消息发送脚本
├── conf/                # 模板与静态配置
│   ├── templates/       # deploy.env / project-config.json / aliyun.functions.json 等模板
│   ├── Dockerfile.single# 单阶段运行时型 Dockerfile（python/mysql/redis）
│   ├── Dockerfile.multi # 多阶段编译型 Dockerfile（java/go/php/nginx）
│   ├── root/            # 覆盖用的 root 目录结构
│   └── rsync.exclude    # 默认 rsync 排除规则
├── data/                # 运行时数据（git 忽略？）
│   ├── deploy.env       # 环境变量配置（由 conf/templates/deploy.env 复制而来）
│   ├── conf/            # 项目专用配置 data/conf/<ns>/<project>.json
│   ├── overlay/          # 覆盖仓库的文件（按 仓库名/命名空间 分层）
│   ├── helm/            # 各项目生成的 helm charts
│   ├── bin/             # 下载的可执行文件（sendEmail 等）
│   ├── logs/            # 本地构建日志 + bin/ 脚本日志（deploy.sh 启动时 mkdir 保证存在；CI 下构建日志在 ci-artifacts/logs/）
│   └── cache/           # md5 缓存、已部署镜像记录、buildx 登录锁
├── builds/              # git clone / svn checkout 的工作目录
├── bin/                 # 运维辅助脚本（backup/gitlab/gitea/mysql/openwrt 等）
├── docs/                # 设计文档（见文末）
├── ansible/ cloud/      # 集群/云编排资源
```

### 模块加载顺序与依赖

主脚本启动时按序 `source lib/*.sh`（deploy.sh 内 for 循环），**顺序即依赖先后**——前面的模块先定义函数，供后面的模块调用；`notify` 最后加载，故各阶段可统一收尾通知。

```mermaid
flowchart TD
  MAIN["deploy.sh 主脚本<br/>初始化 · 参数解析 · 阶段调度"] --> LOAD["source lib/*.sh · 按序加载"]
  LOAD --> c1["common.sh · 基础设施<br/>日志 / i18n / dry-run / 工具"]
  c1 --> c2["config.sh · 配置<br/>deploy.env · 项目 JSON"]
  c2 --> c3["system.sh · 系统<br/>磁盘 / 证书 / GeoIP"]
  c3 --> c4["repo.sh · 仓库<br/>语言探测 · 文件覆盖 · git"]
  c4 --> c5["test.sh · 测试<br/>单元 / 功能 / 性能"]
  c5 --> c6["analysis.sh · 分析<br/>SonarQube / 安全扫描"]
  c6 --> c7["style.sh · 风格<br/>各语言 linter"]
  c7 --> c8["build.sh · 构建<br/>buildx / bake / 系统构建"]
  c8 --> c9["deployment.sh · 部署<br/>k8s / rsync / 云"]
  c9 --> c10["kubernetes.sh · K8s<br/>kubeconfig / helm / PV"]
  c10 --> c11["notify.sh · 通知<br/>企微 / 飞书 / 邮件"]
```

---

## 2. 功能（按模块）

### 2.1 deploy.sh（主脚本）

| 函数 | 功能 |
|---|---|
| `_default_workspace` / `is_self_workspace` | workspace 目录优先级解析（`-w` > `CI_PROJECT_DIR` > `PWD`，共用于 `config_repo_vars`）/ 判定 workspace 即本脚本自身目录（自仓库，见 §7 E-2） |
| `config_repo_vars` | 设定仓库信息、分支→命名空间映射、镜像标签等全局变量 |
| `usage` | 打印全部 CLI 参数帮助 |
| `parse_args` | 解析参数，组装 `RUN` 数组（位置即依赖顺序，见 §3.1） |
| `config_build_env` | 选择 docker/podman，配置 `G_DOCK`/`G_RUN`/`G_PROGRESS` 与 `IS_CHINA` |
| `main` | 主流程编排（见第 3 节） |

### 2.2 lib/common.sh（基础设施）

- **日志/消息**：`_log`（级别+颜色+时间戳，写文件/终端）、`_msg`（统一消息分发，9 种类型）、`_t`/`_msg_lang`（中英 i18n）、`stage_done`（阶段唯一绿色结论，见 §3.4 阶段输出约定）。
- **时间工具**：`_fmt_dur`（秒→`0h01m05s`）、`_now_ms`（毫秒，三级回退：`EPOCHREALTIME`→`date +%s%3N`→`SECONDS*1000`）。
- **dry-run**：`dry_run_note`（`G_DRY_RUN` 环境下预览命令不执行）。
- **环境检查**：`_check_commands`、`_check_disk_space`、`_check_root`（+探测包管理器）、`_check_distribution`、`_check_cmd`、`_set_package_manager`、`_install_packages`、`_check_timezone`。
- **交互/网络**：`_get_yes_no`、`_get_random_password`（5 级随机源降级）、`_get_current_ip`（macOS/OpenWrt/Linux 分支）。
- **工具安装器**（幂等，已装跳过）：wg、ossutil、aliyun cli、flarectl、shellcheck、shfmt、tencent cli、pipx、aws、matrix-nio、docker、podman、k9s、glab。统一套路：幂等跳过 → `_msg ok "Installing X..."` → 下载/安装 → `_msg ok "Showing version"`。
- **容器化执行**（本机有命令则直接用；无则 docker run 免安装）：kubectl/helm（bitnami）、terraform（hashicorp）、测试（Dockerfile.tests）。
- **镜像切换**：`_set_mirror`（仅 `IS_CHINA` 时生效，os/composer/node/python 四类源）。
- **其他**：`_notify_wecom`、`get_oom_score`、`clean_snap`、`clean_runtime`、`get_github_latest_download`（解析 GitHub API 最新 release，grep/sed 免 jq）、`_install_acme_official/_github`、`_compress_pdf_with_gs/_compress_document`（PDF/PPT 压缩）。

### 2.3 lib/config.sh（配置管理）

| 函数 | 功能 |
|---|---|
| `find_project_config` | 定位/从模板创建 `data/conf/<ns>/<project>.json`，设 `G_CONF` |
| `check_project_config_template` | 校验项目配置残留模板示例值（RFC 5737/保留域名） |
| `config_clean_legacy_cache` | 清 `data/cache` 下历史遗留命名（`*.current`、`*-last-tag`、`*_last_image`、`*-md5`、`*-base.md5`、`*-base-custom.md5`、`*-base.explained`、`*-yarn`）；按废弃命名精确匹配，不误伤在用文件与子目录 |
| `config_deploy_init` | 初始化 `deploy.env`（无则复制模板）、建 data 目录、PATH 追加工具目录、调 `config_clean_legacy_cache` |
| `_load_project_build_deploy_config` | 用 jq 解析 JSON，导出 `PROJECT_BUILD_METHOD`/`PROJECT_DEPLOY_METHOD` 等覆盖项 |
| `config_deploy_setup` | 生成 SSH ed25519 密钥、为 .ssh/.acme.sh/.aws/.kube/.aliyun 建 $HOME 符号链接、glab 配置目录链接 |

### 2.4 lib/system.sh（系统维护）

| 函数 | 功能 |
|---|---|
| `check_crontab_execution` | cron 触发时按 `data/crontab.<project_id>.<sha>` 标记避免同 commit 重复执行 |
| `system_clean_disk` | 根分区 ≥80% 触发清理：docker prune/registry 镜像、/tmp、/var/log，>90% 进 aggressive（+system prune、/var/crash） |
| `system_check` | 识别发行版并按发行版补齐 git/git-lfs/curl/rsync/pip 等工具 |
| `system_proxy` | 开/关 http(s)/socks/all/no_proxy 环境变量（带回退） |
| `system_cert_renew` | acme.sh 多账号续签全部证书 + glab API 触发 gitlab nginx 流水线（免 python-gitlab） |
| `system_install_tools` | 装 jq；CI 模式装全量工具 |
| `check_docker_available` | 检测 docker 命令与 daemon |
| `check_k8s_available` | 检测 kubectl + 集群连通（helm 可选）；本机 kubectl 优先，缺则 bitnami 镜像容器化探测 |
| `check_helm_charts_exist` | 检查 6 个候选 helm charts 目录 |

### 2.5 lib/repo.sh（仓库操作）

- `repo_overlay_files`（8）：把 `data/overlay/<仓库名>/[<命名空间>/]` 代码覆盖 rsync 进仓库（exclude `Dockerfile.*` 构建文件），再把 conf/root 结构注入；仓库未 git 跟踪 `Dockerfile*` 时按模板生成 Dockerfile.base/Dockerfile。注入顺序见下表：

  | # | 步骤 | 条件 | 动作 | log 输出 |
  |---|------|------|------|----------|
  | ① | 语言探测 | 无条件 | `detect_repo_language` 三段式 `lang:ver:docker` | —（内部） |
  | ② | 研发接管判断 | git 跟踪了 Dockerfile/Dockerfile.base | 跳过生成，2 条 warn + 1 条 tests 提示 | 每次 |
  | ③ | dry-run 分支 | `--dry` | 只打印计划，不写仓库（Dockerfile/root/.dockerignore 均跳过） | ✓ |
  | ④ | 代码覆盖 | `${G_DATA}/overlay/<仓库名>/<namespace>` 存在用之；否则 `${G_DATA}/overlay/<仓库名>` 存在（每次幂等） | `rsync -a --exclude=Dockerfile.* --exclude=Dockerfile` → G_REPO_DIR | `overlay code:` 每次 |
  | ⑤ | 跳过分支 | `--disable-overlay` | 提前 return | `overlay disabled` |
  | ⑥ | 研发控制权清单 | ② 为假（未接管） | 1 块 `_msg note`（11 行清单，一次输出，仅首行带 `⋯` 前缀） | 每次未接管 |
  | ⑦ | Dockerfile 生成（case lang） | node 静态：cp Dockerfile.web + nginx-spa.conf；node 后端/python：无 base 才 cp single 为 base，Dockerfile 每次 echo FROM；php/java/go/nginx：cp multi；其它：cp single | 写 G_REPO_DIR | `generate Dockerfile:` 每次（base 仅缺失时） |
  | ⑧ | .dockerignore | 仅不存在时 | cp | `overlay .dockerignore`（被清则每次） |
  | ⑨ | 重置语言缓存 | 无条件 | `unset G_REPO_LANG_CACHE*` | — |
  | ⑩ | root/ 基础注入 | conf/root 目录存在（每次幂等同步） | `rsync -r --exclude=*.cnf` → root/ | `overlay root:` 每次 |
  | ⑪ | overlay/root 注入 | data/overlay/root 目录存在（每次幂等） | `rsync -r --exclude=*.cnf` → root/ | `overlay root:` 每次 |
- `detect_repo_language`（176）：按文件表探测语言/版本/Docker 标志，输出 `lang:ver:docker`；兜底扩展名统计；可走 Docker Linguist。
- `setup_git_repo`（440） / `setup_svn_repo`（606）：clone/checkout 或更新已有仓库。
- `get_git_branch`（566） / `get_git_commit_sha`（581） / `get_git_last_commit_message`（596）：从 CI 环境变量或 git 命令取信息，带多级回退。

### 2.6 lib/test.sh（测试）

三层测试（单元/功能/性能）统一容器化：构建仓库根 `Dockerfile.tests`（或 `ENV_TEST_IMAGE`）镜像，`docker run` 执行，测试入口由镜像 CMD/ENTRYPOINT 承载。受 `--test-unit` / `--test-function` / `--test-performance`（及 `PIPELINE_*_TEST`）开关控制；无测试镜像时跳过。

### 2.7 lib/analysis.sh（代码分析/安全）

| 函数 | 工具（Docker） | 开关 |
|---|---|---|
| `analysis_gitleaks` | zricethezav/gitleaks:v7.5.0 | — |
| `stage_security_scan` | 安全扫描统一入口：一个横幅下按开关派发下面 5 个扫描 | 各行开关 |
| `_scan_zap` | owasp/zap2docker-stable | `PIPELINE_SCAN_ZAP` / `-z` |
| `_scan_vulmap` | 本地 vulmap | `PIPELINE_SCAN_VULMAP` / `-m` |
| `stage_code_quality` | 质量门禁统一入口：按开关派发 SonarQube 与本语言静态分析 | `PIPELINE_SONAR` + `PIPELINE_PMD/CODECLIMATE/SPOTBUGS/PYLINT/CHECKSTYLE` |
| `_sonar_code_quality` | SonarQube 平台级门禁（由 `stage_code_quality` 派发；失败即停，平台级） | `PIPELINE_SONAR` |
| `analysis_pmd` | pmd/pmd:6.55.0 | `PIPELINE_PMD` |
| `analysis_codeclimate` | codeclimate/codeclimate | `PIPELINE_CODECLIMATE` |
| `analysis_spotbugs` | spotbugs/spotbugs:4.7.3 | `PIPELINE_SPOTBUGS` |
| `analysis_pylint` | python:2.17.5-slim | `PIPELINE_PYLINT` |
| `analysis_checkstyle` | checkstyle/checkstyle:10.12.4 | `PIPELINE_CHECKSTYLE` |
| `_scan_semgrep` | semgrep/semgrep（SAST） | `PIPELINE_SEMGREP` / `--scan-semgrep` |
| `_scan_sca` | aquasec/trivy（SCA fs） | `PIPELINE_SCA` / `--scan-sca` |
| `_scan_gitleaks` | gitleaks（密钥） | `PIPELINE_GITLEAKS` / `--scan-gitleaks` |
| `stage_security_image` | aquasec/trivy（镜像，build 后；独立 stage，非上述 5 个） | `PIPELINE_SCAN_IMAGE` / `--scan-image` |

统一模式：开关未启用输出 `⋯ 跳过 (PIPELINE_XX=false)`；失败 `✗ ... failed` return 1（pylint 例外，仅 warn）。
`stage_security_scan` / `stage_code_quality` 例外：所有子项都未启用时只输出一行汇总跳过提示（不打绿线），各子函数由 stage 按开关派发、自身不再判开关，因此启用项才打印自己的过程行。
报告统一落在 `data/reports/security/`（semgrep.json / trivy-fs.json / trivy-image.json）。

### 2.8 lib/style.sh（代码风格）

每个语言一个 `style_check_<lang>`（phpcs+php-cs-fixer/ktlint/pylint+black+isort/eslint+prettier/checkstyle/gofmt+golangci-lint/rustfmt+clippy/rubocop/clang-format/hadolint/dotnet format），全部走 Docker 容器执行，由 `PIPELINE_*_CODE_STYLE` 开关控制。`stage_code_style` 总调度。

### 2.9 lib/build.sh（构建）

| 函数 | 功能 |
|---|---|
| `ensure_buildx_builder` | 用 `ENV_BUILDX_REMOTE_HOSTS` 创建 docker-container 驱动多节点 builder |
| `ensure_buildx_builder_kubernetes` | 创建 kubernetes 驱动 builder |
| `enable_buildx_mode` | 按 `ENV_BUILDX_MODE`（auto/kubernetes/remote）选 builder |
| `generate_bake_file` | 生成 `docker-bake.hcl`（default + base 双 target；支持多架构 `ENV_BUILDX_PLATFORMS`、BuildKit 缓存 `ENV_BUILDX_CACHE`） |
| `build_state_get` / `build_state_set` | 读写 `data/cache/build-state.index`（`<repo>-<branch> <field> <value>`，field ∈ base_md5/base_custom_md5/yarn_md5/explained）；set 为 tmp+mv 原子重写 |
| `base_explain` | 两段式构建说明每项目/分支只输出一次（状态记在 `build-state.index` 的 `explained`） |
| `build_image` | 核心：buildx bake、push/load、ttl.sh 临时镜像、镜像保留策略；base 是否重建按 `build-state.index` 里的依赖指纹判定 |
| `stage_build` | 阶段入口：打横幅、调 `_build_dispatch`，成功且非干跑时输出唯一绿色结论（`stage_done`） |
| `_build_dispatch` | 构建方式分派（仅由 `stage_build` 调用）：配置覆盖 → Dockerfile 优先 → 失败回退系统构建 |
| `build_<lang>` | java/node/python/android/ios/ruby/go/c/django/php/shell 系统构建（java/node 工具镜像可用 `ENV_BASE_BUILD_IMAGE` 覆盖）；node 的 yarn/npm 安装指纹记 `yarn_md5` |
| `docker_login` | registry 登录（aws ECR / 普通），锁文件+12h 缓存 |
| `generate_base_dockerfile` / `generate_lang_dockerfile` | 生成基础/语言 Dockerfile |
| `detect_repo_language_and_build` | 用 Cloud Native Buildpacks（pack）构建 |

### 2.10 lib/deployment.sh（部署）

| 函数 | 功能 |
|---|---|
| `format_release_name` | 规范化 helm release 名 |
| `execute_custom_deploy_hook` | 执行项目自定义部署钩子 |
| `_project_hosts` / `_rsync_exclude_file` / `_project_rsync_src` | 从项目配置取主机/排除规则/上传源目录 |
| `_project_oss_dest` | 从项目配置取 OSS 目标路径 |
| `record_deployed_image` | 记录当前镜像，成功后用 skopeo 删旧镜像 |
| `cleanup_evicted_pods` | 后台清理 Evicted pod |
| `deploy_to_kubernetes` | helm upgrade/install + rollout 探活 + 回滚 |
| `deploy_aliyun_functions` | 阿里云函数计算创建/更新 + HTTP trigger |
| `deploy_via_rsync_ssh` | 逐台主机 rsync+ssh（含模板配置校验、oss:// 分流） |
| `deploy_aliyun_oss` | ossutil 递归上传 |
| `deploy_via_rsync` | rsyncd daemon 模式 |
| `deploy_via_ftp` / `deploy_via_sftp` | tar 打包后 ftp/sftp 批量上传 |
| `deploy_to_docker_compose` | rsync + ssh 执行 `compose up -d --build` |
| `detect_deployment_method` | 自动探测部署方式（见 4.4） |
| `stage_deploy` | 部署入口分发，返回 `G_DEPLOY_RESULT` |
| `copy_docker_image` | skopeo 多架构镜像跨 registry 复制 |
| `record_deployed_image` | 部署成功后把本轮镜像在索引里标记为已部署（flag 0→1）；失败不动，交下次清理回收 |
| `_image_index_add` | push 前登记写前日志行 `0 <owner> <branch> <ref>`（去重）；中断/删除失败时引用不丢 |
| `_image_index_mark_deployed` | 把本轮镜像的标记位改为已部署（行序即推送序，清理据此保留最近 N 个已部署版本） |
| `_image_ref_exists` | 用 `skopeo list-tags` 判断引用是否仍在 registry（区分"删除失败"与"本就不存在"） |
| `_clean_indexed_images` | 部署后清非存活 `push` 行（存活 = `live` 行或本次引用）：删成功/已不存在→移出，删失败且仍在→保留重试；遇损坏行报错放弃（宁留残留不误删） |
| `clean_old_tags` | 入口：`<reg>/<ns>/<repo>` 直清，`<reg>/<ns>/`（或 `/*`）进 fzf 多选散列仓库池 |
| `_clean_tags_resolve` | 补齐省略的 registry（相对写法走 `ENV_DOCKER_REGISTRY`，该值已含命名空间；首段含 `.`/`:` 视为绝对引用） |
| `_clean_tags_one` | 单仓库清理：`skopeo list-tags` → tag 尾部数字段当时间戳 → 超期删除；仓库不存在只 warn 并 return 1 |
| `_clean_tags_select` | 生成 225 个候选（a-o × a-o，与 G_IMAGE_NAME 随机空间一致）交 `fzf -m` 多选；无 fzf / 非 tty 直接报错，不做存在性探测 |

### 2.11 lib/kubernetes.sh（K8s）

| 函数 | 功能 |
|---|---|
| `kube_config_init` | 配 kubectl/helm 执行上下文（本机命令优先，缺则 bitnami 镜像容器化，见 §2.2），按 7 路径搜 kubeconfig，设 `KUBECTL_OPT`/`HELM_OPT` |
| `create_helm_chart` | helm create 脚手架 + sed 定制（端口/资源/探针/PVC/dnsConfig） |
| `kube_setup_terraform` | terraform 创建集群（本机 terraform 优先，缺则容器化） |
| `kube_create_storage_class` | 阿里云 CNFS NAS + StorageClass |
| `kube_create_pv_pvc` | NAS subpath 的 PV/PVC |
| `build_base_image` | buildx bake 多平台构建基础镜像（tag 加 `-base`） |
| `build_base_image_select` | fzf 交互选择基础镜像 tag |

### 2.12 lib/notify.sh（通知）

`handle_notify` 构造消息（Repo/Branche/Pipeline/Who/Describe/Result/Test_Result），按 `ENV_NOTIFY_TYPE` 分发到 wecom/telegram/element/email/zoom/feishu。受 `PIPELINE_NOTIFY`、`ENV_DISABLE_NOTIFY`、`ENV_DISABLE_NOTIFY_BRANCH`（默认 develop|testing）控制。

---

## 3. 主流程（main）

### 3.1 编排模型：RUN 单数组（位置即依赖顺序）

> 本小节是主脚本流程调度的依赖注释。`execution-plan.md` 已并入本节，外部不再单独维护。

调度机制三代演进：

| 版本 | 结构 | 问题 |
|---|---|---|
| v1 | `arg_flags` 关联数组（0/1 开关）+ 各函数内部自守卫 | 标志与执行双份数据；独立功能单独运行时误触发自动模式（`-r` 跑全流程） |
| v2 | `RUN_REPO`/`RUN_TASKS`/`RUN_STAGES`/`RUN_DEPLOY` 四数组 + main 三个循环点 | 可选函数按数组整体放置，独立功能被单循环点连坐，无法按真实依赖提前 |
| v3（当前） | `RUN` 单数组，**位置即依赖顺序**；`parse_args` 解析后直接组装；main 退化为一个 for 循环 | — |

v3 要点：

- 数组位置 = 执行顺序 = 依赖顺序，由 `parse_args` 一次组装完成（无独立 `_run_build_plan` 函数）。
- 必备步骤（config_deploy_init 等）也作为数组条目，保证「顺序」是唯一事实来源。
- main 正文退化为 `for fn in "${RUN[@]}"; do "$fn"; done`（RUN 最后一项恒为 `handle_notify`）。
- `RUN_DEPLOY` 保留为 `stage_deploy` 的选型查询表（非循环数组）。

组装位置在 `parse_args`（解析 + 组装一体）：解析只设 `arg_*` 标量与 `RUN_DEPLOY`，循环后按依赖顺序追加函数名。组装结束若未请求任何功能（`auto_mode=true`），追加全部阶段；`find_project_config` 的进入条件也依赖它。Gitea Actions 的 `setup_git_repo` 属环境驱动，不计入用户请求，不抑制自动模式；独立功能（`-r`/`-K`/`--clean-tags` 等）单独执行不触发自动模式。

### 3.2 启动与初始化（main 完整流程树）

```
main "$@"
├─ set -Eeo pipefail          # 遇错即退，管道任一失败退出
├─ SECONDS=0                  # 总耗时计时
├─ unset G_* STAGE_* 等       # 清理上次状态
├─ 定义 G_NAME/G_PATH/G_LIB/G_DATA/G_ENV
├─ parse_args "$@"    # 解析参数 → arg_* / deploy_method，并组装 RUN 单数组
├─ source lib/*.sh（11 模块，固定顺序）   # common config system repo test analysis style build deployment kubernetes notify
├─ _stage_start_ms=$(_now_ms)  # 阶段横幅累计耗时锚点（从脚本开始）
├─ _msg anchor BEGIN
├─ config_deploy_init && source $G_ENV   # 初始化并加载 ENV_*
├─ （环境变量操作 set/get/env → 立即返回）
├─ （build_base 独立功能 → build_base_image_select 后返回）
├─ system_check               # 系统检查（kube_pvc 时静默）
├─ setup_git_repo / setup_svn_repo / setup_git_branch  # 按参数克隆/检出/切分支
├─ config_repo_vars         # 设置 G_REPO_* / G_NAMESPACE / G_IMAGE_TAG 等（位置勿动）
├─ （gen_dockerfile / build_buildpacks 独立功能 → 返回）
├─ find_project_config        # 定位项目 JSON 配置 → G_CONF
├─ IS_CHINA && system_proxy on
├─ （create_helm / copy_image / create_k8s 独立功能 → 返回）
├─ kube_config_init           # 初始化 kubectl/helm 上下文（须在一切 KUBECTL_OPT 用法前）
├─ （create_storage_class 独立功能）
├─ （kube_pvc 独立功能 → 返回）
├─ system_clean_disk          # 磁盘清理
├─ system_install_tools       # 按需装工具
├─ config_deploy_setup        # dotfile/SSH 密钥
├─ （renew_cert / clean_tags 独立功能 → 返回）
├─ config_build_env           # 选 docker/podman → G_DOCK/G_RUN
├─ repo_overlay_files           # 文件覆盖
├─ detect_repo_language       # 重新探测语言
└─ 任务执行阶段（阶段 1-6）→ 通知 → END
```

### 3.3 必备步骤链（顺序固定，不可打乱）

以下步骤无条件进入 RUN，相对顺序不可打乱（find_project_config 除外，见下）：

```
config_deploy_init  →  G_DATA/G_ENV、source deploy.env 加载 ENV_*、扩展 PATH
system_check        →  安装 git/curl/rsync 等基础工具、检测发行版
config_repo_vars  →  G_REPO_* / G_NAMESPACE / G_IMAGE_TAG / G_IMAGE_NAME（读 G_REPO_DIR 的 git 分支与 commit）
find_project_config →  G_CONF + PROJECT_BUILD_METHOD / PROJECT_DEPLOY_METHOD（读 G_REPO_GROUP_PATH）
                        ※ 条件步骤: 仅当计划含 stage_build / stage_deploy（含自动模式）时进入
system_proxy        →  按 ENV_HTTP_PROXY/ENV_SOCK_PROXY 设置代理环境变量（中国区）
kube_config_init    →  KUBECTL_OPT / HELM_OPT（读 G_NAMESPACE，找 kubeconfig）
system_clean_disk   →  磁盘空间不足时清理
system_install_tools→  按项目安装所需工具
config_deploy_setup →  SSH 密钥、$HOME 符号链接（.ssh/.acme.sh/.aws/.kube/.aliyun）、glab 配置
config_build_env    →  G_DOCK / G_RUN / IS_CHINA（安装 docker/podman）
repo_overlay_files    →  覆盖 conf/root、生成 Dockerfile.base/Dockerfile 到 G_REPO_DIR
```

链内强顺序约束（依据）：

- `config_repo_vars` 必须在仓库准备（setup_git_branch）之后：`get_git_branch` 优先读 CI 变量，本地场景回退 `git rev-parse`（`repo.sh get_git_branch`），分支切换必须先于该读取。
- `find_project_config`（若进入）必须在 `config_repo_vars` 之后：读 `G_REPO_GROUP_PATH`。仅在计划含 stage_build（读 PROJECT_BUILD_METHOD，`build.sh stage_build`）或 stage_deploy（读 G_CONF hosts / PROJECT_DEPLOY_METHOD，`deployment.sh detect_deployment_method`）时进入；独立功能与测试跳过，避免无关配置阻断或模板残留告警。
- `kube_config_init` 必须在 `config_repo_vars` 之后：读 `G_NAMESPACE`。
- `config_build_env` 计算 `IS_CHINA`，此前必须保持 unset：`_install_packages → _set_mirror`（`common.sh _set_mirror`）读 `IS_CHINA` 决定是否改写 apt 源。

### 3.4 两种模式与阶段调度

- **auto（无参数）**：`parse_args` 检测到所有开关为 0 → 全部置 1。各阶段守卫条件恒真，全流程执行。`deploy_method` 保持空 → 走 `detect_deployment_method` 自动探测。
- **auto 的自仓库例外**：`auto_mode` 且 `is_self_workspace`（workspace == 脚本自身目录、未传 `-w`）→ 翻转回 spec（不追加 auto 阶段，`find_project_config` 一并跳过），并由 `repo_overlay_files` 守卫跳过文件覆盖；提示语由该守卫输出（解析阶段早于模块加载，不能用 `_msg`）。详见 §7 E-2。
- **spec（带参数）**：只跑被置 1 的开关对应阶段；`deploy_method` 由 deploy 参数显式指定（单一方法）。

阶段总数 `STAGE_TOTAL` 已在精简中移除；阶段横幅序号由 `_msg stage` 自动递增（`▶ STAGE N`）。

```
阶段 1: 代码质量与风格    code_quality|code_style → stage_code_quality / stage_code_style
阶段 2: 单元测试          test_unit → stage_unit_test
阶段 3: 构建              stage_build（内部探测语言，构建并推送 registry）
阶段 4: 镜像安全扫描      security_image → stage_security_image（DOM，须在 build 后）
阶段 5: 部署              deploy_first 非空 → stage_deploy "${deploy_method:-}" ...
阶段 6: 功能/性能测试      test_func|test_perf → stage_functional_test / stage_performance_test
阶段 7: 动态安全扫描      security_zap|vulmap|semgrep|sca|gitleaks → stage_security_scan（内部派发 _scan_*，各自独立开关）
收尾:   handle_notify → _msg anchor END（累计耗时）
```

> 阶段横幅（`_msg stage`）由各 `stage_*` 函数自打印并自守卫，main 仅做顺序编排。

**阶段输出约定**（所有 `stage_*` 统一遵守，`common.sh stage_done` 是唯一实现点）：

| 情形 | 输出 |
|---|---|
| 开始 | `▶ STAGE N · 名称`（`_msg stage`，序号自动递增） |
| 成功且非干跑 | 恰好一条 `✓ <阶段>完成` |
| 失败 | 内部 `✗ ... failed` 行（或调用方 error），**不打**完成行 |
| 整体跳过（未启用/环境不满足） | 一条 `⋯ 跳过 (...)`，**不打**完成行 |
| 干跑 | 只打 `[dry-run]` 计划行；`stage_done` 自守卫，**不打**完成行 |
| 阶段内部过程信息 | 一律 `·`（task）/`⋯`（note）；**禁止 `_msg ok`**，否则一个阶段出现多条绿线，读者会误判阶段已结束 |

因此"日志里最后一条绿线 = 刚结束阶段的结论"恒成立（多主机场景的每主机成功行也降为 `·`，只有阶段级 `✓` 是绿的）。

例外：准备/安装类函数（`system_install_tools`、`config_deploy_setup`、`handle_notify`、`bin/` 脚本等）不是 `stage_*`，仍自行打 `✓`，不受此约定约束。

### 3.5 可选函数依赖表（谁依赖谁、最早位置）

| 函数 | 触发条件 | 真实依赖（代码证据） | 最早位置 |
|---|---|---|---|
| `setup_git_repo` | `-g` 或 `GITEA_ACTIONS=true` | config_deploy_init（ENV_GITEA_SERVER/PATH），自装 git | 链首；且须在 config_repo_vars 前 |
| `setup_svn_repo` | `-s` | config_deploy_init，自装 svn | 链首 |
| `setup_git_branch` | `-b` 且无 `-g` | git + G_REPO_DIR | 链首；须在 config_repo_vars 前 |
| `clean_old_tags` | `--clean-tags` | 仅 ENV_CLEAN_TAGS_* + skopeo（不自装）；散列池形态另需 fzf | config_deploy_init 后即可 |
| `kube_setup_terraform` | `-K` | 仅 G_DATA/terraform，terraform 本机优先，缺则容器化（`common.sh _install_terraform`） | config_deploy_init 后即可 |
| `copy_docker_image` | `-c` | ENV_DOCKER_MIRROR + skopeo + system_proxy（中国区代理） | system_proxy 后 |
| `system_cert_renew` | `-r` | `$HOME/.acme.sh` 账号文件 + config_deploy_setup（软依赖，仅当 G_DATA/.acme.sh 存在才建链接，见 `config.sh config_deploy_setup`）+ glab API 触发流水线 | config_deploy_setup 后 |
| `generate_lang_dockerfile` | `--gen-dockerfile` | G_REPO_DIR + detect_repo_language | config_repo_vars 后 |
| `detect_repo_language_and_build` | `--build-buildpacks` | G_REPO_DIR + G_IMAGE_NAME/TAG + pack | config_repo_vars 后；须在 repo_overlay_files 前（构建语义） |
| `kube_create_storage_class` | `--create-storage-class` | KUBECTL_OPT（kube_config_init）+ G_NAMESPACE + ENV_NAS_URL | kube_config_init 后 |
| `kube_create_pv_pvc` | `-P` | KUBECTL_OPT + G_NAMESPACE | kube_config_init 后 |
| `build_base_image_select` | `-x` | ENV_DOCKER_* + G_PATH/conf + **IS_CHINA**（`kubernetes.sh build_base_image_select` 读 `IS_CHINA:-true`） | config_build_env 后 |

> 注：`build_base_image_select` 不依赖 `find_project_config`，但依赖 `config_build_env` 设置的
> `IS_CHINA`（提前会令 `${IS_CHINA:-true}` 默认命中中国镜像源），故只能放到 config_build_env 之后，无法更早。
> `detect_repo_language_and_build`（buildpacks）须在 `repo_overlay_files` 前：先按源码生成镜像，再覆盖环境配置，避免覆盖内容被构建进镜像。
> `copy_docker_image` 须在 `system_proxy` 后：中国区 skopeo 拉取需代理。

### 3.6 RUN 数组顺序总表（代码即文档）

```
config_deploy_init
system_check
clean_old_tags                # arg_clean_tags（真独立，最早）
kube_setup_terraform          # arg_create_k8s（真独立，最早）
setup_git_repo                # arg_git_clone_url 或 GITEA_ACTIONS（后者不计入 requested）
setup_svn_repo                # arg_svn_checkout_url
setup_git_branch              # arg_git_clone_branch 且无 arg_git_clone_url
config_repo_vars
generate_lang_dockerfile      # arg_gen_dockerfile
detect_repo_language_and_build# arg_build_buildpacks（须在 repo_overlay_files 前）
find_project_config           # 条件: arg_build 或 RUN_DEPLOY 非空 或 auto_mode
system_proxy
copy_docker_image             # arg_src（中国区需代理）
kube_config_init
kube_create_storage_class     # arg_create_storage_class（依赖 KUBECTL_OPT）
kube_create_pv_pvc            # arg_sub_path（依赖 KUBECTL_OPT）
system_clean_disk
system_install_tools
config_deploy_setup
system_cert_renew             # arg_renew_cert（依赖 $HOME/.acme.sh 链接）
config_build_env
build_base_image_select       # arg_build_base（依赖 IS_CHINA）
repo_overlay_files
stage_code_quality            # arg_code_quality
stage_code_style              # arg_code_style
stage_unit_test               # arg_test_unit
stage_build                   # arg_build
stage_security_image          # arg_security_image（扫构建产物镜像，须在 build 后）
stage_deploy                  # RUN_DEPLOY 非空；自动模式下走 detect_deployment_method
stage_functional_test         # arg_test_func
stage_performance_test        # arg_test_perf
stage_security_scan           # 5 个扫描任一开关置位；内部按开关派发 _scan_zap/_scan_vulmap/_scan_semgrep/_scan_sca/_scan_gitleaks
handle_notify                 # 恒执行（末尾）
```

自动模式（auto_mode=true）时 `stage_code_quality .. stage_security_scan` 全部阶段加入。

### 3.7 关键约束说明

1. **仓库准备必须早于 config_repo_vars**：`get_git_branch`/`get_git_commit_sha` 在本地回退读 `G_REPO_DIR` 的 git（`repo.sh get_git_branch`/`get_git_commit_sha`），`setup_git_branch` 先切换分支。
2. **kube_create_\* 必须晚于 kube_config_init**：直接用 `$KUBECTL_OPT`（`kubernetes.sh kube_create_storage_class`/`kube_create_pv_pvc`）。
3. **build_base_image_select 必须晚于 config_build_env**：读 `IS_CHINA`（`kubernetes.sh build_base_image_select`），而 IS_CHINA 仅由 config_build_env 计算（`deploy.sh config_build_env`），且其前须保持 unset（_set_mirror 依赖）。
4. **generate_lang_dockerfile / buildpacks 必须早于 repo_overlay_files**：先按源码生成 Dockerfile / 构建镜像，再覆盖环境配置，避免覆盖内容被构建进镜像。
5. **copy_docker_image 必须晚于 system_proxy**：中国区 skopeo 拉取需代理。
6. **system_cert_renew 必须晚于 config_deploy_setup**：账号文件位于 `$HOME/.acme.sh`，config_deploy_setup 仅在 `G_DATA/.acme.sh` 存在时建链接（`config.sh config_deploy_setup`），软依赖。
7. **find_project_config 为条件步骤**：仅计划含 stage_build / stage_deploy（含自动模式）时进入；独立功能与测试跳过，避免无关配置阻断或产生模板残留告警。`stage_build` 读 `PROJECT_BUILD_METHOD`（`build.sh stage_build`），`stage_deploy` 读 `G_CONF` hosts / `PROJECT_DEPLOY_METHOD`（`deployment.sh detect_deployment_method`），故这两条路径必须加载。

### 3.8 依赖分层图

```
config_deploy_init ─────────────────────────────────────────────┐
   │                                                           │
   ├── system_check                                             │
   │     ├── clean_old_tags          仅 ENV_*+skopeo【真独立，最早】│
   │     ├── kube_setup_terraform    仅 G_DATA/terraform【真独立，最早】│
   │     └── setup_git_repo/svn/branch 【必须早于 config_repo_vars】│
   │                                                           ▼
   ├── config_repo_vars ────────────────────────────────── G_REPO_* / G_NAMESPACE / G_IMAGE_*
   │     ├── generate_lang_dockerfile           依赖 G_REPO_DIR
   │     ├── detect_repo_language_and_build     依赖 G_REPO_DIR + G_IMAGE_*（须在覆盖前）
   │     └── find_project_config ──► system_proxy
   │           ├── copy_docker_image            中国区需代理
   │           └── kube_config_init ──► KUBECTL_OPT/HELM_OPT
   │                 ├── kube_create_storage_class   依赖 KUBECTL_OPT + G_NAMESPACE
   │                 ├── kube_create_pv_pvc          依赖 KUBECTL_OPT + G_NAMESPACE
   │                 ├── system_clean_disk / system_install_tools
   │                 └── config_deploy_setup ──► $HOME/.acme.sh 符号链接
   │                       ├── system_cert_renew     依赖 acme 账号文件（软依赖）
   │                       └── config_build_env ──► IS_CHINA
   │                             ├── build_base_image_select  依赖 IS_CHINA + ENV_DOCKER_*
   │                             └── repo_overlay_files ──► G_REPO_DIR 覆盖
    │                                   └── stage_*（13 个阶段）──► handle_notify
```

### 3.9 分支→命名空间映射

`config_repo_vars` 中：`dev→develop`、`test/sit→testing`、`uat→release`、`prod/master→main`、其他→分支名本身。`G_NAMESPACE` 同时用于：镜像覆盖路径、helm namespace、rsync 目标目录前缀、通知分支禁用等。

---

## 4. 关键逻辑

### 4.1 变量命名规范（见 `deploy.sh main` 注释）

| 前缀 | 含义 | 来源 |
|---|---|---|
| `G_*` | 全局变量，跨函数共享 | 主脚本/模块 |
| `ENV_*` | 环境配置 | `data/deploy.env` |
| `arg_*` | 命令行参数 | CLI |
| `CI_*` | CI/CD 平台变量 | GitLab/GitHub 等 |
| `PIPELINE_*` | 功能开关（控制是否执行） | CI 平台注入 / `data/deploy.env` |

### 4.2 优先级链（重要注释）

- **仓库目录**：`-w/--workspace` > `CI_PROJECT_DIR` > `$PWD`（`deploy.sh config_repo_vars`）。
- **仓库名**：`GITHUB_REPOSITORY` > `CI_PROJECT_NAME` > 目录名（`deploy.sh config_repo_vars`）。
- **命名空间**：`GITHUB_REPOSITORY_OWNER` > `CI_PROJECT_NAMESPACE` > `root`（`deploy.sh config_repo_vars`）。
- **容器构建工具**：`podman` > `docker`（`deploy.sh config_build_env`）。
- **语言**：`-L/--lang` > `ENV_LANG` > `zh`（`common.sh _t`）。
- **项目配置 vs deploy.env**：JSON 中的 `build.method`/`deploy.method` 覆盖自动探测（config.sh）。

### 4.3 语言探测链

1. 按文件表：`pom.xml/build.gradle`→java、`composer.json`→php、`package.json`→node、`requirements.txt/setup.py`→python、`go.mod`→golang、`Cargo.toml`→rust、`*.csproj`→dotnet、`Gemfile`→ruby、`mix.exs`→elixir。
2. 各语言提取版本（pom 有 5 级回退，README 的 `jdk_version=` 标记优先）。
3. 兜底：按扩展名统计最常见的类型。
4. Docker 标志：仓库根有 `Dockerfile*` → `docker`。
5. 输出 `lang:ver:docker` 三段式，供 build/style/deploy 使用。

### 4.4 构建方法探测（stage_build）

```
PROJECT_BUILD_METHOD 覆盖（docker|system）
  docker → dockerd 可用则 docker，否则 error
  system → 系统命令构建
auto:
  有 Dockerfile + dockerd 可用 → 先 docker 构建
    └─ 失败 → warn 并回退系统命令构建
  无 Dockerfile / 无 docker → 系统命令构建（build_<lang>）
```

### 4.5 部署方法探测（detect_deployment_method）

```
PROJECT_DEPLOY_METHOD 覆盖（k8s|docker|rsync|ftp|fc|oss|sftp）
auto 优先级链：
  1. Helm charts 目录存在 + k8s 可用 → deploy_k8s
  2. Dockerfile + k8s 可用 → deploy_k8s（自动生成 helm chart）
  3. docker-compose.yml → deploy_docker
  4. 项目配置含 hosts → deploy_rsync_ssh
  5. 默认 → deploy_rsync_ssh（带警告）
每级失败都 warn 并降级到下一级（优雅降级）
```

### 4.6 镜像命名规范（核心约定）

- `G_IMAGE_TAG="t$(date +%s%3N)"`（毫秒时间戳）。
- `G_IMAGE_NAME`：`ENV_DOCKER_IMAGE_RANDOM=true` 时取 2 个随机字符（a-o），否则仓库名去 `-_` 截 10 字符。
- 随机仓库名的动因：ACR 个人版配额为 3 命名空间 / 300 仓库，且无 OpenAPI、无「版本自动清理」（官方仅企业版支持），发布频繁会让单仓库 tag 无限堆积；故按 a-o 两字符散列到 225 个仓库摊薄 tag。代价：仓库名不可推导、清理需遍历 225 个名字（占用 300 配额中的 225）。
- 遗留镜像治理（单文件索引 `data/cache/image-refs.index`，行格式 `<flag> <owner> <branch> <ref>`）：`0` 由 `build_image` 在 push **前**登记（写前日志：push 成功但进程被杀时引用不丢；push 失败留下的"幽灵"条目由下次清理自愈——`skopeo delete` 失败且 `_image_ref_exists` 判定不存在 → 直接丢行；重复登记按 `(owner,branch,ref)` 去重，只比 ref 会把别的项目的同名引用误当自己的）；部署成功由 `record_deployed_image` 把该行标记为 `1`（行序即推送序，不参与排序），与时间无关。所有写索引的入口先取 `_image_index_lock`（`flock` fd 9，60s 超时降级无锁）：清理与标记都是「读全文件 → 写 tmp → `mv`」，同机 `concurrent` 个 job 并发时会互相覆盖（丢行或复活已删行），无锁时"行序即推送序"不成立。清理规则：按 `(owner,branch)` 取两个窗口的并集——① 顺序上最后 `ENV_IMAGE_KEEP_MAX`（默认 3）个**已部署**版本，即长期不发布的项目也永远留着当前版与前两版，`kubectl rollout undo` / 手工拉回上一版都拉得到；② 顺序上最后 `ENV_IMAGE_KEEP_RECENT`（默认同 ①）行，不论 flag——并发发布时另一条 run 刚 push、还没 `mark_deployed` 的镜像 flag 仍是 0，只按 ① 会被当成失败版误删，对方随后部署就拉不到镜像（2026-11-24 owen/dynamic-template：两个 job 相隔 3s，A 的清理删掉 B 正要部署的镜像，B 的 `mark_deployed` 又补写行，最终"行在、镜像没了"）。`flag=0`（部署失败/纯构建）不占 ①，故连续失败不会挤掉可回滚的好版本；旧失败版在滑出 ② 后回收。索引在同一 runner 上被所有项目共用（`G_DATA` 是工具自身目录），因此**只回收本项目 owner 的行**，他项目行原样保留由其自己的 run 回收（否则并发项目的收尾会误删他项目刚推的镜像）；本轮 `current_ref` 永不删（pod 可能正在拉，见 2026-10-02 fly-nginx 事件）；删除前再做一次**集群在用判定** `_image_ref_in_use`（`deploy` 模板 + 现存 pod 的容器镜像，能在用一律保留，`kubectl` 不可用/查询失败时退回索引规则）——索引的 `flag` 只代表"部署判定结果"，判定失败（rollout 超时等）而 pod 实际在跑时删掉镜像，等于让它在下次重启时再也拉不到（2026-11 动态模板项目 ImagePullBackOff）。随机池是所有项目共用的，因此只能按"本项目推过的引用"删，不能按仓库或年龄扫；索引损坏或仍是旧格式时放弃清理而非误删；`owner=migrated` 的旧格式迁移遗留行（任何项目都不认领、引用永不回收）在清理时直接丢行，不动 registry。`stage_deploy` 收尾与 `stage_build` 收尾各调一次 `_clean_indexed_images`（纯构建的 spec 流水线不走部署阶段，索引否则只增不减；对同一轮重复调用幂等）。清理输出默认全静默（自动收尾，普通用户无需关注），`-d` 时打印逐条明细与 `deleted=/kept=/foreign=/migrated=/keep_max=` 汇总；删除失败仍打 `warn`（会自动重试，且常指向删除权限问题）。**静默不等于没有记录**：每个动作（`deleted` / `delete-failed` / `in-use` / `gone` / `migrated`）都会追加一行审计到 `data/cache/image-cleanup.log`（`<时间> <action> <owner> <branch> <ref>`，超 2000 行裁到最近 1000 行）——2026-11 动态模板项目排障时就是因为成功删除无任何记录，"删了什么"无法回溯。引用存在性判断改用 `docker manifest inspect`（与 kubelet 同一客户端与凭据），`skopeo` 仅作兜底。
- `data/cache/` 终态只有少量文件：`image-refs.index`（镜像引用）、`build-state.index`（构建指纹与提示标记，按 `<repo>-<branch>` 存值）、`.docker.login.<type>.lock`（登录锁）、`base-bake.hcl`（临时 bake 文件）；早期"一仓库一分支多小文件"的命名（`*-base.md5`、`*-base-custom.md5`、`*-base.explained`、`*-yarn`、`*-last-tag`、`*_last_image`、`*.current`）由 `config_clean_legacy_cache` 每次运行自动清掉。
- 目标镜像：`${ENV_DOCKER_REGISTRY%/}/${G_IMAGE_NAME}:${G_IMAGE_TAG}`——build、deploy、record、buildpack、base image 多处复用的全工具核心命名。

### 4.7 dry-run 模式（`--dry`）

- 所有下载/安装/执行类操作改为 `dry_run_note`：打印 `⋯ [dry-run] 命令` 并返回 0，不执行。
- `config_deploy_setup` 在 dry-run 下被跳过（不生成 SSH 密钥/符号链接）。
- dry-run 不触发独立功能（renew/clean/copy）以外的系统变更。

### 4.8 部署"必须改模板"校验

`find_project_config` 末尾调用 `check_project_config_template`（config.sh）：模板示例值使用 RFC 5737 文档保留地址 `192.0.2.2/192.0.2.3` 与保留域名 `*.example.com`（物理上不可能被真实生产环境使用），用 `jq '.. | strings | select(test("example\\.com|192\\.0\\.2\\.2|192\\.0\\.2\\.3"))'` 递归扫描全量字符串字段，残留即拒绝部署并给出逐条修改指引——覆盖所有部署方式。项目配置模板由本函数从 `conf/templates/project-config.json` 生成，只替换 `.project` 字段。

### 4.9 通知消息

```
[Deploy.sh]
Repo = <namespace>/<repo>/<CI_PROJECT_ID>
Branche = <branch>
Pipeline = <id>/JobID=<job>      # 非空才追加
Who = <user_id>/<user_login>     # 非空才追加
Describe = [<sha>]/<commit msg>
Result = OK|FAIL
Test_Result = <G_TEST_RESULT>      # 非空才追加
```

---

## 5. 提示系统（_msg）

统一由 `lib/common.sh` 的 `_msg` 分发，受 `silent_mode` 抑制（silent 时返回 0 不输出）。

| 类型 | 前缀/格式 | 颜色 | 用途 |
|---|---|---|---|
| `anchor` | `[HH:MM:SS] msg` | 亮白加粗 | BEGIN/END/里程碑，**唯一带时间戳**的位置 |
| `stage` | `▶ STAGE n · 标题（截 40 字符）  <累计耗时>` | 青 | 阶段横幅，序号自动递增，标题超 40 字截断 |
| `task` | `· msg`（剥除 `[tag]`） | 默认 | 动作开始（原 time/step 合并） |
| `note` | `⋯ msg` | 灰 | 说明/面包屑/跳过/`[dry-run]` 预览 |
| `ok` | `✓ msg` | 绿 | 成功状态 |
| `warn` | `! msg` | 黄 | 警告 |
| `error` | `✗ msg` | 红 | 失败 |
| `log` | 原样 | — | 写入 `$1` 指定文件（含完整日期时间；`bin/` 脚本使用，如 gitlab.sh） |
| `question` | 紫色 | — | 交互提问 |

### 5.1 stage 横幅语义（重要注释，勿改）

> common.sh `_msg stage 注释：右侧耗时是**从脚本开始（`_stage_start_ms` 锚点）到当前的累计耗时**，不是"距上一阶段"的差值。累计值单调递增，任何阶段都能看出脚本已运行多久；差值会让快速阶段显示 +0s 且各阶段不直观。

锚点在 `deploy.sh` 中于模块加载后、BEGIN 之前设置：`_stage_start_ms=$(_now_ms)`（`deploy.sh main`）。

### 5.2 i18n

`_t "中文" "English"` 双语结构句；`G_MSG_LANG` 决定取哪个。优先级：`--lang` (CLI) > `ENV_LANG` > `zh`。仅框架自有句子双语，技术内容保持单语。

### 5.3 消息措辞规范

- 单条消息不混中英文；task 用动名词（`detecting language`），note 用陈述句，stage 标题用名词。
- 句尾不带句号；`!`/`✗` 后空一格再跟消息。
- 命令原始输出原样透传不修饰，前面用一条 task/note 说明它是什么。

---

## 6. 重要注释与设计决策（备忘）

这些注释是历史踩坑后的结论，改动前务必先读：

1. **`deploy.sh config_repo_vars`** 位置勿动——后续步骤依赖这些变量。
2. **`deploy.sh`** kube_config_init 须在一切 `KUBECTL_OPT`/`HELM_OPT` 用法（含 create_storage_class / kube_pvc / 部署阶段）之前。
3. **`deploy.sh parse_args`** 只使用项目专用配置（`data/conf/<ns>/<project>.json`），替代单文件：避免单文件过大、减少版本冲突、更好权限控制。
4. **`deploy.sh config_repo_vars`** G_IMAGE_TAG 已简化为纯时间戳（旧格式注释保留）。
5. **parse_args** 任务列表用 `RUN` 单数组组装（位置即依赖顺序），不用关联数组迭代——关联数组迭代顺序不稳定（见 §3.1 v3）。
6. **`common.sh` 文件头** 需兼容 sh/bash/zsh，尽量少用不兼容命令/数组/subshell。
7. **`_msg stage`** 累计耗时语义（见 5.1），勿改成差值。
8. **部署分发决策**：同一次运行只执行一种部署方法；多目标走 GitLab 多 job。`deploy_method` 已改为阶段 4 从 `deploy_display` 顺序表单一派生（R-3，2026-08-12），不再在 parse 双写；多方法同传 `_msg warn` 后取顺序表首个。
9. **AGENTS.md 约定**：不保留向后兼容；用成熟库；`bash -n` + `shellcheck -S warning` 必须零输出。
10. **命名规范**：变量用 `G_*` 前缀 + `*_path/*_dir/*_file` 命名后缀；模块需自带文档。

---

## 7. 已知问题 / 待办（未处理，仅记录）

> 2026-08-20 审查发现，暂不修改，先留档。GNU 兼容类与 README 相关约定见 AGENTS.md「GNU 工具链」。

### C. GNU/macOS 兼容（GNU 专属命令/参数，BSD 报错）

1. **`repo.sh lang_dep_hash`** `md5sum`：GNU coreutils，macOS 为 `md5`（输出格式也不同）。node 分支 `repo_overlay_files` 会走到。
2. **`system.sh system_cert_renew`** `sleep "${random_minute}"m`：`m` 后缀是 GNU sleep 扩展，BSD/macOS 不支持。

### D. 小瑕疵（行为边界）

1. **`deployment.sh _sftp_upload_one`** 缺 sshpass 时 `return 1`，调用方裸调用 → errexit 中断整条流水线；同函数失败分支只设 `G_DEPLOY_RESULT` 不 return，不一致。
2. **`analysis.sh _scan_vulmap`** 中 `source "$config_file"`，`config.cfg` 缺失时 errexit 硬中断。
3. **`style.sh style_check_shell`** `$sc && shellcheck "$script" || exit_code=$?`：`sc=false`（shellcheck 未装到）时 `$?` 取到 `false` 的 1，误记失败。
4. **`kubernetes.sh build_base_image_select`** 依赖 fzf，缺失时静默空跑退出 0。

### E. 待办（功能增强）

1. **artifacts 链接扩展到全部报告（B 方案）**（2026-09-15 记录）：目前只有 build 日志在成功/失败时打印可点的 GitLab artifacts 链接（`lib/build.sh` 的 `build_log_hint`，产物已统一到 `G_ARTIFACT_DIR/ci-artifacts`）。test/scan/analysis 各阶段的「Report saved to ...」仍只打印本地路径，未给 artifacts 直链。可抽公共函数统一生成链接，报告为 `.html`/`.json`，GitLab 可网页预览。
2. **自仓库识别（deploy.sh 在自身仓库内运行）**（2026-09-15 记录，已实现）：无 `-w` 时 workspace 默认 `PWD`，在 deploy.sh 自身目录运行会把自身当作待部署目标——生成 `./Dockerfile`（源自 `conf/Dockerfile.single`）、把 `conf/root/` 覆盖到 `./root/`、触发 `stage_build`，并生成 `data/conf/<ns>/deploy.sh.json`。
   **实现**：`is_self_workspace()` 判定「未传 `-w` 且 realpath(workspace) == realpath(`G_PATH`)」（`cd`+`pwd -P` 归一，兼容符号链接/相对路径）；`parse_args` 在算出 `auto_mode` 后静默翻转（解析阶段早于 `common.sh` 加载，不能调 `_msg`）；`repo_overlay_files` 开头守卫跳过覆盖并输出统一提示；`.gitignore` 锚定忽略 `/Dockerfile`、`/root/` 作兜底（必须锚定，否则会误伤 `conf/root/`）。
   **不受影响**：传 `-w`（即使指向自身）一律正常流程；显式功能参数（`-B`/`-k`/`--gen-dockerfile` 等）照常；GitLab 自身流水线（`$HOME/runner/deploy.sh` + workspace=`CI_PROJECT_DIR`）目录不等，不命中。
   **预期命中**：`conf/Dockerfile.self` 的 `RUN bash ./deploy.sh -d`（`WORKDIR /runner` + `COPY . /runner/`）里 workspace 就是脚本目录 → 命中守卫，镜像内不再生成 `Dockerfile`/`root/`；镜像构建依赖的 `system_install_tools`（`GITHUB_ACTIONS=true` 全量装）等非 auto 门控步骤照常执行。

---

## 8. 关联文档

| 文档 | 内容 |
|---|---|
| [../AGENTS.md](../AGENTS.md) | 项目开发约定：核心范围、命名规范、模块前缀 |
| [development.md](./development.md) | 开发指南：如何补充功能、shell 硬性要求、提交规范 |
| [intro.md](./intro.md) | 功能介绍与快速开始 |

> 原 `execution-plan.md` 已并入本章 §3（编排模型 RUN 单数组 + 依赖分层），不再单独维护。
