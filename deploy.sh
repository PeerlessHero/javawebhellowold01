#!/usr/bin/env bash
# Spring Boot 生产上线脚本。
#
# 服务器目录：
#   /opt/apps/deploy-pkg/Dockerfile
#   /opt/apps/deploy-pkg/deploy.env
#   /opt/apps/deploy-pkg/target/app.jar
#
# Dockerfile 里复制 jar 的那一行应是：
#   COPY app.jar /app/app.jar
# 或：
#   COPY target/app.jar /app/app.jar
# 指定了其他 jar 时，也可以写：
#   COPY target/app02.jar /app/app.jar
#
# 数据库连接写在 deploy.env，可配置多个库。文件里的每一项都会传入容器。
# 之后每次上线执行：
#   bash deploy.sh
#   bash deploy.sh 1.0.1
#   bash deploy.sh 1.0.2 target/app02.jar
set -euo pipefail

SPRING_PROFILES_ACTIVE="${SPRING_PROFILES_ACTIVE:-prod}"
JAVA_OPTS="${JAVA_OPTS:--Xms512m -Xmx1024m -XX:+UseG1GC}"
HOST_PORT="${HOST_PORT:-8080}"
CONTAINER_PORT="${CONTAINER_PORT:-8080}"
LOG_DIR="${LOG_DIR:-/opt/logs/my-app}"

DEPLOY_DIR="${DEPLOY_DIR:-/opt/apps/deploy-pkg}"
CONFIG_FILE=""
IMAGE_NAME="my-springboot-app"
CONTAINER_NAME="my-springboot-app"
PREV_NAME="${CONTAINER_NAME}-prev"
VERSION="${1:-1.0.0}"
JAR_REL="${2:-target/app.jar}"
ENV_FILE=""
BUILD_DIR=""
HAS_OLD=0
OLD_IMAGE_ID=""
declare -A CONFIG_VALUES=()
REQUIRED_KEYS=(
  SPRING_DATASOURCE_URL
  SPRING_DATASOURCE_USERNAME
  SPRING_DATASOURCE_PASSWORD
  SPRING_DATASOURCE_MYSQL_URL
  SPRING_DATASOURCE_MYSQL_USERNAME
  SPRING_DATASOURCE_MYSQL_PASSWORD
  SPRING_DATASOURCE_DORIS_URL
  SPRING_DATASOURCE_DORIS_USERNAME
  SPRING_DATASOURCE_DORIS_PASSWORD
)

