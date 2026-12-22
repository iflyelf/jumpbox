# Jumpbox Helmfile 部署方案

基于 Helmfile + 本地打包的自定义 Jumpbox Chart 部署 K8s 跳板机镜像与数据库备份节点。
镜像基于 ubuntu-docker 扩展，集成 MySQL/PostgreSQL/Redis 客户端、备份工具与 K8s 运维工具，
以特权模式运行，支持多副本高可用、RBAC 跨命名空间运维、定时备份与滚动更新。

---

## 目录

- [架构概览](#架构概览)
- [组件清单](#组件清单)
- [环境要求](#环境要求)
- [项目结构](#项目结构)
- [快速部署](#快速部署)
- [配置说明](#配置说明)
- [存储设计](#存储设计)
- [安全上下文与亲和性](#安全上下文与亲和性)
- [验证部署](#验证部署)
- [备份与恢复](#备份与恢复)
- [运维操作](#运维操作)
- [Helm Chart 更新](#helm-chart-更新)
- [镜像构建](#镜像构建)

---

## 架构概览

```
        ┌──────────────────────────────────────────────────┐
        │         Jumpbox StatefulSet (2 副本)              │
        │  hostNetwork / hostPID / hostIPC / privileged     │
        │  kubectl + helm + helmfile + ansible + 数据库客户端  │
        └───────────────┬───────────────────┬──────────────┘
                        │                   │
             ┌──────────▼─────────┐  ┌──────▼──────────────┐
             │  宿主机 /data (rw)  │  │ 宿主机 /var/log (ro) │
             │  备份目录与物理数据   │  │ /host/var/log        │
             └──────────┬─────────┘  └─────────────────────┘
                        │
        ┌───────────────▼──────────────────────────────────┐
        │        CronJob jumpbox-backup (每日 02:00)          │
        │  逻辑备份 mysqldump/pg_dump/redis --rdb             │
        │  物理备份 xtrabackup/pgbackrest（可选）              │
        └───────────────┬──────────────────────────────────┘
                        │ 连接集群内数据库服务
      ┌─────────────────┼─────────────────────────┐
      ▼                 ▼                         ▼
mysql-cluster-primary  pg-cluster-primary      redis-cluster
(MySQL 8.4 MGR)        (PG 18 Patroni)        (Redis Cluster)
```

- **多副本高可用**：StatefulSet 默认 2 副本，硬性节点亲和 `application/jumpbox=true` + 硬性 Pod 反亲和，分散到不同节点
- **滚动更新**：StatefulSet `updateStrategy: RollingUpdate` + `podManagementPolicy: OrderedReady`，逐 Pod 替换，支持 `partition` 分批灰度
- **特权运维容器**：`privileged: true`、hostNetwork/hostPID/hostIPC，内置 `kubectl/helm/helmfile/ansible` 及数据库客户端/备份工具
- **RBAC**：默认创建 ClusterRole（节点/Pod 跨命名空间运维权限），可通过 `JUMPBOX_RBAC_CLUSTER_ADMIN=true` 开启等价 cluster-admin
- **定时备份**：CronJob 支持 `logical` / `physical` / `both` 三种模式，自动清理过期备份；CronJob 设置 `ttlSecondsAfterFinished: 3600` 自动清理历史 Job/Pod，备份脚本通过 `EXIT trap` 保证失败时也清理过期备份
- **凭证安全**：支持 `existingSecret`（生产推荐）或 `auth.password`（测试）两种方式；支持环境变量覆盖全部参数
- **宿主机挂载**：挂载 `/data`（读写，备份目标与物理备份数据目录）与 `/var/log`（只读，路径 `/host/var/log`）

---

## 组件清单

| 组件 | 版本 | 副本数 | 说明 |
| --- | --- | --- | --- |
| jumpbox | 华为云 SWR 自定义镜像 `swr.cn-east-3.myhuaweicloud.com/iflyelf/jumpbox:latest` | 2（可配） | 跳板机 StatefulSet + Service + RBAC + Secret/ConfigMap |
| jumpbox-backup | 同镜像 | CronJob | 定时逻辑/物理备份与过期清理 |
| namespace-init / cephfs-pv | - | - | 本项目使用宿主机挂载（hostPath），无需 CephFS PV |

---

## 环境要求

- Kubernetes 1.27+（CronJob `timeZone` 需要 1.27+ 稳定）
- Helm 3.x、Helmfile 0.160+
- 至少 `replicaCount` 个带 `application/jumpbox=true` 标签的 Linux 节点（默认 2 个节点，Pod 反亲和为硬性要求）
- 目标数据库集群（MySQL/PostgreSQL/Redis）已就绪且网络可达
- 工具：`kubectl`、`helm`、`helmfile`、`curl`、`python3`、`pyyaml`

---

## 项目结构

```text
jumpbox/
├── helmfile.yaml.gotmpl            # Helmfile 主配置（多环境环境变量）
├── values/
│   ├── _base.yaml.gotmpl           # 公共配置变量（全部支持环境变量覆盖）
│   └── jumpbox.yaml.gotmpl         # 主 Chart values（由 _base 渲染）
├── charts/
│   └── jumpbox-1.1.0.tgz           # 本地打包的自定义 Chart
├── templates/
│   └── jumpbox/                    # 自定义 Chart 源码（Chart.yaml / values.yaml / templates）
│       ├── values.yaml
│       └── templates/
│           ├── statefulset.yaml
│           ├── service.yaml
│           ├── serviceaccount.yaml
│           ├── rbac.yaml
│           ├── secret.yaml
│           ├── configmap-scripts.yaml
│           ├── cronjob-backup.yaml
│           └── NOTES.txt
├── docker-image/                   # 跳板机镜像构建
│   ├── Dockerfile
│   ├── README.md
│   └── scripts/                    # backup-all/mysql/postgres/redis.sh、db-connect.sh
├── .github/workflows/
│   └── docker-publish.yml          # 多架构镜像构建并推送 DockerHub
├── update-charts.sh                # Chart 更新/重新打包脚本
└── README.md
```

### 配置架构说明

> 公共可变配置集中在 `values/_base.yaml.gotmpl`，环境差异在 `helmfile.yaml.gotmpl` 的
> `environments.<env>.values` 中覆盖，`values/jumpbox.yaml.gotmpl` 中无硬编码。

---

## 快速部署

### 第 1 步：为目标节点打标签

多副本需要通过 Pod 反亲和分散部署，请给 **≥ 副本数** 个节点打标签：

```bash
kubectl label node <node-1> <node-2> application/jumpbox=true
kubectl get nodes -l application/jumpbox=true
```

> 若只打了 1 个节点标签但副本数为 2，第二个 Pod 会因硬性反亲和性一直 Pending。

### 第 2 步：（生产推荐）创建数据库凭证 Secret

```bash
kubectl create namespace jumpbox --dry-run=client -o yaml | kubectl apply -f -
kubectl create secret generic jumpbox-db-secret -n jumpbox \
  --from-literal=mysql-password='<MySQL密码>' \
  --from-literal=postgres-password='<PG密码>' \
  --from-literal=redis-password='<Redis密码>'
```

然后在部署时通过环境变量引用 `existingSecret`：

```bash
export JUMPBOX_MYSQL_EXISTING_SECRET=jumpbox-db-secret
export JUMPBOX_PG_EXISTING_SECRET=jumpbox-db-secret
export JUMPBOX_REDIS_EXISTING_SECRET=jumpbox-db-secret
```

> 测试/开发环境可直接通过 `JUMPBOX_MYSQL_PASSWORD` 等变量传入明文，由 Chart 生成内部 Secret；
> 默认值已对齐当前 MySQL/PostgreSQL/Redis 集群服务地址与密码，生产环境请务必覆盖。

### 第 3 步：执行部署

```bash
# 预览
helmfile -f helmfile.yaml.gotmpl diff

# 默认环境（生产配置）
helmfile -f helmfile.yaml.gotmpl sync

# 指定环境
helmfile -f helmfile.yaml.gotmpl -e dev sync
helmfile -f helmfile.yaml.gotmpl -e staging sync
helmfile -f helmfile.yaml.gotmpl -e prod sync
```

多环境说明：

| 环境 | 命名空间 | 副本数 | 资源配置 | 定时备份 |
| --- | --- | --- | --- | --- |
| default / prod | jumpbox | 2 | 4C/8Gi | 开启（每日 02:00） |
| dev | jumpbox-dev | 1 | 1C/2Gi（limit 2C/4Gi） | 关闭 |
| staging | jumpbox-staging | 1 | 标准 | 开启 |

---

## 配置说明

### 配置变量参考

`values/_base.yaml.gotmpl` 核心变量（全部支持环境变量覆盖）：

| 变量名 | 默认值 | 对应环境变量 | 说明 |
| --- | --- | --- | --- |
| `namespace` | `jumpbox` | `JUMPBOX_NAMESPACE` | 命名空间 |
| `environment` | `production` | `JUMPBOX_ENVIRONMENT` | 环境标识 |
| `releaseName` | `jumpbox` | `JUMPBOX_RELEASE_NAME` | Release 名称 |
| `chartVersion` | `1.1.0` | `JUMPBOX_CHART_VERSION` | 本地 Chart 版本 |
| `replicaCount` | `2` | `JUMPBOX_REPLICAS` | 副本数 |
| `imageRegistry` / `imageRepository` | `swr.cn-east-3.myhuaweicloud.com/iflyelf` / `jumpbox` | `JUMPBOX_IMAGE_REGISTRY` / `JUMPBOX_IMAGE_REPOSITORY` | 华为云 SWR 镜像仓库/镜像名 |
| `imageTag` | `latest` | `JUMPBOX_IMAGE_TAG` | 镜像标签 |
| `imagePullPolicy` | `Always` | `JUMPBOX_IMAGE_PULL_POLICY` | 拉取策略 |
| `resourcesRequestsCpu` 等 | `4` / `8Gi` / `4` / `8Gi` | `JUMPBOX_REQUESTS_CPU` 等 | 资源规格 |
| `hostIPC` / `hostNetwork` / `hostPID` | `true` | `JUMPBOX_HOST_IPC` / `JUMPBOX_HOST_NETWORK` / `JUMPBOX_HOST_PID` | 宿主机命名空间 |
| `nodeLabelKey` / `nodeLabelValue` | `application/jumpbox` / `true` | `JUMPBOX_NODE_LABEL_*` | 节点亲和标签 |
| `serviceType` / `servicePort` | `ClusterIP` / `22` | `JUMPBOX_SERVICE_TYPE` / `JUMPBOX_SERVICE_PORT` | Service 配置 |
| `rbacCreate` / `rbacScope` / `rbacClusterAdmin` | `true` / `cluster` / `false` | `JUMPBOX_RBAC_*` | RBAC 权限配置 |
| `updateStrategyType` | `RollingUpdate` | `JUMPBOX_UPDATE_STRATEGY` | StatefulSet 更新策略 |
| `rollingUpdatePartition` | `0` | `JUMPBOX_ROLLING_PARTITION` | 滚动更新分区（灰度分批） |
| `podManagementPolicy` | `OrderedReady` | `JUMPBOX_POD_MANAGEMENT_POLICY` | Pod 管理策略 |
| `hostDataPath` / `hostDataMountPath` | `/data` / `/data` | `JUMPBOX_HOST_DATA_*` | 宿主机数据目录挂载 |
| `hostLogPath` / `hostLogMountPath` | `/var/log` / `/host/var/log` | `JUMPBOX_HOST_LOG_*` | 宿主机日志目录挂载（只读） |
| `mysqlEnabled` / `mysqlHost` / `mysqlPort` | `true` / `mysql-cluster-primary.mysql.svc.cluster.local` / `3306` | `JUMPBOX_MYSQL_ENABLED` / `JUMPBOX_MYSQL_HOST` / `JUMPBOX_MYSQL_PORT` | MySQL 连接 |
| `mysqlUser` / `mysqlPassword` | `root` / `ysyh!9Sky` | `JUMPBOX_MYSQL_USER` / `JUMPBOX_MYSQL_PASSWORD` | MySQL 凭证（测试） |
| `mysqlDatabase` | 空（备份所有非系统库） | `JUMPBOX_MYSQL_DATABASE` | MySQL 逻辑备份目标库（如 `autosys`） |
| `mysqlExistingSecret` / `mysqlExistingSecretPasswordKey` | 空 / `mysql-password` | `JUMPBOX_MYSQL_EXISTING_SECRET` / `JUMPBOX_MYSQL_SECRET_KEY` | MySQL existingSecret（生产推荐） |
| `mysqlDatadir` | `/data/mysql/data` | `JUMPBOX_MYSQL_DATADIR` | MySQL 物理备份数据目录 |
| `postgresHost` / `postgresPort` | `pg-cluster-primary.postgres.svc.cluster.local` / `5432` | `JUMPBOX_PG_HOST` / `JUMPBOX_PG_PORT` | PostgreSQL 连接 |
| `postgresUser` / `postgresPassword` / `postgresDatabase` | `postgres` / `ysyh!9Sky` / `postgres` | `JUMPBOX_PG_USER` / `JUMPBOX_PG_PASSWORD` / `JUMPBOX_PG_DATABASE` | PostgreSQL 凭证/库 |
| `postgresExistingSecret` / `postgresExistingSecretPasswordKey` | 空 / `postgres-password` | `JUMPBOX_PG_EXISTING_SECRET` / `JUMPBOX_PG_SECRET_KEY` | PostgreSQL existingSecret |
| `postgresDatadir` / `pgbackrestStanza` | `/data/postgres/data` / `pgcluster` | `JUMPBOX_PG_DATADIR` / `JUMPBOX_PGBACKREST_STANZA` | PG 物理备份/仓库 stanza |
| `redisHost` / `redisPort` | `redis-cluster.redis.svc.cluster.local` / `6379` | `JUMPBOX_REDIS_HOST` / `JUMPBOX_REDIS_PORT` | Redis 连接 |
| `redisPassword` | `ysyh!9SKy` | `JUMPBOX_REDIS_PASSWORD` | Redis 密码（测试） |
| `redisExistingSecret` / `redisExistingSecretPasswordKey` | 空 / `redis-password` | `JUMPBOX_REDIS_EXISTING_SECRET` / `JUMPBOX_REDIS_SECRET_KEY` | Redis existingSecret |
| `backupEnabled` / `backupMode` | `true` / `logical` | `JUMPBOX_BACKUP_ENABLED` / `JUMPBOX_BACKUP_MODE` | 备份开关/模式（logical/physical/both） |
| `backupSchedule` / `backupTimeZone` | `0 2 * * *` / `Asia/Shanghai` | `JUMPBOX_BACKUP_SCHEDULE` / `JUMPBOX_BACKUP_TIME_ZONE` | 备份计划/时区 |
| `backupRetentionDays` / `backupTargetPath` | `7` / `/data/backups` | `JUMPBOX_BACKUP_RETENTION_DAYS` / `JUMPBOX_BACKUP_TARGET_PATH` | 备份保留天数/目录 |
| `backupConcurrencyPolicy` | `Forbid` | `JUMPBOX_BACKUP_CONCURRENCY_POLICY` | 备份并发策略 |

### 环境变量覆盖示例

```bash
export JUMPBOX_REPLICAS=3
export JUMPBOX_IMAGE_TAG=v1.2.0
export JUMPBOX_BACKUP_MODE=both
export JUMPBOX_BACKUP_SCHEDULE='30 3 * * *'
export JUMPBOX_RBAC_CLUSTER_ADMIN=true
helmfile -f helmfile.yaml.gotmpl diff
helmfile -f helmfile.yaml.gotmpl sync
```

---

## 存储设计

- **宿主机 `/data`**：读写挂载到容器 `/data`（`DirectoryOrCreate`），用于存放：
  - 逻辑备份输出：`<backupTargetPath>/<db>/<timestamp>/`
  - 物理备份数据目录：`mysqlDatadir`、`postgresDatadir`、`redisDatadir`（按需挂载宿主机路径）
- **宿主机 `/var/log`**：只读挂载到 `/host/var/log`，避免覆盖容器自身日志目录
- 可通过 `JUMPBOX_HOST_DATA_PATH` / `JUMPBOX_HOST_LOG_PATH` 等环境变量调整宿主机 mount 路径

---

## 安全上下文与亲和性

- **特权运行**：容器 `privileged: true`、`runAsUser: 0`、`allowPrivilegeEscalation: true`，满足跳板机运维/物理备份需求
- **AppArmor**：Pod `securityContext.appArmorProfile.type: Unconfined`（跳板机与备份 CronJob 同步设置），规避 Ubuntu kernel 7.0.0-42+ AppArmor 叠加 profile 拦截进程信号；原有 seccomp 配置保持不变
- **节点亲和（硬性）**：`application/jumpbox=true`（可通过 `JUMPBOX_NODE_LABEL_KEY/VALUE` 调整）
- **Pod 反亲和（硬性）**：多副本按 `kubernetes.io/hostname` 分散调度
- **备份 CronJob 亲和**：仅使用节点亲和，不继承跳板机 Pod 反亲和，避免备份 Job 与 jumpbox Pod 互斥导致 Pending
- **RBAC**：默认 ClusterRole 授予节点/Pod 等跨命名空间运维权限；`JUMPBOX_RBAC_CLUSTER_ADMIN=true` 切换为 cluster-admin 等价权限

---

## 验证部署

### 检查资源

```bash
kubectl get pods -n jumpbox -o wide
kubectl get svc -n jumpbox
kubectl get cronjob -n jumpbox
kubectl get clusterrole clusterrolebinding -l app.kubernetes.io/instance=jumpbox 2>/dev/null | head
kubectl rollout status statefulset/jumpbox -n jumpbox
```

### 进入跳板机验证工具与权限

```bash
# 进入 Pod
kubectl exec -it -n jumpbox jumpbox-0 -- bash

# 容器内验证
kubectl get nodes
helm version --short
helmfile --version
mysql --version
psql --version
redis-cli --version
xtrabackup --version
pgbackrest version
ls -lh /data /host/var/log
```

### 测试数据库连接

```bash
kubectl exec -it -n jumpbox jumpbox-0 -- /opt/jumpbox/scripts/db-connect.sh --help
# 或直接使用环境变量连接
kubectl exec -n jumpbox jumpbox-0 -- bash -c 'mysql -h "$MYSQL_HOST" -P"$MYSQL_PORT" -u"$MYSQL_USER" -p"$MYSQL_PASSWORD" -e "SELECT 1"'
```

### 手动触发备份

```bash
kubectl create job -n jumpbox --from=cronjob/jumpbox-backup manual-backup-$(date +%s)
kubectl logs -n jumpbox -l job-name=manual-backup-... -f
```

---

## 备份与恢复

- **备份模式**（`JUMPBOX_BACKUP_MODE`）：
  - `logical`：`mysqldump` / `pg_dump` / `redis-cli --rdb`（按库输出明文 `.sql`，文件位于 `<backupTargetPath>/<db>/<timestamp>/<database>_<YYYY-MM-DD_HHMMSS>.sql`）
  - `physical`：`xtrabackup` / `pgbackrest`（需将数据库物理数据目录挂载到 `datadir` 对应路径）
  - `both`：逻辑 + 物理
- **默认计划**：每日 02:00（Asia/Shanghai），备份目录 `<backupTargetPath>`（默认 `/data/backups`，位于宿主机 `/data` 挂载卷）
- **清理策略**：按 `backupRetentionDays`（默认 7 天）自动清理过期备份
- **手动备份**：

```bash
kubectl create job -n jumpbox --from=cronjob/jumpbox-backup manual-backup-$(date +%s)
```

- **恢复步骤**：
  - 逻辑备份：将备份文件拷贝至目标数据库或用客户端导入（MySQL：`mysql < dump.sql`；PG：`psql -f dump.sql`）
  - 物理备份：按各集群 README 的恢复流程（MySQL：`xtrabackup --copy-back`；PG：`pgbackrest restore`）恢复对应数据目录后重启数据库 Pod

> 备份脚本位于镜像 `/opt/jumpbox/scripts/`（源码见 `docker-image/scripts/`），可单独执行
> `backup-all.sh` / `backup-mysql.sh` / `backup-postgres.sh` / `backup-redis.sh`。

### 逻辑备份命令模板

PostgreSQL（按库生成明文 SQL，目标库可通过 `JUMPBOX_PG_DATABASE=autosys` 指定）：

```bash
pg_dump --host=127.0.0.1 --port=5432 --username=postgres --dbname=autosys \
  --column-inserts --clean --if-exists --create --no-owner --no-privileges \
  --file=/tmp/autosys_$(date +%F_%H%M%S).sql
```

MySQL（使用 `/root/.db_backup.cnf`，不存在时脚本根据 `MYSQL_*` 环境变量自动生成并设置 `0600`；目标库可通过 `JUMPBOX_MYSQL_DATABASE=autosys` 指定）：

```bash
mysqldump --defaults-extra-file=/root/.db_backup.cnf \
  --single-transaction --quick --skip-lock-tables \
  --routines --events --triggers --hex-blob --no-tablespaces \
  --default-character-set=utf8mb4 --set-gtid-purged=OFF \
  autosys > /tmp/autosys_$(date +%F_%H%M%S).sql
```

- PostgreSQL：`PG_DATABASE=postgres`（默认）时备份所有非模板库（不含 `postgres`）；设为其他库（如 `autosys`）或设置 `PG_BACKUP_DATABASES=autosys,...` 时只备份指定库。
- MySQL：`MYSQL_DATABASE` 为空时备份所有非系统库；设置 `MYSQL_DATABASE=autosys` 时只备份指定库。

---

## 运维操作

### 一、安装部署

```bash
helmfile -f helmfile.yaml.gotmpl diff
helmfile -f helmfile.yaml.gotmpl sync
```

### 二、更新维护

#### 2.1 滚动更新（镜像 / 配置）

1. 修改 `values/_base.yaml.gotmpl` 或通过环境变量覆盖镜像标签/配置；
2. 先预览再同步：

```bash
export JUMPBOX_IMAGE_TAG=v1.2.0
helmfile -f helmfile.yaml.gotmpl diff
helmfile -f helmfile.yaml.gotmpl sync
```

3. 观察滚动更新（StatefulSet `RollingUpdate`，逐 Pod 替换，`OrderedReady`）：

```bash
kubectl rollout status statefulset/jumpbox -n jumpbox --timeout=10m
kubectl get pods -n jumpbox -w
```

4. 如需分批灰度发布，可设置分区：

```bash
export JUMPBOX_ROLLING_PARTITION=1   # 仅先更新序号 >= 1 的 Pod
helmfile -f helmfile.yaml.gotmpl sync
```

#### 2.2 扩缩容

```bash
export JUMPBOX_REPLICAS=3
# 确保至少有 3 个节点已打 application/jumpbox=true 标签
helmfile -f helmfile.yaml.gotmpl diff
helmfile -f helmfile.yaml.gotmpl sync
```

#### 2.3 修改数据库连接 / 凭证

```bash
export JUMPBOX_MYSQL_HOST='...'
export JUMPBOX_PG_HOST='...'
export JUMPBOX_REDIS_HOST='...'
helmfile -f helmfile.yaml.gotmpl diff
helmfile -f helmfile.yaml.gotmpl sync
```

### 三、卸载清理

```bash
# 卸载所有 release（全局 cleanup hook 会自动强制清理残留资源与命名空间）
helmfile -f helmfile.yaml.gotmpl destroy --cascade foreground --deleteTimeout 60

# 如仍需手动兜底清理（正常 destroy 已自动完成）：
# kubectl delete namespace jumpbox --ignore-not-found
# 如需清理宿主机备份数据（谨慎）：
# rm -rf /data/backups
```

> **自动清理说明**：`helmfile destroy` 完成后全局 `cleanup` hook 会自动删除本项目相关资源与命名空间；
> 仅执行局部 destroy（如 `helmfile -l ... destroy`）时会跳过自动清理，避免误删仍在运行的资源。

> 宿主机 `/data` 上的备份数据不会随卸载删除，如需清理请手动执行（见上方注释）。


---

## Helm Chart 更新

主 Chart `jumpbox` 为本地自定义 Chart（源码位于 `templates/jumpbox/`），
版本号由 `values/_base.yaml.gotmpl` 的 `chartVersion`（环境变量 `JUMPBOX_CHART_VERSION`）管理。

### 方式一：自动更新脚本（推荐）

```bash
# 重新打包本地 Chart 并校验版本
bash update-charts.sh

# 指定新 Chart 版本（更新 Chart.yaml 与 _base 版本并重新打包）
bash update-charts.sh --version 1.1.1

# 仅预览 / 保留旧版本
bash update-charts.sh --dry-run
bash update-charts.sh --version 1.1.1 --keep-old
```

### 方式二：手动更新

```bash
helm package templates/jumpbox -d charts/
# 同步 values/_base.yaml.gotmpl 中的 chartVersion 为 Chart.yaml 版本
helmfile -f helmfile.yaml.gotmpl diff
helmfile -f helmfile.yaml.gotmpl sync
```

### 方式三：下载指定版本 Chart 包（可配合代理加速）

```bash
# 自动脚本从 URL 下载（默认经 https://down.xiaonuo.live?url= 代理，失败回退直连）
bash update-charts.sh --from-url "https://example.com/jumpbox-1.1.1.tgz"

# 手动下载示例
curl -fSL "https://down.xiaonuo.live?url=https://example.com/jumpbox-1.1.1.tgz" \
  -o charts/jumpbox-1.1.1.tgz
# 同步 chartVersion 后执行 helmfile diff/sync
```

---

## 镜像构建

镜像通过 GitHub Actions 自动构建并**同时推送 DockerHub 与华为云 SWR**（多架构 `linux/amd64,linux/arm64`）：
- 工作流：`.github/workflows/docker-publish.yml`（原生 amd64/arm64 runner 并行构建 + manifest 合并，不使用 QEMU）
- 版本自动更新：`.github/workflows/update-version.yml`（每日通过 GitHub API / stable 通道同步 kubectl、helm、helmfile、helm-diff 版本）
- 推送镜像：`iflyelf/jumpbox:latest`、`swr.cn-east-3.myhuaweicloud.com/iflyelf/jumpbox:latest`（默认部署镜像）
- 需在仓库配置 Secrets：`DOCKER_USERNAME`、`DOCKER_PASSWORD`、`SWR_USERNAME`、`SWR_PASSWORD`、`SWR_AK`、`SWR_SK`

Dockerfile 采用多阶段构建：`builder = iflyelf/ubuntu:latest`（复用预装 Go/Node/Python/PKG_DEPS），
`runtime = iflyelf/ubuntu:lite`（仅拷贝构建产物 + 按需安装数据库客户端/备份工具/Ansible 等运行依赖）。
详细说明见 `docker-image/README.md`。

> 镜像内置脚本：`backup-all.sh`、`backup-mysql.sh`、`backup-postgres.sh`、`backup-redis.sh`、`db-connect.sh`；
> 工具版本与目标集群对齐：MySQL 8.4（Percona）、PostgreSQL 18、Redis 8.2，以及 `kubectl`、`helm`、`helmfile`、`ansible`。

### 安装/更新行为说明

- 各 release 默认 `wait: false`：`helmfile sync` 提交资源后立即返回，**不会等待镜像下载与 Pod Ready**；
  可使用 `kubectl get pods -n jumpbox -w` 或 `kubectl rollout status` 观察实际启动状态。
- 默认镜像拉取策略为 `IfNotPresent`（优先使用节点已有镜像，避免重复拉取）；如需强制重新拉取可设置对应 `*_IMAGE_PULL_POLICY=Always`。
- **亲和性**：所有工作负载（含 router、Consul ops/restore/sync、CronJob、Job 等）均强制使用节点亲和性 `nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution` 调度到项目标注节点；多副本组件使用硬性 Pod 反亲和性分散到不同节点，不会落到未标注节点。
- **自动清理**：`helmfile destroy` 完成后由全局 `cleanup` hook 自动强制清理 PVC、PV（含 finalizer）与命名空间，不再依赖手工 `kubectl delete --force --grace-period=0`。
> 宿主机 `/data` 上的备份数据不会随卸载删除，如需清理请手动执行（见上方注释）。
