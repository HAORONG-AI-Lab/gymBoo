# gymBoo 设计意图（DESIGN.md）

本文是公开仓库 `gymBoo` 的设计契约，供外部 AI Reviewer 对照：仓库与部署是否仍符合最初的设计意图。它只描述架构、边界与验收标准，**不含任何个人健康数据、身份标识或运行密钥**。

`SparkyFitnessMobile/DESIGN.md` 是移动端 UI 设计系统，与本文无关。

---

## 1. 项目目的与初衷

### 1.1 Single Source of Truth

`gymBoo` 基于自托管 [SparkyFitness](https://github.com/CodeWithCJ/SparkyFitness) 构建个人健康与健身的 **唯一事实来源（Single Source of Truth, SSoT）**。所有实时滚动数据以本实例的 PostgreSQL 为准，而不是散落在某个 AI 聊天窗口、某个 App 或某次导出文件里。

SSoT 至少覆盖：

| 领域 | 典型数据 | 主要落点 |
| :--- | :--- | :--- |
| 训练 | 逐组记录、训练日记、动作进度 | `exercise_entries` 及关联 set / session |
| 饮食 | 食物日记、宏量营养素、饮水 | `food_entries`、营养汇总 |
| 身体 | 体重与体测、check-in | check-in / measurements |
| 穿戴 | 睡眠、心率、HRV 等同步样本 | `sleep_entries`、`health_metric_samples` 等 |

Web UI 与移动端可以读写同一套数据，但它们是客户端，不是另一份事实来源。

### 1.2 AI 平台可移植性

整套体系通过标准 **Streamable HTTP MCP** 向任意 AI 教练或 MCP 客户端开放读写：

- MCP 由 SparkyFitness 后端进程内提供，端点为 `POST /mcp`（生产环境由前端 Nginx 反代同一路径）。实现见 `SparkyFitnessServer/routes/mcpRoutes.ts`（`StreamableHTTPServerTransport`）。
- 认证使用 API Key（`Authorization: Bearer …`），或管理员启用的 Remote MCP OAuth 2.1。只读 Key 只能调用读工具。
- 工具注册复用聊天侧同一套 `sparky_*` 工具（`SparkyFitnessServer/ai/mcp/mcpAdapter.ts`），不另做一套私有协议。

因此系统**不绑定单一 AI 平台**。当前可以用 Grok Bot 作为教练客户端，也可以在不迁移健康数据的前提下，改接到 openbot 或其他支持 Streamable HTTP MCP 的客户端。换客户端只换 MCP 连接配置，不换 SSoT。

---

## 2. 公开库与私有档案库的职责边界

### 2.1 `gymBoo`（本公开 fork）只存放

- 工程代码，以及相对上游 SparkyFitness 的最小、模块化扩展
- MCP 扩展工具（例如已合入 `main` 的紧凑逐分钟心率只读工具）
- 部署与可观测性方案（Compose、反向代理、健康检查、备份与恢复思路）
- 通用架构设计（本文）

### 2.2 严禁推入本公开库

个人隐私档案必须放在**独立的私有档案库**（例如私有仓库的 `health/` 目录），包括但不限于：

- 身体指标与体测数值
- 伤病约束与康复限制
- 长期训练原则中涉及个人情况的部分
- 饮食习惯、补剂与个人日程
- 真实域名、tailnet 标识、主机名、内网地址、邮箱、密钥

公开库可以写“私有档案库保存训练约束”，不可以写入那些约束的具体内容。`.env`、备份文件、数据库卷、MCP 客户端配置（如含 token 的 `.mcp.json`）同样不得进入本仓库。

---

## 3. 系统架构与运行方式（脱敏版）

### 3.1 三容器结构

目标运行形态是 Docker Compose 三容器，与上游生产 Compose 一致：

1. **Postgres**：`sparkyfitness-db`，持久化 SSoT。
2. **SparkyFitness 后端**：`sparkyfitness-server`，提供 `/api` 与进程内 `/mcp`。
3. **Nginx + SPA 前端**：`sparkyfitness-frontend`，对外提供 Web UI，并把 `/api`、`/mcp`、`/health-data`、`/uploads` 反代到后端。`docker/nginx.conf` 中 `location ^~ /mcp` 关闭 buffering，以便 Streamable HTTP 流式响应。

上游模板见 `docker/docker-compose.prod.yml`。个人部署可以在主机侧用 override 收紧端口，但不应把上游三容器拆成另一套私有栈。

### 3.2 网络边界

个人部署的安全边界是：

- 容器对外端口只绑定 **`127.0.0.1` 回环地址**，不对局域网或公网直接发布。
- 经 **Tailscale Serve** 仅在**私有 tailnet** 内提供 HTTPS。
- **禁止** Tailscale Funnel 或任何公网暴露。
- 数据库与后端端口默认不映射到宿主机；需要管理时走回环或 Compose 内部网络。

Review 时以实际运行配置为准：若 Compose 仍把前端端口发布到所有网卡，即偏离本边界。

### 3.3 交互模式

日常主路径是与 AI 教练的聊天或语音交互，由客户端通过 MCP 自动读写 SSoT。Web UI 用于配置、核对、授权与排障，不是每日手工录入的主界面。

核心 MCP 读写闭环（工具名以 `main` 上代码为准）：

| 场景 | 写入 | 读取 |
| :--- | :--- | :--- |
| 训练逐组 | `sparky_manage_exercise`（如 `log_workout` / `log_exercise`） | `sparky_get_exercise_diary`、`sparky_get_exercise_progress` |
| 饮食与宏量 | `sparky_manage_food`（如 `log_food`） | `sparky_get_food_diary`、`sparky_get_nutrition_summary`、`sparky_get_day_status` |
| 体重与体测 | `sparky_manage_checkin`（如 `log_biometrics`） | `get_biometrics_history`（同工具的只读 action） |
| 睡眠与恢复 | `sparky_manage_checkin`（如 `log_sleep`）、`sparky_sync_providers` | `sparky_get_sleep_science`、`sparky_get_health_summary`、`sparky_get_synced_data` |
| 逐分钟心率 | 无（只读） | `sparky_get_workout_heart_rate`、`sparky_get_heart_rate_range` |

心率两工具已合入 `main`（`SparkyFitnessServer/ai/tools/heartRateTools.ts`、`services/heartRateSeriesService.ts`），并在 `ai/mcp/toolAccess.ts` 标为 `read`：

- `sparky_get_workout_heart_rate`：按 `exercise_entry_id` 返回一次训练的紧凑曲线。优先用该次活动记录的心率，否则回退到当日全天背景心率（例如 Google Health / Fitbit 全天 HR）。
- `sparky_get_heart_rate_range`：按时钟区间切片 `health_metric_samples`，支持跨午夜；超过 7 天拒绝。
- 两者输出均为紧凑 JSON：`samples` 为 `[minute, bpm]`，并附带 min/avg/max 与各心率区间分钟数；序列过长时加大 `interval_minutes`，避免撑爆 MCP 上下文。
- 上游已有的 `sparky_get_activity_samples` 仍可用于区间 avg/max 表；教练复盘心率曲线应优先使用上述两个紧凑工具。

### 3.4 数据链路

- **穿戴同步**：服务端可连接 Google Health（`googlehealth`）、Fitbit（`fitbit`）等提供方，把睡眠、心率、HRV 等写入 SSoT。MCP 侧可用 `sparky_sync_providers` 触发同步，用 `sparky_get_integrations` / `sparky_get_synced_data` 查看状态与已同步数据。凭证只存在运行实例中，不进仓库。
- **每日备份**：后端 `backupScheduler` 按设置的 cron 调用 `performBackup`，备份目录挂载为 Compose 卷（如 `SERVER_BACKUP_PATH`）。Review 时应能验证：备份已启用、最近一次成功、保留策略生效、可用备份做一次恢复演练。根目录 `db_backup.sh` 只导出 schema，不是日常数据备份。

### 3.5 相对上游的定制扩展方向

相对上游，本 fork 的改动应保持少而集中：

1. **已合入 `main`**：紧凑逐分钟心率 MCP 只读工具 `sparky_get_workout_heart_rate` 与 `sparky_get_heart_rate_range`。
2. **进行中的方向**：MCP 可用性健康检查、自动恢复与告警。上游已有 `GET /api/health/ready`、`GET /api/ping`、Postgres `healthcheck` 与容器 `restart: always`；面向 MCP 客户端的探活、挂死进程拉起、Serve 配置丢失后的恢复与告警，属于本体系要补齐的运维能力。实现必须继续使用脱敏主机角色（self-hosted Linux server），不得把真实主机名、tailnet 或告警密钥写入公开库。
3. **后续扩展**仍应优先加 MCP 工具或主机侧运维脚本，避免改写上游核心数据模型。

---

## 4. 外部 AI Review 验收清单

Reviewer 按下列维度逐项打勾。任一项失败，即视为偏离设计意图。

### 4.1 可移植性

- [ ] 读写仍走标准 Streamable HTTP MCP（`POST /mcp`），没有改成某一家 AI 平台的私有插件协议。
- [ ] 工具名与 schema 保持通用 `sparky_*`，没有为单一客户端硬编码分支。
- [ ] 更换 MCP 客户端（例如从 Grok Bot 换到 openbot 或其他客户端）只需改连接配置，不需要迁移数据库。
- [ ] 文档与代码没有把系统描述成只能在某一个 Bot 产品内使用。

### 4.2 隐私与安全边界

- [ ] 本仓库零个人健康数据：无体测数字、伤病记录、补剂、饮食习惯、个人日程。
- [ ] 零个人标识：无邮箱、真实 Tailscale 域名或 tailnet ID、私网 IP、个人主机名、健身房名称或地点。
- [ ] 零密钥：无 `.env`、API Key、token、密码、含 Bearer 的 MCP 客户端配置。
- [ ] 个人档案只存在于私有档案库，未出现在本公开库的提交、Issue 或 PR 描述中。
- [ ] 运行中的发布端口保持仅回环（`127.0.0.1`）+ 私有 tailnet 上的 Tailscale Serve；未启用 Funnel 或公网暴露。

### 4.3 数据读写闭环

- [ ] 训练逐组可通过 `sparky_manage_exercise` 写入，并通过日记 / 进度类工具读回。
- [ ] 饮食与宏量可通过 `sparky_manage_food` 写入，并通过 `sparky_get_food_diary` / `sparky_get_nutrition_summary` 读回。
- [ ] 恢复相关数据（睡眠、HRV、同步状态）可通过 MCP 读取；需要时可通过 check-in 或 `sparky_sync_providers` 补齐。
- [ ] 逐分钟心率可通过 `sparky_get_workout_heart_rate` 与 `sparky_get_heart_rate_range` 只读获取，输出为紧凑 `[minute, bpm]` 序列。
- [ ] 上述工具已出现在运行中实例的 MCP 工具列表里（合并代码后需重启后端并刷新客户端工具列表）。

### 4.4 可靠性与可恢复性

- [ ] 存在可用的健康检查：至少包括后端就绪探针（如 `/api/health/ready`）与数据库 healthcheck；MCP 路径的可用性探测属于应具备或正在补齐的能力。
- [ ] 容器具备自动重启策略；MCP 或反代挂死后有可执行的恢复步骤，而不是只靠人工发现。
- [ ] 故障时有告警通道；告警目标与密钥只放在主机侧私有配置，不进本仓库。
- [ ] 每日数据库备份已启用，最近一次成功可验证，并且做过恢复验证（或有书面恢复步骤与最近演练记录，记录本身放在私有侧）。

### 4.5 上游可维护性

- [ ] 相对上游 SparkyFitness 的 diff 保持最小：优先新增模块（工具、服务、测试、文档），避免大面积改写上游文件。
- [ ] 心率等扩展落在独立文件（如 `heartRateTools.ts`、`heartRateSeriesService.ts`），便于持续 merge / rebase 上游。
- [ ] 没有把个人部署细节写进上游 README 或通用安装文档。
- [ ] 新增 MCP 工具同步更新了 `toolAccess.ts`、测试与 `docs/src/features/mcp-server.md`，行为可被回归测试覆盖。

---

## 5. 维护约定

- 设计意图变化时，先改本文，再改代码或部署。
- 新增公开文档、脚本或 Compose override 时，先按第 4.2 节做隐私扫描。
- 本文本身也必须保持脱敏：只写通用架构用语，例如 “self-hosted Linux server”、“private tailnet via Tailscale Serve”、“separate private profile repository”。
