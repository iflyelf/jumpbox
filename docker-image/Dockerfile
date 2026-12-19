#############################################################################
#  iflyelf/jumpbox (K8s 跳板机 + 数据库运维/备份工具) 多阶段构建
#   - builder(构建阶段) = iflyelf/ubuntu:latest
#       已预装 Go / Node / Python / 完整工具链与 PKG_DEPS，不再重装庞大依赖列表；
#       在此生成 apt 源/密钥、构建 Ansible venv、下载 kubectl/helm/helmfile 与 helm-diff 插件
#   - runtime(运行阶段) = iflyelf/ubuntu:lite
#       仅拷贝构建产物，按需 apt 安装数据库客户端/备份工具/Python 等运行依赖
#############################################################################

# ==================== 全局参数 ====================
ARG BUILDER_IMAGE=iflyelf/ubuntu:latest
ARG RUNTIME_IMAGE=iflyelf/ubuntu:lite

# MySQL: 匹配 Percona Server 8.4.x
ARG MYSQL_PXB_MAJOR=84
# PostgreSQL: 匹配 PG 18.x
ARG PG_MAJOR=18
# K8s / GitOps 工具版本（由 scripts/update-version.sh 自动同步最新稳定版）
ARG KUBECTL_VERSION=1.38.0
ARG HELM_VERSION=4.3.3
ARG HELMFILE_VERSION=1.9.0
ARG HELM_DIFF_VERSION=3.15.16
# 镜像版本
ARG TZ=Asia/Shanghai
ARG LANG=zh_CN.UTF-8

####################################################################
#                     构建阶段 (builder)                            #
####################################################################
FROM ${BUILDER_IMAGE} AS builder

LABEL org.opencontainers.image.authors="iflyelf" \
      org.opencontainers.image.vendor="iflyelf" \
      org.opencontainers.image.description="Jumpbox builder stage"

# buildx 自动注入的目标架构
ARG TARGETARCH
ARG TARGETVARIANT

ARG TZ
ARG LANG
ARG DEBIAN_FRONTEND=noninteractive
ARG MYSQL_PXB_MAJOR
ARG PG_MAJOR
ARG KUBECTL_VERSION
ARG HELM_VERSION
ARG HELMFILE_VERSION
ARG HELM_DIFF_VERSION

ENV TZ=$TZ \
    LANG=$LANG \
    DEBIAN_FRONTEND=$DEBIAN_FRONTEND \
    MYSQL_PXB_MAJOR=$MYSQL_PXB_MAJOR \
    PG_MAJOR=$PG_MAJOR

