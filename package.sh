#!/usr/bin/env bash
# 在 /opt/apps/deploy-pkg 打包 Spring Boot 项目。
#
# 目录里需要有 pom.xml 和源码。执行：
#   bash package.sh
#
# 生成：
#   /opt/apps/deploy-pkg/target/app_new_yyyyMMddHHmmss.jar
# 时间按 Asia/Shanghai。
#
# 上线示例：
#   bash deploy.sh 1.0.2 target/app_new_20261202163400.jar
set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/opt/apps/deploy-pkg}"

if [[ ! -d "$DEPLOY_DIR" ]]; then
  echo "部署目录不存在：${DEPLOY_DIR}"
  exit 1
fi
cd "$DEPLOY_DIR"

if [[ ! -f pom.xml ]]; then
  echo "缺少 ${DEPLOY_DIR}/pom.xml，无法打包。"
  exit 1
fi
if ! command -v mvn >/dev/null 2>&1; then
  echo "未找到 mvn，请先安装 Maven。"
  exit 1
fi

echo "开始打包：${DEPLOY_DIR}"
mvn -DskipTests package

final_name="$(mvn -q -DforceStdout help:evaluate -Dexpression=project.build.finalName | tail -n 1 | tr -d '\r')"
src_jar=""
if [[ "$final_name" =~ ^[A-Za-z0-9_.-]+$ && -s "target/${final_name}.jar" ]]; then
  src_jar="target/${final_name}.jar"
else
  src_jar="$(
    find target -maxdepth 1 -type f -name '*.jar' \
      ! -name '*-sources.jar' \
      ! -name '*-javadoc.jar' \
      ! -name 'original-*' \
      ! -name '*.original' \
      ! -name 'app_new_*.jar' \
      -printf '%T@ %p\n' 2>/dev/null | sort -nr | awk 'NR == 1 { print $2 }'
  )"
fi

if [[ -z "$src_jar" || ! -s "$src_jar" ]]; then
  echo "target 下没有打出可运行的 jar。"
  exit 1
fi

ts="$(TZ=Asia/Shanghai date +%Y%m%d%H%M%S)"
dest="target/app_new_${ts}.jar"
if [[ -e "$dest" ]]; then
  sleep 1
  ts="$(TZ=Asia/Shanghai date +%Y%m%d%H%M%S)"
  dest="target/app_new_${ts}.jar"
fi
cp -f "$src_jar" "$dest"

echo "已生成：${DEPLOY_DIR}/${dest}"
echo "上线可执行：bash deploy.sh 1.0.0 ${dest}"
