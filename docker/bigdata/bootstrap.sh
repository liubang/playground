#!/usr/bin/env bash
# Bigdata 模块：准备依赖与认证配置，启动 HDFS/Hive/Spark/Trino。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../scripts/bootstrap-common.sh
source "$SCRIPT_DIR/../scripts/bootstrap-common.sh"
bootstrap_init "$SCRIPT_DIR" "$@"

ICEBERG_VERSION="${ICEBERG_VERSION:-1.10.0}"
PAIMON_VERSION="${PAIMON_VERSION:-1.3.2}"
MYSQL_JAR="mysql-connector-j-8.3.0.jar"
MYSQL_JAR_URL="https://repo1.maven.org/maven2/com/mysql/mysql-connector-j/8.3.0/${MYSQL_JAR}"
FEDERATION_NETWORK="doris-bigdata-federation"

bootstrap_check_dependencies curl
bootstrap_handle_reset

echo "==> 准备 .env..."
if [ -f .env ]; then
    log_skip ".env 已存在，不覆盖"
    if ! grep -q '^COMPOSE_PROFILES=' .env; then
        printf 'COMPOSE_PROFILES=hive\n' >>.env
        log_ok ".env 已补充 COMPOSE_PROFILES=hive（清空可关闭 HiveServer2 节省内存）"
    fi
else
    echo ""
    echo "首次初始化，请设置数据库密码"
    prompt_secret MYSQL_ROOT_PASSWORD_VAL "MySQL root 密码" 20
    prompt_secret MYSQL_PASSWORD_VAL "MySQL hive 用户密码" 20
    TRINO_SHARED_SECRET_VAL="$(gen_secret 32)"
    select_bind_mode \
        "仅 MySQL 绑定 0.0.0.0，其余无认证服务仅本机可访问" \
        "所有实验端口绑定 0.0.0.0（仅限可信局域网）" \
        "无认证的 HDFS/Hive/Spark/Trino 将对外开放"
    write_env_file .env \
        MYSQL_ROOT_PASSWORD "$MYSQL_ROOT_PASSWORD_VAL" \
        MYSQL_DATABASE "metastore" \
        MYSQL_USER "hive" \
        MYSQL_PASSWORD "$MYSQL_PASSWORD_VAL" \
        TRINO_SHARED_SECRET "$TRINO_SHARED_SECRET_VAL" \
        COMPOSE_PROFILES "hive" \
        PUBLIC_BIND_ADDR "$PUBLIC_BIND_ADDR" \
        INTERNAL_BIND_ADDR "$INTERNAL_BIND_ADDR"
    log_ok ".env 已生成（模式: ${BIND_MODE}，公开入口: ${PUBLIC_BIND_ADDR}，内部服务: ${INTERNAL_BIND_ADDR}）"
fi

echo "==> 准备 MySQL 驱动..."
mkdir -p hive/lib
if [ -f "hive/lib/${MYSQL_JAR}" ]; then
    log_skip "${MYSQL_JAR} 已存在"
else
    log_run "下载 ${MYSQL_JAR} ..."
    curl -fL -o "hive/lib/${MYSQL_JAR}" "$MYSQL_JAR_URL" || die "下载失败 ${MYSQL_JAR_URL}"
    log_ok "下载完成 ${MYSQL_JAR}"
fi

echo "==> 准备 Iceberg Spark runtime..."
mkdir -p spark/jars
ICEBERG_JAR="iceberg-spark-runtime-4.0_2.13-${ICEBERG_VERSION}.jar"
ICEBERG_JAR_URL="https://repo1.maven.org/maven2/org/apache/iceberg/iceberg-spark-runtime-4.0_2.13/${ICEBERG_VERSION}/${ICEBERG_JAR}"
if [ -f "spark/jars/${ICEBERG_JAR}" ]; then
    log_skip "${ICEBERG_JAR} 已存在"
else
    log_run "下载 ${ICEBERG_JAR} ..."
    curl -fL -o "spark/jars/${ICEBERG_JAR}" "$ICEBERG_JAR_URL" || die "下载失败 ${ICEBERG_JAR_URL}"
    log_ok "下载完成 ${ICEBERG_JAR}"
fi

echo "==> 准备 Paimon Spark runtime..."
PAIMON_JAR="paimon-spark-4.0-${PAIMON_VERSION}.jar"
PAIMON_JAR_URL="https://repo1.maven.org/maven2/org/apache/paimon/paimon-spark-4.0/${PAIMON_VERSION}/${PAIMON_JAR}"
if [ -f "spark/jars/${PAIMON_JAR}" ]; then
    log_skip "${PAIMON_JAR} 已存在"