# ***** 1. 生成 APT 源与签名密钥（供 runtime 阶段使用）*****
# 混合 codename 策略（沿用历史可用源）：
#   - PGDG / Redis: noble（无 resolute）
#   - Percona ppg-${PG_MAJOR}: resolute（percona-pgbackrest 依赖 libxml2-16）
#   - Percona tools: noble（resolute 仓库为空，无 xtrabackup）
RUN set -eux && \
    mkdir -p /out/apt/keyrings /out/apt/sources && \
    apt-get update -qqy && \
    DEBIAN_FRONTEND=noninteractive apt-get install -qqy --no-install-recommends \
        lsb-release gnupg2 ca-certificates wget curl && \
    STABLE_CODENAME="noble" && \
    # --- PostgreSQL 官方 PGDG 源 ---
    wget -q --no-check-certificate -O /out/apt/keyrings/pgdg-archive-keyring.asc \
        https://www.postgresql.org/media/keys/ACCC4CF8.asc && \
    echo "deb [signed-by=/usr/share/keyrings/pgdg-archive-keyring.asc] https://apt.postgresql.org/pub/repos/apt ${STABLE_CODENAME}-pgdg main" \
        > /out/apt/sources/pgdg.list && \
    # --- Percona 源 (ppg resolute / tools noble) ---
    wget -q --no-check-certificate https://repo.percona.com/apt/percona-release_latest.generic_all.deb \
        -O /tmp/percona-release.deb && \
    dpkg -i /tmp/percona-release.deb && rm -f /tmp/percona-release.deb && \
    percona-release setup ppg-${PG_MAJOR} && \
    percona-release enable tools release && \
    for f in /etc/apt/sources.list.d/percona-tools*.list; do \
        [ -f "$f" ] && sed -i "s/$(lsb_release -cs)/${STABLE_CODENAME}/g" "$f" ; \
    done && \
    cp /usr/share/keyrings/percona-keyring.gpg /out/apt/keyrings/ && \
    cp /etc/apt/sources.list.d/percona-*.list /out/apt/sources/ && \
    # --- Redis 客户端源 (redis.io 官方) ---
    curl -fsSL https://packages.redis.io/gpg | gpg --dearmor -o /out/apt/keyrings/redis-archive-keyring.gpg && \
    chmod 644 /out/apt/keyrings/redis-archive-keyring.gpg && \
    echo "deb [signed-by=/usr/share/keyrings/redis-archive-keyring.gpg] https://packages.redis.io/deb ${STABLE_CODENAME} main" \
        > /out/apt/sources/redis.list && \
    rm -rf /var/lib/apt/lists/* /tmp/*

# ***** 2. 构建 Ansible 虚拟环境（运行阶段直接拷贝）*****
RUN set -eux && \
    apt-get update -qqy && \
    DEBIAN_FRONTEND=noninteractive apt-get install -qqy --no-install-recommends python3-venv && \
    python3 -m venv /opt/ansible && \
    /opt/ansible/bin/pip install --no-cache-dir --upgrade pip && \
    /opt/ansible/bin/pip install --no-cache-dir ansible && \
    mkdir -pv /etc/ansible /root/.pip && \
    printf '%s\n' \
      '[defaults]' \
      'gathering = smart' \
      'gather_timeout = 10' \
      'forks=30' \
      'host_key_checking = False' \
      'display_skipped_hosts = False' \
      'deprecation_warnings = False' \
      'command_warnings = False' \
      'interpreter_python = /usr/bin/python' \
      'bin_ansible_callbacks = True' \
      'stdout_callback = ansible.builtin.default' \
      'result_format = yaml' \
      'force_color = True' \
      '' \
      '[ssh_connection]' \
      'ssh_args = -o ControlMaster=auto -o ControlPersist=3s -o ServerAliveInterval=3 -o ServerAliveCountMax=5' \
      'control_path = /tmp/ansible-ssh-%%h-%%p-%%r' \
      'pipelining = True' \
      'scp_if_ssh = smart' \
      'transfer_method = smart' \
      > /etc/ansible/ansible.cfg && \
    printf '%s\n' \
      '[global]' \
      'timeout = 6000' \
      'index-url = http://mirrors.aliyun.com/pypi/simple/' \
      'trusted-host = mirrors.aliyun.com' \
      > /root/.pip/pip.conf && \
    rm -rf /var/lib/apt/lists/* /tmp/* /root/.cache/pip && \
    /opt/ansible/bin/ansible --version

# ***** 3. 下载 K8s / GitOps 工具与 helm-diff 插件 *****
RUN set -eux && \
    case "${TARGETARCH}" in \
        amd64)   K8S_ARCH=amd64 ;; \
        arm64)   K8S_ARCH=arm64 ;; \
        *)       echo "不支持的架构: ${TARGETARCH}" && exit 1 ;; \
    esac && \
    echo "目标架构: ${TARGETARCH} => ${K8S_ARCH}" && \
    # --- kubectl ---
    curl -fsSL -o /usr/local/bin/kubectl \
        "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${K8S_ARCH}/kubectl" && \
    chmod +x /usr/local/bin/kubectl && \
    # --- helm ---
    curl -fsSL -o /tmp/helm.tar.gz \
        "https://get.helm.sh/helm-v${HELM_VERSION}-linux-${K8S_ARCH}.tar.gz" && \
    tar -zxf /tmp/helm.tar.gz -C /tmp && \
    mv "/tmp/linux-${K8S_ARCH}/helm" /usr/local/bin/helm && \
    chmod +x /usr/local/bin/helm && \
    # --- helmfile ---
    curl -fsSL -o /tmp/helmfile.tar.gz \
        "https://github.com/helmfile/helmfile/releases/download/v${HELMFILE_VERSION}/helmfile_${HELMFILE_VERSION}_linux_${K8S_ARCH}.tar.gz" && \
    tar -zxf /tmp/helmfile.tar.gz -C /tmp helmfile && \
    mv /tmp/helmfile /usr/local/bin/helmfile && \
    chmod +x /usr/local/bin/helmfile && \
    # --- helm-diff 插件（供 helmfile diff 使用）---
    mkdir -p /usr/local/share/helm/plugins && \
    curl -fsSL -o /tmp/helm-diff.tgz \
        "https://github.com/databus23/helm-diff/releases/download/v${HELM_DIFF_VERSION}/helm-diff-linux-${K8S_ARCH}.tgz" && \
    tar -zxf /tmp/helm-diff.tgz -C /usr/local/share/helm/plugins && \
    chmod +x /usr/local/share/helm/plugins/diff/bin/diff && \
    rm -f /tmp/helm.tar.gz /tmp/helmfile.tar.gz /tmp/helm-diff.tgz && \
    rm -rf "/tmp/linux-${K8S_ARCH}" && \
    # --- 验证 ---
    kubectl version --client && \
    HELM_PLUGINS=/usr/local/share/helm/plugins helm version && \
    helmfile version && \
    HELM_PLUGINS=/usr/local/share/helm/plugins helm plugin list

####################################################################
#                     运行阶段 (runtime)                            #
####################################################################
FROM ${RUNTIME_IMAGE} AS runtime

LABEL org.opencontainers.image.authors="iflyelf" \
      org.opencontainers.image.vendor="iflyelf" \
      org.opencontainers.image.description="K8s jumpbox / database ops & backup toolbox"

ARG TARGETARCH
ARG TARGETVARIANT

# 镜像变量
ARG DOCKER_IMAGE=iflyelf/jumpbox
ENV DOCKER_IMAGE=$DOCKER_IMAGE
ARG DOCKER_IMAGE_OS=ubuntu
ENV DOCKER_IMAGE_OS=$DOCKER_IMAGE_OS
ARG DOCKER_IMAGE_TAG=latest
ENV DOCKER_IMAGE_TAG=$DOCKER_IMAGE_TAG

ARG TZ
ARG LANG
ARG DEBIAN_FRONTEND=noninteractive
ARG MYSQL_PXB_MAJOR
ARG PG_MAJOR

ENV TZ=$TZ \
    LANG=$LANG \
    DEBIAN_FRONTEND=$DEBIAN_FRONTEND \
    MYSQL_PXB_MAJOR=$MYSQL_PXB_MAJOR \
    PG_MAJOR=$PG_MAJOR \
    HELM_PLUGINS=/usr/local/share/helm/plugins \
    PATH=$PATH:/usr/lib/postgresql/${PG_MAJOR}/bin:/opt/ansible/bin

# 拷贝构建产物
COPY --from=builder /out/apt/keyrings/ /usr/share/keyrings/
COPY --from=builder /out/apt/sources/ /etc/apt/sources.list.d/
COPY --from=builder /usr/local/bin/kubectl /usr/local/bin/helm /usr/local/bin/helmfile /usr/local/bin/
COPY --from=builder /usr/local/share/helm /usr/local/share/helm
COPY --from=builder /opt/ansible /opt/ansible
COPY --from=builder /etc/ansible /etc/ansible
COPY --from=builder /root/.pip /root/.pip

# ***** 安装运行时依赖（数据库客户端 / 备份工具 / Python 等）*****
RUN set -eux && \
    if [ -f /etc/apt/sources.list.d/ubuntu.sources ]; then \
        sed -i 's@URIs: http://[a-z.]*\.ubuntu\.com/ubuntu/@URIs: https://mirrors.aliyun.com/ubuntu/@g' /etc/apt/sources.list.d/ubuntu.sources ; \
    fi && \
    touch /etc/apt/apt.conf.d/99verify-peer.conf && echo >>/etc/apt/apt.conf.d/99verify-peer.conf "Acquire { https::Verify-Peer false }" && \
    printf 'APT::Install-Recommends "false";\nAPT::Install-Suggests "false";\n' > /etc/apt/apt.conf.d/99no-recommends && \
    DEBIAN_FRONTEND=noninteractive apt-get update -qqy && \
    DEBIAN_FRONTEND=noninteractive apt-get install -qqy --no-install-recommends \
        mysql-client-core \
        postgresql-client-${PG_MAJOR} \
        redis-tools \
        percona-xtrabackup-${MYSQL_PXB_MAJOR} \
        percona-pgbackrest \
        mydumper \
        python3 \
        python3-venv \
        python-is-python3 \
        openssh-client \
        sshpass \
        lsb-release \
        gzip \
        xz-utils && \
    apt-get -qqy --no-install-recommends autoremove --purge || true && \
    apt-get -qqy --no-install-recommends autoclean || true && \
    rm -rf /var/lib/apt/lists/* /tmp/* && \
    # 时区与中文 locale
    ln -sf /usr/share/zoneinfo/${TZ} /etc/localtime && \
    echo ${TZ} > /etc/timezone && \
    locale-gen zh_CN.UTF-8 && update-locale LANG=${LANG} && \
    # Ansible CLI 软链
    ln -sf /opt/ansible/bin/ansible* /usr/local/bin/ && \
    chmod +x /usr/local/bin/kubectl /usr/local/bin/helm /usr/local/bin/helmfile \
             /usr/local/share/helm/plugins/diff/bin/diff && \
    # 验证运行环境
    kubectl version --client && \
    helm version && \
    helmfile version && \
    ansible --version && \
    mysql --version && \
    psql --version && \
    redis-cli --version && \
    xtrabackup --version && \
    pgbackrest version && \
    mydumper --version

# ***** 拷贝备份/连接脚本 *****
COPY scripts/ /opt/jumpbox/scripts/
RUN set -eux && \
    chmod +x /opt/jumpbox/scripts/*.sh && \
    ln -sf /opt/jumpbox/scripts/db-connect.sh /usr/local/bin/db-connect && \
    ln -sf /opt/jumpbox/scripts/backup-all.sh /usr/local/bin/backup-all && \
    ln -sf /opt/jumpbox/scripts/backup-mysql.sh /usr/local/bin/backup-mysql && \
    ln -sf /opt/jumpbox/scripts/backup-postgres.sh /usr/local/bin/backup-postgres && \
    ln -sf /opt/jumpbox/scripts/backup-redis.sh /usr/local/bin/backup-redis && \
    # 创建备份目录
    mkdir -pv /data/backups/mysql /data/backups/postgres /data/backups/redis

# ***** 工作目录 *****
WORKDIR /root

# ***** 使用 tini 作为 init, 保持容器常驻(跳板机) *****
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["sleep", "infinity"]
