#!/usr/bin/env bash
# 读取 SQL 文件，按分区日查询 Doris，拼推送正文：
#   无数据：整段字符串为「当日无新增UPC」
#   有数据：
#     第1行：ds=YYYYMMDD
#     第2行：条形码、upc商品名称   （固定表头）
#     之后每行：条形码、upc商品名称（字段用顿号、分隔）
#     若总条数超过 MAX_DISPLAY_ROWS：只展示前 N 条，最后单独一行提示
# 多行揉成一个连续字符串，每行逻辑记录以 \r\n（回车换行）结尾。
#
# 用法：
#   sh /data/ksf/shell_sql/doris/sh/taobao_alert_01_query_barcode_upc_crlf.sh \
#      taobao_alert_01_select.sql \
#      20261215
#   # 第二参数也可带时分秒：20261215120000 → 截前 8 位 → data_date=2026-12-15
#
# 参数：
#   $1  SQL 文件名（相对 SQL_DIR）或绝对路径；文件内为查询，返回两列：条形码、upc商品名称
#   $2  日期参数；截取前 8 位 YYYYMMDD，再转成 10 位 YYYY-MM-DD 作为 ${data_date}
#       同时仍替换 ${ds_pt}/${ds} 为 8 位 YYYYMMDD
set -euo pipefail

########################################
# Doris 连接配置（按环境改这里）
########################################
DORIS_HOST="${DORIS_HOST:-127.0.0.1}"
DORIS_PORT="${DORIS_PORT:-9030}"
DORIS_USER="${DORIS_USER:-root}"
DORIS_PASS="${DORIS_PASS:-请填写密码}"
DORIS_DB="${DORIS_DB:-请填写库名}"

# 明细最大展示条数（可改；也可用环境变量 MAX_DISPLAY_ROWS 覆盖）
MAX_DISPLAY_ROWS="${MAX_DISPLAY_ROWS:-50}"

# SQL 目录：默认取本脚本同级上一级的 sql/，服务器可改成 /data/ksf/shell_sql/doris/sql
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SQL_DIR="${SQL_DIR:-${SCRIPT_DIR}/../sql}"

# 输出文件（可选）。留空则只打 stdout
OUT_FILE="${OUT_FILE:-}"

