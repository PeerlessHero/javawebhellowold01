#!/usr/bin/env bash
# 打包 GitHub 项目 PeerlessHero/javawebhellowold01。
#
# 产物放在部署目录：
#   /opt/apps/deploy-pkg/target/app_new_yyyyMMddHHmmss.jar
# 时间按 Asia/Shanghai。
#
# 用法：
#   bash package.sh
#   bash package.sh main
#   bash package.sh cursor/springboot-deploy-script-f3e6
#
# 上线示例：
#   bash deploy.sh 1.0.2 target/app_new_20261202163400.jar
set -euo pipefail

DEPLOY_DIR="${DEPLOY_DIR:-/opt/apps/deploy-pkg}"
REPO_URL="${REPO_URL:-https://github.com/PeerlessHero/javawebhellowold01.git}"
BRANCH="${1:-${BRANCH:-main}}"
SRC_DIR="${SRC_DIR:-${DEPLOY_DIR}/.build/javawebhellowold01}"

if ! command -v git >/dev/null 2>&1; then
  echo "未找到 git。"
  exit 1
fi
if ! command -v mvn >/dev/null 2>&1; then
  echo "未找到 mvn，请先安装 Maven。"
  exit 1
fi
if [[ ! "$BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]]; then
  echo "分支名不合法：${BRANCH}"
  exit 1
fi

mkdir -p "$DEPLOY_DIR/target"
rm -rf "$SRC_DIR"
echo "拉取 ${REPO_URL} (${BRANCH})"
git clone --depth 1 --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"

if [[ ! -f "$SRC_DIR/pom.xml" ]]; then
  echo "仓库 ${REPO_URL} 的 ${BRANCH} 分支没有 pom.xml，无法打包。"
  exit 1
fi

cd "$SRC_DIR"
echo "开始打包"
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
  echo "没有打出可运行的 jar。"
  exit 1
fi

ts="$(TZ=Asia/Shanghai date +%Y%m%d%H%M%S)"
dest_rel="target/app_new_${ts}.jar"
dest="${DEPLOY_DIR}/${dest_rel}"
if [[ -e "$dest" ]]; then
  sleep 1
  ts="$(TZ=Asia/Shanghai date +%Y%m%d%H%M%S)"
  dest_rel="target/app_new_${ts}.jar"
  dest="${DEPLOY_DIR}/${dest_rel}"
fi
cp -f "$src_jar" "$dest"

echo "已生成：${dest}"
echo "上线可执行：bash deploy.sh 1.0.0 ${dest_rel}"
