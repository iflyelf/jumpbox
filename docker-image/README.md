# Jumpbox 镜像

基于 [ubuntu-docker](https://github.com/iflyelf/ubuntu-docker) 模板扩展，采用**多阶段构建**：
- 构建阶段（builder）：`iflyelf/ubuntu:latest`（已预装 Go / Node / Python 与完整 `PKG_DEPS` 工具链，不再重装庞大基础依赖）
- 运行阶段（runtime）：`iflyelf/ubuntu:lite`（仅拷贝构建产物，并按需补充运行依赖，镜像更小）

集成数据库客户端、备份工具、K8s/GitOps 运维工具与 Ansible，用作集群内的运维跳板机与数据库备份节点。

## 已安装组件（runtime）

### 数据库客户端
- `mysql-client-core`（MySQL 8.4）
- `postgresql-client-18`
- `redis-tools`（Ubuntu 官方源）

### 备份工具
- `percona-xtrabackup-84`（MySQL 物理备份）
- `percona-pgbackrest`（PostgreSQL 物理备份）
- `mydumper`（MySQL 并行逻辑备份）

### K8s / GitOps 工具（构建时按 ARG 版本下载，自动跟随最新稳定版）
- `kubectl`
- `helm`（含 helm-diff 插件）
- `helmfile`

### 运维工具
- `ansible`（builder 阶段在 `/opt/ansible` venv 中 pip 安装最新版，runtime 拷贝 venv）
- `sshpass`、`openssh-client`
- ubuntu:lite 基础工具（zsh、vim、git、jq、curl、wget、rsync、socat、tcpdump 等）

## 内置脚本

均已软链到 PATH：

| 命令 | 说明 |
|------|------|
| `db-connect [mysql\|postgres\|redis\|info]` | 交互式连接数据库 |
| `backup-mysql` | MySQL 备份 |
| `backup-postgres` | PostgreSQL 备份 |
| `backup-redis` | Redis 备份 |
| `backup-all` | 统一备份调度 |

脚本通过环境变量读取连接信息（`MYSQL_HOST`、`PG_HOST`、`REDIS_HOST` 等），由 Helm Chart 注入。

逻辑备份说明：
- `backup-postgres` 使用 `pg_dump --column-inserts --clean --if-exists --create --no-owner --no-privileges` 按库生成明文 `.sql`，输出到 `${BACKUP_BASE_DIR}/${TIMESTAMP}/<database>_<YYYY-MM-DD_HHMMSS>.sql`；可用 `PG_DATABASE` 或 `PG_BACKUP_DATABASES` 指定库。
- `backup-mysql` 使用 `mysqldump --defaults-extra-file=/root/.db_backup.cnf --single-transaction --quick --skip-lock-tables --routines --events --triggers --hex-blob --no-tablespaces --default-character-set=utf8mb4 --set-gtid-purged=OFF` 按库生成明文 `.sql`；`/root/.db_backup.cnf` 不存在时会根据 `MYSQL_HOST/MYSQL_PORT/MYSQL_USER/MYSQL_PASSWORD` 自动生成（权限 0600）；可用 `MYSQL_DATABASE` 指定库。

## 构建参数

| ARG | 默认 | 说明 |
|-----|------|------|
| `BUILDER_IMAGE` | `iflyelf/ubuntu:latest` | 构建阶段基础镜像 |
| `RUNTIME_IMAGE` | `iflyelf/ubuntu:lite` | 运行阶段基础镜像 |
| `MYSQL_PXB_MAJOR` | `84` | xtrabackup / MySQL 客户端主版本 |
| `PG_MAJOR` | `18` | PostgreSQL 客户端主版本 |
| `KUBECTL_VERSION` | `1.38.0` | kubectl 版本 |
| `HELM_VERSION` | `4.3.3` | Helm 版本 |
| `HELMFILE_VERSION` | `1.9.0` | Helmfile 版本 |
| `HELM_DIFF_VERSION` | `3.15.16` | helm-diff 插件版本 |
| `TZ` | `Asia/Shanghai` | 时区 |
| `LANG` | `zh_CN.UTF-8` | 语言 |

> 本地构建仅用于调试；正式镜像请使用 GitHub Actions 构建（见下文）。

## 构建加速优化

- builder 阶段不执行 `apt-get update` / `percona-release setup`，直接提取 Percona keyring 并生成 HTTPS APT 源
- Percona 源固定使用 HTTPS，避免 HTTP CDN 卡死
- `kubectl` / `helm` / `helmfile` / `helm-diff` 并行下载
- Ansible venv 使用 `pip --no-compile` 跳过字节码编译
- GitHub Actions 启用 `type=gha` 层缓存（`cache-from` / `cache-to`，按架构隔离）

## 自动构建（GitHub Actions）

仓库 workflows：
- `.github/workflows/docker-publish.yml`：**DockerHub + 华为云 SWR 同时推送多架构镜像**
  - 触发条件：修改 `docker-image/Dockerfile` / `docker-image/scripts/**`、手动触发、每日定时（跟进 apt 源客户端/备份工具更新）、Star
  - **不使用 QEMU**：`amd64`（`ubuntu-latest`）与 `arm64`（`ubuntu-24.04-arm`）原生 runner 并行构建，各自推送单架构标签，最后 `merge` 作业用 `docker manifest` 合并为多架构清单
  - 推送目标：
    - DockerHub：`iflyelf/jumpbox:latest`
    - 华为云 SWR：`swr.cn-east-3.myhuaweicloud.com/iflyelf/jumpbox:latest`（推送后调用 SWR API 设为公开）
  - 同一分支并发控制：自动取消旧构建（`concurrency`）
- `.github/workflows/update-version.yml`：每日定时通过 GitHub API / 官方 stable 通道同步 `KUBECTL_VERSION`、`HELM_VERSION`、`HELMFILE_VERSION`、`HELM_DIFF_VERSION`，有更新时自动提交并 `[skip ci]`

需在仓库配置 Secrets：

| Secret | 说明 |
|--------|------|
| `DOCKER_USERNAME` / `DOCKER_PASSWORD` | DockerHub 登录凭据与命名空间 |
| `SWR_USERNAME` / `SWR_PASSWORD` | 华为云 SWR 登录凭据（`区域@AK` / 登录密钥） |
| `SWR_AK` / `SWR_SK` | 华为云账号 AK/SK（用于将 SWR 镜像仓库设为公开，可选） |

本地构建示例（可选）：

```bash
cd docker-image
docker build -t iflyelf/jumpbox:latest .
docker build --build-arg PG_MAJOR=18 -t iflyelf/jumpbox:pg18 .
```