########################################
# 参数校验
########################################
if [[ $# -lt 2 ]]; then
  echo "用法: $0 <sql文件> <日期参数>" >&2
  echo "示例: $0 taobao_alert_01_select.sql 20261215" >&2
  echo "      $0 taobao_alert_01_select.sql 20261215120000   # 截前8位后转 \${data_date}=2026-12-15" >&2
  exit 1
fi

SQL_ARG="$1"
DATE_RAW="$2"

if [[ "$SQL_ARG" = /* ]]; then
  SQL_FILE="$SQL_ARG"
else
  SQL_FILE="${SQL_DIR}/${SQL_ARG}"
fi

if [[ ! -f "$SQL_FILE" ]]; then
  echo "找不到 SQL 文件: ${SQL_FILE}" >&2
  exit 1
fi

# 第二参数：截取前 8 位 → ds_pt；再转 10 位 YYYY-MM-DD → data_date
DS_PT="${DATE_RAW:0:8}"
if ! [[ "$DS_PT" =~ ^[0-9]{8}$ ]]; then
  echo "第二参数前 8 位应为 YYYYMMDD，例如 20261215，当前: ${DATE_RAW}" >&2
  exit 1
fi
DATA_DATE="${DS_PT:0:4}-${DS_PT:4:2}-${DS_PT:6:2}"

if ! command -v mysql >/dev/null 2>&1; then
  echo "未找到 mysql 客户端（Doris 走 MySQL 协议）。请先安装 mysql 客户端。" >&2
  exit 1
fi

########################################
# 加载 SQL，替换分区变量，多行空白压成便于执行的语句
########################################
SQL_RAW="$(cat "$SQL_FILE")"
SQL_READY="${SQL_RAW}"
# 10 位日期：${data_date} / {{data_date}}
SQL_READY="${SQL_READY//\$\{data_date\}/${DATA_DATE}}"
SQL_READY="${SQL_READY//\{\{data_date\}\}/${DATA_DATE}}"
# 8 位日期：${ds_pt} / ${ds}
SQL_READY="${SQL_READY//\$\{ds_pt\}/${DS_PT}}"
SQL_READY="${SQL_READY//\$\{ds\}/${DS_PT}}"
SQL_READY="${SQL_READY//\{\{ds_pt\}\}/${DS_PT}}"
SQL_READY="${SQL_READY//\{\{ds\}\}/${DS_PT}}"

# 去掉行尾注释后压空格，避免换行导致客户端解析问题；保留语义空格
SQL_ONELINE="$(
  printf '%s\n' "$SQL_READY" \
    | sed -E 's/--.*$//' \
    | tr '\n' ' ' \
    | sed -E 's/[[:space:]]+/ /g' \
    | sed -E 's/^ //;s/ $//'
)"

if [[ -z "$SQL_ONELINE" ]]; then
  echo "SQL 内容为空: ${SQL_FILE}" >&2
  exit 1
fi

########################################
# 查询 Doris：-N 不要表头，-B 制表符分隔，两列
########################################
TMP_TSV="$(mktemp)"
trap 'rm -f "$TMP_TSV"' EXIT

set +e
mysql \
  -h"${DORIS_HOST}" \
  -P"${DORIS_PORT}" \
  -u"${DORIS_USER}" \
  -p"${DORIS_PASS}" \
  -D"${DORIS_DB}" \
  --batch --raw --skip-column-names --default-character-set=utf8mb4 \
  -e "${SQL_ONELINE}" \
  >"$TMP_TSV" 2>"${TMP_TSV}.err"
MYSQL_RC=$?
set -e

if [[ $MYSQL_RC -ne 0 ]]; then
  echo "Doris 查询失败（exit=${MYSQL_RC}）:" >&2
  cat "${TMP_TSV}.err" >&2 || true
  rm -f "${TMP_TSV}.err"
  exit "$MYSQL_RC"
fi
rm -f "${TMP_TSV}.err"

########################################
# 推送正文（揉成一段字符串，每行结尾强制 CRLF）
# 无数据：当日无新增UPC
# 有数据：ds + 固定表头 + 明细（最多 MAX_DISPLAY_ROWS 条）
# 超过上限时末尾单独一行提示总条数
########################################
if ! [[ "$MAX_DISPLAY_ROWS" =~ ^[1-9][0-9]*$ ]]; then
  echo "MAX_DISPLAY_ROWS 必须为正整数，当前: ${MAX_DISPLAY_ROWS}" >&2
  exit 1
fi

TOTAL_CNT=0
SHOWN_CNT=0
DETAIL_BUF=""
while IFS=$'\t' read -r barcode upc_name || [[ -n "${barcode:-}" ]]; do
  barcode="${barcode%$'\r'}"
  upc_name="${upc_name%$'\r'}"
  if [[ -z "${barcode}${upc_name}" ]]; then
    continue
  fi
  TOTAL_CNT=$((TOTAL_CNT + 1))
  if [[ "$SHOWN_CNT" -lt "$MAX_DISPLAY_ROWS" ]]; then
    DETAIL_BUF+="${barcode}、${upc_name}"$'\r\n'
    SHOWN_CNT=$((SHOWN_CNT + 1))
  fi
done <"$TMP_TSV"

if [[ "$TOTAL_CNT" -eq 0 ]]; then
  OUT_BUF="当日无新增UPC"
else
  OUT_BUF="ds=${DS_PT}"$'\r\n'
  OUT_BUF+="条形码、upc商品名称"$'\r\n'
  OUT_BUF+="${DETAIL_BUF}"
  if [[ "$TOTAL_CNT" -gt "$MAX_DISPLAY_ROWS" ]]; then
    OUT_BUF+="当日新增UPC超过最大展示条数${MAX_DISPLAY_ROWS}条，总新增条数为：${TOTAL_CNT}，只展示前${MAX_DISPLAY_ROWS}条"$'\r\n'
  fi
fi

if [[ -n "$OUT_FILE" ]]; then
  # 二进制写出，保留 CRLF
  printf '%s' "$OUT_BUF" >"$OUT_FILE"
  echo "已写入: ${OUT_FILE}（字节数=$(wc -c <"$OUT_FILE")）" >&2
fi

# 最后打印拼接好的推送字符串
echo "===== 拼接字符串开始 =====" >&2
printf '%s' "$OUT_BUF"
echo >&2
echo "===== 拼接字符串结束 =====" >&2
echo "总记录数=${TOTAL_CNT}，展示条数=${SHOWN_CNT}，上限=${MAX_DISPLAY_ROWS}，字节数=${#OUT_BUF}" >&2
