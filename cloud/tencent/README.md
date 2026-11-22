# 腾讯云 CLI 包装

`main.sh` 把 `tccli`（以及对象存储的 `coscli`）包装成与 `cloud/aliyun/` 同构的多服务 CLI：统一 profile/地域参数、fzf 交互选择、human/tsv/json 三种输出、操作审计日志。

## 安装与配置

```bash
uv tool install tccli                     # 或 brew install tccli
tccli configure set --profile work secretId AKIDxxx secretKey yyy region ap-guangzhou
bash main.sh --profile work cvm get
```

密钥在控制台创建：<https://console.cloud.tencent.com/cam/capi>（SecretKey 只显示一次）。
profile 也可用 `bash main.sh config list|create|update|delete` 管理。

对象存储额外依赖官方 `coscli`：

```bash
curl -fsSL -o ~/.local/bin/coscli \
  https://github.com/tencentyun/coscli/releases/download/v1.0.9/coscli-v1.0.9-darwin-amd64
chmod +x ~/.local/bin/coscli
```

## 用法

```bash
bash main.sh [-p <profile>] [-r <地域>] <服务> <操作> [参数...]
bash main.sh <服务> help          # 每个服务的完整命令、参数、示例
```

## 服务一览

| 服务 | 管理对象 | 后端 |
|---|---|---|
| `cvm` | 云服务器、SSH 密钥对 | tccli cvm |
| `vpc` | 私有网络、子网、安全组及规则 | tccli vpc |
| `eip` | 弹性公网 IP（申请/绑定/解绑/释放） | tccli vpc |
| `nat` | NAT 网关、关联 EIP | tccli vpc |
| `clb` | 负载均衡、监听器 | tccli clb |
| `cdn` | 加速域名、刷新/预热、访问日志 | tccli cdn |
| `teo` | EdgeOne 站点、加速域名、DNS 记录、缓存刷新/预热 | tccli teo |
| `ssl` | 证书申请/上传/部署/删除 | tccli ssl |
| `dnspod` | 域名与解析记录 | tccli dnspod |
| `cos` | 存储桶与对象（上传/下载/同步/预签名） | coscli |
| `cdb` | 云数据库 MySQL（含账号） | tccli cdb |
| `cynosdb` | TDSQL-C MySQL | tccli cynosdb |
| `redis` | 云数据库 Redis | tccli redis |
| `mongodb` | 云数据库 MongoDB | tccli mongodb |
| `cfs` | 文件存储与挂载点 | tccli cfs |
| `tke` | 容器服务集群、节点、kubeconfig | tccli tke |
| `tcr` | 容器镜像服务（命名空间/仓库/tag/登录） | tccli tcr |
| `cam` | 子用户、访问密钥、策略 | tccli cam |
| `sms` | 短信模板、发送、状态查询 | tccli sms |
| `dts` | 迁移/同步/订阅任务 | tccli dts |
| `cls` | 日志集、日志主题、检索 | tccli cls |
| `es` | Elasticsearch 集群 | tccli es |
| `config` | profile 管理 | — |
| `list-all` | 常用资源概览 | — |

## 目录结构

- `main.sh`：参数解析与服务分发
- `base_service.sh`：`tccli` 统一调用、资源 ID 解析、变更收尾、确认交互、列表格式化
- `utils.sh`：依赖检查、日志落盘、帮助、资源概览
- `config.sh`：profile 增删改查
- 其余一服务一文件

## 数据落盘

- 操作日志：`data/logs/tencent/<profile>/<地域>/<服务>.log`；删除操作另记 `<服务>-delete.log`
- 缓存：`data/cache/tencent/<profile>/<地域>/<服务>/`
- CVM 私钥：`data/keys/tencent/<profile>/<地域>/<名称>.pem`（600）
- COS 配置：`data/cache/tencent/cos/<profile>.yaml`（600，从 tccli 凭据派生）

## 约定

开发约束见 `AGENTS.md`，核心是 CRUD 只准用四个动词：

| 语义 | 动词 | 禁止 |
|---|---|---|
| 查询 / 读取 | `get`（单资源详情用 `get-detail`） | `list`、`show`、`describe` |
| 创建 | `add` | `create`、`new` |
| 修改 | `set` | `update`、`modify`、`rename` |
| 删除 | `del` | `delete`、`remove`、`destroy`、`rm` |

- 子资源用后缀形式：`get-key` / `add-key` / `del-key`、`add-vsw` / `del-vsw`、`add-sg-rule` / `del-sg-rule`
- 非 CRUD 动作直书领域动词：`start` / `stop` / `reboot` / `ssh` / `refresh` / `upload` / `deploy` / `login` / `search` / `bind` / `unbind`
- 计算型只读命令可加 `-all`：`cvm get-all`
- 无参数走 fzf 选择，唯一候选自动选中
- 写操作必须 `y/Y/yes` 确认；删除成功与失败都写审计日志
- 输出：`human`（默认）、`tsv`、`json`（API 原始结构，无 `Response` 包裹）
- 服务模块只经 `call_tencent_api` 出网，不直接调 `tccli`

## 实测坑（改代码前先看）

**跨模块共性**

