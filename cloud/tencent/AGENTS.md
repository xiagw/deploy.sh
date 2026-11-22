# AGENTS.md

腾讯云 CLI 包装层的开发约束。入口：`bash main.sh [-p <profile>] [-r <地域>] <服务> <操作> [参数...]`，界面文案中文。

## 命令命名（硬约束）

CRUD 一律用 **`get` / `add` / `set` / `del`** 四个动词，不允许换词：

| 语义 | 动词 | 反例（禁止） |
|---|---|---|
| 查询列表 / 读取资源 | `get` | `list`、`show`、`describe`、`ls` |
| 创建资源 | `add` | `create`、`new`、`mk` |
| 修改资源属性 | `set` | `update`、`modify`、`rename`、`edit` |
| 删除资源 | `del` | `delete`、`remove`、`destroy`、`rm`、`terminate` |

- 子资源/次级对象用后缀形式，动词仍在前：`get-key` / `add-key` / `set-key` / `del-key`、`get-vsw` / `add-vsw` / `del-vsw`、`get-sg-rule` / `add-sg-rule` / `del-sg-rule`、`get-record` / `set-record` / `del-record`。
- 单资源详情是「读」，用 `get-detail`（不是 `describe`）。例：`cvm get-detail ins-xxx`、`ssl get-detail Ls5xG3k6`。
- 非 CRUD 的动作按领域动词直书，不套四动词：`start` / `stop` / `reboot` / `ssh` / `refresh` / `prefetch` / `logs` / `upload` / `deploy` / `login` / `search` / `signurl` / `bind` / `unbind`。
- 计算型只读命令可加 `-all`：`cvm get-all`（全地域）。
- 禁止名词在前（`key-add`、`rules-get`）。

判定方法：一个模块若有「改属性」的 API，就必须提供 `set`，不能只有 `add`/`del`。

例外（API 无修改能力，故不提供 `set`）：`cos`（桶名不可改）、`dts`（任务无重命名）、`sms`、`tcr`、`cls`。新增模块时若 API 有修改接口，必须补 `set`。

## 框架契约（base_service.sh）

服务模块**只能**通过下面这些 helper 出网与交互，禁止直接调 `tccli`：

- `call_tencent_api <service> <Action> [参数...]`：自动补 `--region`/`--profile`（调用方显式传同名参数时不再补，可用来覆盖地域）。成功返回扁平 JSON；失败返回 1，异常走 stderr。
- `resolve_resource_id <当前值> <提示语> <空列表消息> <jq过滤器> -- <service> <Action> [参数...]`：ID 缺失时拉列表 → 唯一自动选中 → fzf 选择。
- `resolve_from_candidates <当前值> <提示语> <空列表消息> <候选行>`：已预取列表时用。
- `call_api_logged <service> <操作> <失败消息> -- <service> <Action> [参数...]`：变更操作收尾（jq 美化 + 写日志）。
- `call_api_del_logged <service> <资源ID> <资源类型> <失败消息> -- ...`：删除收尾（成功/失败都写审计日志）。
- `confirm_action <消息>`：y/Y/yes 才继续。
- `format_output <result> <format> <service> <op> <表头> <jq过滤器> [mapper] [空消息] [标题] [human表头]`。
- `is_output_format <format>`、`select_with_fzf <提示语> <候选行> [true]`。

`utils.sh` 提供 `log_result`、`log_delete_operation`、`save_data_file`、`check_dependencies`、`show_help`、`list_all_services`。

## 输出格式

- `json`：API 原始结构原样透传（**没有 `.Response` 包裹**）。
- `tsv`：首行表头，制表符分隔。
- `human`（默认）：对齐表格或「键 : 值」。表头按 CJK 显示宽度手工对齐；状态/计费等枚举值保持 ASCII（`RUNNING` / `PREPAID`），避免中文撑列。
- 格式非法时中文报错并 `return 1`。

## 交互与日志

- 无参数或 ID 缺省时走 fzf；唯一候选自动选中，不弹交互。
- 所有写操作必须 `confirm_action`；删除的成功与失败都写 `log_delete_operation`。
- 日志：`data/logs/tencent/<profile>/<地域>/<服务>.log`，删除另记 `<服务>-delete.log`。
- 缓存：`data/cache/tencent/<profile>/<地域>/<服务>/`；CVM 私钥 `data/keys/tencent/<profile>/<地域>/<名称>.pem`（600）。
- `profile` / `region` 由 `main.sh` 设定，服务函数隐式使用，不要作为参数层层传递。

## tccli 事实（踩过，别再犯）

- tccli 3.1.205 返回**扁平 JSON**：`{"TotalCount":N,"InstanceSet":[...]}`，旧 aliyun 风格的 `.Response.*` 一律无效。
- `--generate-cli-skeleton` 只生成**输入**骨架，没有 `output`；输出字段只能看 `help --detail` 的 OUTPUT PARAMETER。
- 存在「文档可选、CLI 必填」：例如 `cvm CreateKeyPair` / `ImportKeyPair` 必须显式 `--ProjectId 0`；`tcr` 三个 Describe 的 `RegistryId` 被判必填。
- 单复数不对偶：`clb DeleteLoadBalancer --LoadBalancerIds`（数组）vs `ModifyLoadBalancerAttributes --LoadBalancerId`（单数）。
- 分页字段不统一：`TotalCount`（多数）、`TotalNumber`（cdn）、`DomainCountInfo.DomainTotal`（dnspod 域名）、`RecordCountInfo.TotalCount`（dnspod 记录）。列表一律页大小 100 翻页取全量。
- 接口名与阿里云不同源，必须按 `tccli <service> help` 的 action 列表核实；已确认的差异见 `README.md` 的「实测坑」。
- 时间单位/时区按各接口文档：`cls SearchLog` 的 `From/To` 是毫秒；`cdn DescribeCdnDomainLogs` 按北京时间窗口传参。

## Bash 约束

- 变量在双引号里紧邻中文必须写 `"${var}"`：bash 5 + `zh_CN.UTF-8` 下 `"$var（"` 会吞掉全角字符首字节。
- 禁止 `cmd; ret=$?`（SC2181），用 `if ! out=$(cmd); then` 或赋值后紧邻判断。
- 每个文件必须 `bash -n` 通过，且 `shellcheck -S warning` 零输出。
- 临时文件只写 `<repo>/tmp/`，用完删除；脚本运行期数据写 `data/`（已 gitignore）。

## 测试

- 无测试套件。读路径实测：`cd cloud/tencent && bash main.sh -p <profile> -r <地域> <服务> get </dev/null`；非交互场景一律加 `</dev/null`。
- 可用 profile：`anmoyuyue`、`xgw0`（多数资源为空，返回空列表也算通过）。
- 写路径（`add`/`set`/`del`/`bind` 等）**只在参数层面核实**：核对 skeleton / `help --detail` 的必填项，不真实执行。缺参必须给出逐项提示，不编造默认值。
- 输出契约自检：`... get json </dev/null | jq -e . >/dev/null`。

## 新增模块

1. 复制一个结构最简单的现有模块（如 `nat.sh`），改 `show_<svc>_help` / `handle_<svc>_commands`。
2. 按四动词设计命令，`set` 必须对应真实修改 API。
3. 在 `main.sh` 的 `case "$service"` 加一行；在 `utils.sh` 的 `show_help` 与 `list_all_services` 登记。
4. 跑 `bash -n` + `shellcheck -S warning`，再跑读命令验证。