else
    log_run "下载 ${PAIMON_JAR} ..."
    curl -fL -o "spark/jars/${PAIMON_JAR}" "$PAIMON_JAR_URL" || die "下载失败 ${PAIMON_JAR_URL}"
    log_ok "下载完成 ${PAIMON_JAR}"
fi

echo "==> 准备跨模块联邦网络（供 Doris 集群访问 Hive/HDFS）..."
if docker network inspect "$FEDERATION_NETWORK" >/dev/null 2>&1; then
    log_skip "${FEDERATION_NETWORK} 已存在"
else
    docker network create "$FEDERATION_NETWORK" >/dev/null
    log_ok "联邦网络 ${FEDERATION_NETWORK} 已创建"
fi

echo "==> 准备监控网络（供 monitor 模块 Prometheus 抓取 Spark 指标）..."
if docker network inspect monitor_monitor >/dev/null 2>&1; then
    log_skip "monitor_monitor 网络已存在"
else
    echo "  未检测到 monitor_monitor，正在自动启动 monitor 模块（Prometheus + Grafana）..."
    "$SCRIPT_DIR/../monitor/bootstrap.sh" </dev/null
fi

service_healthy() {
    local service="$1" container status
    container="$(docker compose ps -q "$service" 2>/dev/null)" || return 1
    [ -n "$container" ] || return 1
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$container" 2>/dev/null)" || return 1
    [ "$status" = "healthy" ]
}

hdfs_datanode_ready() {
    local report
    report="$(docker compose exec -T namenode hdfs dfsadmin -report 2>/dev/null)" || return 1
    grep -Eq '^[[:space:]]*Live datanodes \(1\):' <<<"$report"
}

if [ "$START_SERVICES" = true ]; then
    compose_start
    wait_until "MySQL 就绪" 40 3 service_healthy mysql || die "MySQL 启动失败"
    wait_until "HDFS NameNode 就绪" 40 3 service_healthy namenode || die "HDFS NameNode 启动失败"
    wait_until "HDFS DataNode 注册并上线" 40 3 hdfs_datanode_ready || die "HDFS DataNode 未注册"

    echo "==> 初始化 HDFS 目录..."
    docker compose exec -T namenode hdfs dfs -mkdir -p /user/hive/warehouse /tmp /spark-events &&
        docker compose exec -T namenode hdfs dfs -chmod -R 777 /user/hive/warehouse /tmp /spark-events &&
        log_ok "HDFS warehouse / tmp / spark-events 目录已就绪" ||
        die "HDFS 目录创建失败，请检查 namenode 日志"

    wait_until "Hive Metastore 就绪" 60 3 service_healthy hivemetastore || die "Hive Metastore 启动失败"
    wait_until "Spark Master 就绪" 40 3 service_healthy spark-master || die "Spark Master 启动失败"
    wait_until "Spark History Server 就绪" 40 3 service_healthy spark-history ||
        log_warn "Spark History Server 仍在启动中，可稍后检查 http://localhost:18080"

    echo "==> 初始化联邦查询示例数据（Hive 维度表 + Paimon 明细表）..."
    docker cp tests/federation-seed.sql "$(docker compose ps -q spark-master):/tmp/federation-seed.sql"
    SEED_LOG="$(mktemp)"
    if docker compose exec -T spark-master /opt/spark/bin/spark-sql --master 'local[2]' \
        -f /tmp/federation-seed.sql >"$SEED_LOG" 2>&1; then
        log_ok "demo.users（Hive）与 paimon.lake.events（Paimon）已就绪"
    else
        log_warn "示例数据初始化失败（最后 20 行日志如下）："
        tail -n 20 "$SEED_LOG" >&2 || true
        log_warn "可稍后手动执行: docker compose exec spark-master /opt/spark/bin/spark-sql --master 'local[2]' -f /tmp/federation-seed.sql"
    fi
    rm -f "$SEED_LOG"

    show_compose_status
    printf '\n==> Web UI:\n'
    echo "  HDFS NameNode         http://localhost:9870"
    echo "  HiveServer2           http://localhost:10002  (profile: hive)"
    echo "  Spark Master          http://localhost:8080"
    echo "  Spark Worker          http://localhost:8081   (multi-worker 时另含 8082)"
    echo "  Spark App UI          http://localhost:4040   (活跃 spark-sql/shell；thrift profile 为 4041)"
    echo "  Spark History Server  http://localhost:18080"
    echo "  Trino Coordinator     http://localhost:8099"
    echo "  Prometheus / Grafana  http://localhost:9090 / http://localhost:3000"
    echo ""
    echo "完成！可使用 docker compose ps 确认全部服务状态。"
else
    print_no_start
fi
