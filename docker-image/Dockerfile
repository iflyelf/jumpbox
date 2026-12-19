#############################################################################
#  iflyelf/jumpbox (K8s 跳板机 + 数据库运维/备份工具) 多阶段构建
#   - builder(构建阶段) = iflyelf/ubuntu:latest
#       已预装 Go / Node / Python / python3-venv / 完整 PKG_DEPS，不再重装依赖；
#       直接生成 HTTPS APT 源、构建 Ansible venv、并行下载 kubectl/helm/helmfile/helm-diff
#   - runtime(运行阶段) = iflyelf/ubuntu:lite
#       仅拷贝构建产物，按需 apt 安装数据库客户端/备份工具/Python 等运行依赖
#
#  构建加速要点：
#   1. 不在 builder 阶段执行 apt-get update / percona-release setup（避免多次慢速 apt 索引更新）
#   2. Percona 源固定使用 HTTPS（避免 HTTP CDN 卡死）
#   3. Python/Helm 等工具下载并行执行；pip 使用 --no-compile 跳过字节码编译
#   4. GitHub Actions 使用 gha build cache 复用层缓存
#############################################################################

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
ARG TZ=Asia/Shanghai
ARG LANG=zh_CN.UTF-8

####################################################################
#                     构建阶段 (builder)                            #
####################################################################
FROM ${BUILDER_IMAGE} AS builder

LABEL org.opencontainers.image.authors="iflyelf" \
      org.opencontainers.image.vendor="iflyelf" \
      org.opencontainers.image.description="Jumpbox builder stage"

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
    PG_MAJOR=$PG_MAJOR \
    PIP_DISABLE_PIP_VERSION_CHECK=1

# ***** 1. 生成 APT 源与签名密钥（供 runtime 阶段使用，不触发 apt update）*****
# 混合 codename 策略：
#   - PGDG / Percona tools: noble（resolute 无对应仓库或仓库为空）
#   - Percona ppg-${PG_MAJOR}: 当前 Ubuntu codename（resolute）
RUN set -eux && \
    mkdir -p /out/apt/keyrings /out/apt/sources /tmp/percona-extract && \
    STABLE_CODENAME="noble" && \
    OS_CODENAME="$(. /etc/os-release && echo "${VERSION_CODENAME:-resolute}")" && \
    # --- PostgreSQL 官方 PGDG 源 ---
    curl -fsSL -o /out/apt/keyrings/pgdg-archive-keyring.asc \
        https://www.postgresql.org/media/keys/ACCC4CF8.asc && \
    echo "deb [signed-by=/usr/share/keyrings/pgdg-archive-keyring.asc] https://apt.postgresql.org/pub/repos/apt ${STABLE_CODENAME}-pgdg main" \
        > /out/apt/sources/pgdg.list && \
    # --- Percona 源：直接提取 keyring 并写入 HTTPS 源，跳过 percona-release 的 apt update ---
    curl -fsSL -o /tmp/percona-release.deb \
        https://repo.percona.com/apt/percona-release_latest.generic_all.deb && \
    dpkg-deb -x /tmp/percona-release.deb /tmp/percona-extract && \
    cp /tmp/percona-extract/usr/share/keyrings/percona-keyring.gpg /out/apt/keyrings/ && \
    printf 'deb [signed-by=/usr/share/keyrings/percona-keyring.gpg] https://repo.percona.com/ppg-%s/apt %s main\n' \
        "${PG_MAJOR}" "${OS_CODENAME}" > "/out/apt/sources/percona-ppg-${PG_MAJOR}-release.list" && \
    printf 'deb [signed-by=/usr/share/keyrings/percona-keyring.gpg] https://repo.percona.com/tools/apt %s main\n' \
        "${STABLE_CODENAME}" > /out/apt/sources/percona-tools-release.list && \
    rm -rf /tmp/percona-release.deb /tmp/percona-extract

# ***** 2. 构建 Ansible 虚拟环境（运行阶段直接拷贝）*****
RUN set -eux && \
    python3 -m venv /opt/ansible && \
    /opt/ansible/bin/pip install --no-cache-dir --no-compile --disable-pip-version-check --upgrade pip && \
    /opt/ansible/bin/pip install --no-cache-dir --no-compile --disable-pip-version-check ansible && \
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
    rm -rf /root/.cache/pip && \
    /opt/ansible/bin/ansible --version

# ***** 3. 并行下载 K8s / GitOps 工具与 helm-diff 插件 *****
RUN set -eux; \
    case "${TARGETARCH}" in \
        amd64)   K8S_ARCH=amd64 ;; \
        arm64)   K8S_ARCH=arm64 ;; \
        *)       echo "不支持的架构: ${TARGETARCH}"; exit 1 ;; \
    esac; \
    mkdir -p /usr/local/share/helm/plugins; \
    curl -fsSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/linux/${K8S_ARCH}/kubectl" & P1=$!; \
    curl -fsSL -o /tmp/helm.tar.gz "https://get.helm.sh/helm-v${HELM_VERSION}-linux-${K8S_ARCH}.tar.gz" & P2=$!; \
    curl -fsSL -o /tmp/helmfile.tar.gz "https://github.com/helmfile/helmfile/releases/download/v${HELMFILE_VERSION}/helmfile_${HELMFILE_VERSION}_linux_${K8S_ARCH}.tar.gz" & P3=$!; \
    curl -fsSL -o /tmp/helm-diff.tgz "https://github.com/databus23/helm-diff/releases/download/v${HELM_DIFF_VERSION}/helm-diff-linux-${K8S_ARCH}.tgz" & P4=$!; \
    wait "$P1"; wait "$P2"; wait "$P3"; wait "$P4"; \
    chmod +x /usr/local/bin/kubectl; \
    tar -zxf /tmp/helm.tar.gz -C /tmp; \
    mv "/tmp/linux-${K8S_ARCH}/helm" /usr/local/bin/helm; \
    chmod +x /usr/local/bin/helm; \
    tar -zxf /tmp/helmfile.tar.gz -C /tmp helmfile; \
    mv /tmp/helmfile /usr/local/bin/helmfile; \
    chmod +x /usr/local/bin/helmfile; \
    tar -zxf /tmp/helm-diff.tgz -C /usr/local/share/helm/plugins; \
    chmod +x /usr/local/share/helm/plugins/diff/bin/diff; \
    rm -rf /tmp/helm.tar.gz /tmp/helmfile.tar.gz /tmp/helm-diff.tgz "/tmp/linux-${K8S_ARCH}"; \
    kubectl version --client; \
    HELM_PLUGINS=/usr/local/share/helm/plugins helm version; \
    helmfile version; \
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
    printf 'APT::Install-Recommends "false";\nAPT::Install-Suggests "false";\nAcquire::Languages "none";\n' > /etc/apt/apt.conf.d/99no-recommends && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 update -qqy && \
    DEBIAN_FRONTEND=noninteractive apt-get -o Acquire::Retries=3 install -qqy --no-install-recommends \
        mysql-client-core \
        postgresql-client-${PG_MAJOR} \
        redis-tools \
        percona-xtrabackup-${MYSQL_PXB_MAJOR} \
        percona-pgbackrest \
        mydumper \
        python3 \
        python-is-python3 \
        openssh-client \
        sshpass \
        gzip \
        xz-utils && \
    apt-get -qqy autoclean || true && \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/* /tmp/* && \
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
    mkdir -pv /data/backups/mysql /data/backups/postgres /data/backups/redis

WORKDIR /root
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["sleep", "infinity"]