config_value() {
  local key="$1"
  local file="$2"
  local line val
  line="$(grep -E "^[[:space:]]*${key}=" "$file" | tail -n 1 | tr -d '\r' || true)"
  if [[ -z "$line" ]]; then
    echo "配置文件缺少 ${key}：${file}" >&2
    return 1
  fi
  val="${line#*=}"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  if [[ ${#val} -ge 2 ]]; then
    local quote="${val:0:1}"
    if [[ ( "$quote" == '"' || "$quote" == "'" ) && "${val: -1}" == "$quote" ]]; then
      val="${val:1:${#val}-2}"
    fi
  fi
  if [[ -z "$val" ]]; then
    echo "配置文件中 ${key} 是空的：${file}" >&2
    return 1
  fi
  printf '%s' "$val"
}

normalize_jar_rel() {
  local raw="$1"
  local part
  local -a parts=()
  raw="${raw#./}"
  if [[ -z "$raw" || "$raw" == /* || "$raw" == *\\* ]]; then
    echo "jar 路径必须是部署目录内的相对路径：${1}" >&2
    return 1
  fi
  IFS=/ read -r -a parts <<< "$raw"
  for part in "${parts[@]}"; do
    if [[ -z "$part" || "$part" == "." || "$part" == ".." ]]; then
      echo "jar 路径必须是部署目录内的相对路径：${1}" >&2
      return 1
    fi
  done
  if [[ "$raw" != *.jar ]]; then
    echo "jar 路径需要以 .jar 结尾：${1}" >&2
    return 1
  fi
  printf '%s' "$raw"
}

load_config() {
  local file="$1"
  local line key
  local -a keys=()
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if [[ "$line" =~ ^[[:space:]]*$ || "$line" =~ ^[[:space:]]*# ]]; then
      continue
    fi
    if [[ ! "$line" =~ ^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)= ]]; then
      echo "配置文件有无法识别的行：${line}" >&2
      return 1
    fi
    keys+=("${BASH_REMATCH[1]}")
  done <"$file"

  if [[ "${#keys[@]}" -eq 0 ]]; then
    echo "配置文件没有可用的配置项：${file}" >&2
    return 1
  fi

  local seen=" "
  for key in "${keys[@]}"; do
    if [[ "$seen" == *" $key "* ]]; then
      continue
    fi
    seen+="$key "
    CONFIG_VALUES["$key"]="$(config_value "$key" "$file")" || return 1
  done
}

if [[ ! "$VERSION" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ ]]; then
  echo "版本号不能作为镜像标签：${VERSION}"
  exit 1
fi
JAR_REL="$(normalize_jar_rel "$JAR_REL")" || exit 1

if [[ ! -d "$DEPLOY_DIR" ]]; then
  echo "部署目录不存在：${DEPLOY_DIR}"
  exit 1
fi
cd "$DEPLOY_DIR"
CONFIG_FILE="${DEPLOY_DIR}/deploy.env"

if [[ ! -f "$CONFIG_FILE" ]]; then
  echo "缺少配置文件：${CONFIG_FILE}"
  exit 1
fi

load_config "$CONFIG_FILE" || exit 1

for key in "${REQUIRED_KEYS[@]}"; do
  if [[ -z "${CONFIG_VALUES[$key]+x}" ]]; then
    echo "配置文件缺少 ${key}：${CONFIG_FILE}"
    exit 1
  fi
done

placeholder_hit=0
for key in "${!CONFIG_VALUES[@]}"; do
  case "${CONFIG_VALUES[$key]}" in
    *内网数据库IP*|*内网MySQL地址*|*内网Doris地址*|*你的库名*|*你的用户名*|*你的密码*)
      echo "请先修改 ${CONFIG_FILE} 里的 ${key}。"
      placeholder_hit=1
      ;;
  esac
done
if [[ "$placeholder_hit" -ne 0 ]]; then
  exit 1
fi

if [[ ! -s "$JAR_REL" ]]; then
  echo "缺少文件或文件为空：${DEPLOY_DIR}/${JAR_REL}"
  exit 1
fi
if [[ ! -f Dockerfile ]]; then
  echo "缺少文件：${DEPLOY_DIR}/Dockerfile"
  exit 1
fi

dockerfile_text="$(tr -d '\r' < Dockerfile)"
if grep -Eq '^[[:space:]]*COPY[[:space:]]+\./?([[:space:]]|$)' <<<"$dockerfile_text"; then
  echo "Dockerfile 使用了 COPY . ，会把同目录下的其他文件打进镜像。请改成 COPY app.jar /app/app.jar"
  exit 1
fi
copy_names='app\.jar|target/app\.jar'
if [[ "$JAR_REL" != "app.jar" && "$JAR_REL" != "target/app.jar" ]]; then
  copy_names="${copy_names}|$(printf '%s' "$JAR_REL" | sed 's/[].[^$*+?{}|()\\]/\\&/g')"
fi
if ! grep -Eq "^[[:space:]]*COPY[[:space:]]+(\./)?(${copy_names})[[:space:]]+" <<<"$dockerfile_text"; then
  echo "Dockerfile 需要包含这一行：COPY app.jar /app/app.jar"
  echo "或：COPY ${JAR_REL} /app/app.jar"
  exit 1
fi

remove_temp() {
  if [[ -n "$ENV_FILE" ]]; then
    rm -f "$ENV_FILE"
  fi
  if [[ -n "$BUILD_DIR" ]]; then
    rm -rf "$BUILD_DIR"
  fi
}

restore_old() {
  trap - ERR
  if [[ "$HAS_OLD" -ne 1 ]]; then
    return 0
  fi
  echo "新容器没有启动成功，正在恢复旧容器..."
  docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
  if docker ps -a --format '{{.Names}}' | grep -qx "$PREV_NAME"; then
    docker rename "$PREV_NAME" "$CONTAINER_NAME"
    docker start "$CONTAINER_NAME"
    if [[ -n "$OLD_IMAGE_ID" ]]; then
      docker tag "$OLD_IMAGE_ID" "${IMAGE_NAME}:latest"
    fi
    echo "已恢复旧容器 ${CONTAINER_NAME}，当前服务仍是上一版。"
  fi
}

on_error() {
  trap - ERR
  echo "执行失败（第 ${BASH_LINENO[0]} 行）。"
  restore_old
  exit 1
}

echo "使用 jar：${DEPLOY_DIR}/${JAR_REL}"
BUILD_DIR="$(mktemp -d)"
trap remove_temp EXIT
cp Dockerfile "$BUILD_DIR/Dockerfile"
mkdir -p "$BUILD_DIR/$(dirname "$JAR_REL")"
cp -f "$JAR_REL" "$BUILD_DIR/app.jar"
if [[ "$JAR_REL" != "app.jar" ]]; then
  cp -f "$JAR_REL" "$BUILD_DIR/$JAR_REL"
fi
if [[ "$JAR_REL" != "target/app.jar" ]]; then
  mkdir -p "$BUILD_DIR/target"
  cp -f "$JAR_REL" "$BUILD_DIR/target/app.jar"
fi

echo "构建镜像 ${IMAGE_NAME}:${VERSION}"
docker build -t "${IMAGE_NAME}:${VERSION}" -t "${IMAGE_NAME}:latest" "$BUILD_DIR"

mkdir -p "$LOG_DIR"

if docker ps -a --format '{{.Names}}' | grep -qx "$PREV_NAME"; then
  echo "发现上次留下的容器 ${PREV_NAME}，脚本已停止，避免误删旧版本。"
  echo "还要旧版本时执行：docker rename ${PREV_NAME} ${CONTAINER_NAME} && docker start ${CONTAINER_NAME}"
  echo "确认不要旧版本时执行：docker rm -f ${PREV_NAME} ，然后重新运行本脚本。"
  exit 1
fi

ENV_FILE="$(mktemp)"
chmod 600 "$ENV_FILE"
{
  if [[ -z "${CONFIG_VALUES[SPRING_PROFILES_ACTIVE]+x}" ]]; then
    printf '%s=%s\n' "SPRING_PROFILES_ACTIVE" "$SPRING_PROFILES_ACTIVE"
  fi
  if [[ -z "${CONFIG_VALUES[JAVA_OPTS]+x}" ]]; then
    printf '%s=%s\n' "JAVA_OPTS" "$JAVA_OPTS"
  fi
  for key in "${!CONFIG_VALUES[@]}"; do
    printf '%s=%s\n' "$key" "${CONFIG_VALUES[$key]}"
  done
} >"$ENV_FILE"

trap on_error ERR

if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
  OLD_IMAGE_ID="$(docker inspect -f '{{.Image}}' "$CONTAINER_NAME")"
  echo "停止旧容器 ${CONTAINER_NAME}"
  docker rename "$CONTAINER_NAME" "$PREV_NAME"
  HAS_OLD=1
  docker stop -t 30 "$PREV_NAME"
fi

echo "启动新容器 ${CONTAINER_NAME}"
docker run -d \
  --name "$CONTAINER_NAME" \
  --restart unless-stopped \
  -p "${HOST_PORT}:${CONTAINER_PORT}" \
  -v "${LOG_DIR}:/app/logs" \
  --env-file "$ENV_FILE" \
  "${IMAGE_NAME}:${VERSION}"

started=0
for ((i = 1; i <= 45; i++)); do
  running="$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME")"
  if [[ "$running" != "true" ]]; then
    echo "新容器已退出，最近日志："
    docker logs --tail 80 "$CONTAINER_NAME" || true
    restore_old
    exit 1
  fi
  if docker logs "$CONTAINER_NAME" 2>&1 | grep -Eq "Started |Tomcat started on port|Netty started on port"; then
    started=1
    break
  fi
  if command -v curl >/dev/null 2>&1; then
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 "http://127.0.0.1:${HOST_PORT}/" || true)"
    if [[ -n "$code" && "$code" != "000" ]]; then
      started=1
      break
    fi
  fi
  sleep 2
done

if [[ "$started" -ne 1 ]]; then
  echo "90 秒内端口 ${HOST_PORT} 还没有 HTTP 响应，最近日志："
  docker logs --tail 80 "$CONTAINER_NAME" || true
  restore_old
  exit 1
fi

trap - ERR
if [[ "$HAS_OLD" -eq 1 ]]; then
  docker rm -f "$PREV_NAME" >/dev/null || true
fi

echo "上线完成：${IMAGE_NAME}:${VERSION}"
echo "本机接口：http://127.0.0.1:${HOST_PORT}"
echo "其他机器用这台服务器的 IP 访问 ${HOST_PORT} 端口。"
echo "查看日志：docker logs -f ${CONTAINER_NAME}"
docker ps --filter "name=^/${CONTAINER_NAME}$" || true