- tccli 3.1.205 返回**扁平 JSON**（无 `.Response`）。旧版 aliyun 风格的 `.Response.Domains` 一律无效。
- 总数分页参差不齐：`TotalCount`（cvm/clb/ssl/cdb/redis/mongodb/cfs/tke/cam）、`TotalNumber`（cdn）、`DomainCountInfo.DomainTotal`（dnspod 域名）、`RecordCountInfo.TotalCount`（dnspod 记录）。分页一律按返回结构取，别统一写 `TotalCount`。
- `--generate-cli-skeleton` 只生成**输入**骨架，没有 `output`；输出字段只能用 `help --detail` 的 OUTPUT PARAMETER 段核对。
- 必填参数存在「文档说可选、CLI 强制必填」的情况，如 `cvm CreateKeyPair` 必须显式 `--ProjectId 0`。
- 参数名常有单复数差异：`clb DeleteLoadBalancer --LoadBalancerIds`（数组）对 `ModifyLoadBalancerAttributes --LoadBalancerId`（单数）。
- bash 5 + `zh_CN.UTF-8` 下 `"$var（"` 会吞全角字符首字节，变量紧邻中文必须写 `"${var}"`。
- `format_output` 只做 `jq -r <filter>`，不能传 `--arg`；需要额外参数时把值拼进 jq 表达式或改用自有渲染。

**服务特有**

- `cvm`：密钥名只允许字母/数字/下划线（≤25），带 `-` 报 `InvalidParameterValue`；`StopInstances` 默认 `KEEP_CHARGING`（关机继续计费），按量实例显式传 `STOP_CHARGING`；`AssociateInstancesKeyPairs` 要求实例 `STOPPED`，否则需 `--ForceStop true`。
- `vpc`：`CreateNatGateway` 没有 `SubnetId`（子网由平台分配），`PublicIpAddresses` 收公网 IP 字符串而非 EIP ID。
- `vpc` 安全组：`DeleteSecurityGroupPolicies` 按 `PolicyIndex` 删除，需先查规则索引。
- `clb`：`Status` 是整数（0 创建中 / 1 运行中）；`DescribeListeners` 不分页；`CreateLoadBalancer` 无 EIP 参数，公网 VIP 自动分配。
- `cdn`：写接口用单数 `--Domain` 而非 `--Domains` 数组；`Origin` 是对象（`jq -nc` 构造）；未开通 CDN 的账号报 `ResourceNotFound.CdnUserNotExists`。
- `teo`（EdgeOne）：`CreateZone` 不传 `--plan-id` 会创建成 `init` 未激活站点（控制台不可见）；加速域名删除用 `--DomainNames` 数组、启停用 `ModifyAccelerationDomainStatuses`；`purge` 的类型是 `purge_url`/`purge_prefix`/`purge_host`/`purge_all`；`ModifyDnsRecords` 必须提交整条记录（脚本先查后改）。
- `ssl`：`UploadCertificate` 收 PEM 原文（不要 base64）；`DeployCertificateInstance` 用 `--InstanceIdList`；免费证书 `PackageType 83`、单域名逐个申请。
- `dnspod`：写接口 `Domain` 与 `DomainId` 都要传；`ModifyRecord` 需回填原 `RecordType`/`RecordLine`，故改记录先查。
- `cos`：`tccli cos` 插件在 0 存储桶账号上崩溃（`list_buckets` 返回 `None`），且只输出文本，因此改走 `coscli`。
- `cdb`：没有 `DeleteDBInstance`，删除是 `IsolateDBInstance`（进回收站可开机）；账号接口是 `CreateAccounts`/`DeleteAccounts`，`Accounts=[{"User","Host"}]`。
- `cynosdb`：删除是 `OfflineCluster`，改名 `ModifyClusterName`；详情在 `.Detail`。
- `redis`：无 `DeleteInstances`，按量 `DestroyPostpaidInstance` / 包年包月 `DestroyPrepaidInstance`；改名走 `ModifyInstance --Operation rename`。
- `mongodb`：删除是 `TerminateDBInstances`，改名 `RenameInstance`；创建时 `Memory/Volume` 单位是 GB，列表返回是 MB。
- `cfs`：`CreateCfsFileSystem` 必填 `Zone` + `NetInterface` + `PGroupId`；`NetInterface=VPC` 时 VpcId/SubnetId 必填。
- `tke`：`get-kubeconfig` 输出含集群凭据，勿写日志。
- `cam`：密钥、策略都是中心化服务；`add-key` 返回的 SecretKey 只显示一次。
- `sms`：`SmsSdkAppId` 无查询接口，从 `data/tencent.sh.env` 的 `TENCENT_SMS_SDK_APP_ID` 读取；`PullSmsSendStatusByPhoneNumber` 只能查最近 7 天、Offset 固定 0。
- `dts`：没有 `CreateMigrationJob`/`DeleteMigrationJob`，实际是 `CreateMigrationService`、`StartMigrateJob`/`StopMigrateJob`、`DestroyMigrateJob`；目标地域必须等于请求地域（已本地拦截）。
- `cls`：`SearchLog` 的 `From/To` 是**毫秒**；未开通账号报 `OperationDenied.AccountNotExists`。

## 验证状态

- 读路径（`get` / `describe` / 不带写操作的查询）已在 `anmoyuyue`、`xgw0` 实测；有真实数据的：VPC/子网/安全组规则、CDN 域名、SSL 证书、DNSPod 域名与记录、CFS 与挂载点、短信模板、CAM 密钥。
- 写路径（`add` / `set` / `del` / 绑定解绑等）未在真实账号执行，仅做参数核实与缺参校验，由使用者自行验证。
