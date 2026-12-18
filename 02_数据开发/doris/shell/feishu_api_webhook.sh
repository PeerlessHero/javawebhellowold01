#!/usr/bin/env bash
# 飞书自定义机器人 webhook 发送文本消息，失败自动重试。
#
# 调用方式：
#   bash feishu_api_webhook.sh "<飞书机器人Webhook>" "<群名>" "<消息正文>"
#
# 环境变量（可选）：
#   MAX_RETRY        最多请求次数，默认 3
#   SLEEP_SECONDS    两次请求之间的等待秒数，默认 10
#   LOG_DIR          日志目录，默认 /tmp/feishu_api_webhook（不存在则自动创建）
#   LOG_FILE         失败/过程日志，默认 $LOG_DIR/feishu_api_webhook.log
#   LOG_SUCCESS_FILE 成功日志，默认 $LOG_DIR/feishu_api_webhook_success.log
#
# 退出码：
#   0  飞书返回 code=0
#   2  飞书返回 19024（正文未包含机器人自定义关键词，重试无效，立即退出）
#   1  其它失败，已达到 MAX_RETRY
set -uo pipefail

cv_feishu_url="${1:-}"
cv_feishu_qun_name="${2:-}"
cv_message_str="${3:-}"

MAX_RETRY="${MAX_RETRY:-3}"
SLEEP_SECONDS="${SLEEP_SECONDS:-10}"
script_pid=$$

LOG_DIR="${LOG_DIR:-/tmp/feishu_api_webhook}"
LOG_FILE="${LOG_FILE:-${LOG_DIR}/feishu_api_webhook.log}"
LOG_SUCCESS_FILE="${LOG_SUCCESS_FILE:-${LOG_DIR}/feishu_api_webhook_success.log}"
mkdir -p "$LOG_DIR" "$(dirname "$LOG_FILE")" "$(dirname "$LOG_SUCCESS_FILE")"

if [[ $# -lt 3 || -z "$cv_feishu_url" || -z "$cv_feishu_qun_name" || -z "$cv_message_str" ]]; then
  echo "用法: $0 <飞书机器人Webhook> <群名> <消息正文>" >&2
  exit 1
fi

if ! [[ "$MAX_RETRY" =~ ^[1-9][0-9]*$ ]]; then
  echo "MAX_RETRY 必须为正整数，当前: ${MAX_RETRY}" >&2
  exit 1
fi
if ! [[ "$SLEEP_SECONDS" =~ ^[0-9]+$ ]]; then
  echo "SLEEP_SECONDS 必须为非负整数，当前: ${SLEEP_SECONDS}" >&2
  exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
  echo "未找到 curl" >&2
  exit 1
fi

log_message() {
  local message="$1"
  echo "$(date '+%Y-%m-%d %H:%M:%S') - $message - $script_pid" >>"$LOG_FILE"
}

log_success_message() {
  local success_message="$1"
  echo "$(date '+%Y-%m-%d %H:%M:%S') - $success_message - $script_pid" >>"$LOG_SUCCESS_FILE"
}

# 把正文转成可放进 JSON 字符串的内容
json_escape() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\r'/\\r}"
  s="${s//$'\t'/\\t}"
  printf '%s' "$s"
}

# 标准输出：飞书响应体
# 返回码：0 成功；2 关键词未命中；1 其它失败
call_api() {
  local c_feishu_url="$1"
  local c_log_txt="$2"
  local escaped payload body curl_rc code

  log_message "call_api: ${c_feishu_url}"
  log_message "call_api: ${c_log_txt}"

  escaped="$(json_escape "$c_log_txt")"
  payload="{\"msg_type\":\"text\",\"content\":{\"text\":\"${escaped}\"}}"

  body="$(
    curl -sS --connect-timeout 10 --max-time 30 \
      -X POST \
      -H "Content-Type: application/json" \
      -d "$payload" \
      -- "$c_feishu_url" 2>>"$LOG_FILE"
  )"
  curl_rc=$?
  printf '%s' "$body"

  if [[ $curl_rc -ne 0 ]]; then
    return 1
  fi

  code="$(
    printf '%s' "$body" \
      | grep -oE '"code"[[:space:]]*:[[:space:]]*-?[0-9]+' \
      | head -n 1 \
      | grep -oE -- '-?[0-9]+$' || true
  )"
  if [[ "$code" == "0" ]]; then
    return 0
  fi
  if [[ "$code" == "19024" ]]; then
    return 2
  fi
  return 1
}

count=1
while true; do
  result="$(call_api "$cv_feishu_url" "$cv_message_str")"
  rc=$?

  if [[ $rc -eq 0 ]]; then
    log_success_message "${result}| ${cv_feishu_url}| ${cv_feishu_qun_name}| ${cv_message_str}"
    printf '%s\n' "$result"
    exit 0
  fi

  if [[ $rc -eq 2 ]]; then
    log_message "飞书返回关键词未命中(19024)，不再重试。群=${cv_feishu_qun_name} 返回=${result}"
    printf '%s\n' "$result"
    exit 2
  fi

  if [[ "$count" -ge "$MAX_RETRY" ]]; then
    log_message "达到${MAX_RETRY}次，退出循环！群=${cv_feishu_qun_name} 返回=${result}"
    printf '%s\n' "$result"
    exit 1
  fi

  log_message "睡眠等待下一次循环！第${count}次 群=${cv_feishu_qun_name}"
  sleep "$SLEEP_SECONDS"
  count=$((count + 1))
done
