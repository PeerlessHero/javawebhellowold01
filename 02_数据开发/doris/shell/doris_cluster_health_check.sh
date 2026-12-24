#!/usr/bin/env bash
# 生产 Doris 集群巡检：连通、FE/BE、磁盘、内存、Tablet、Compaction、
# 均衡、查询、导入、事务。每次结果写入快照，下次运行自动对比是否提升。
#
# 用法：
#   export DORIS_PASS='你的密码'
#   bash doris_cluster_health_check.sh
#
# 可选环境变量见下方「连接配置」「阈值」。
# 依赖：mysql 客户端。本机需能访问 FE 查询端口。
set -uo pipefail

########################################
# 连接配置（可用环境变量覆盖）
########################################
DORIS_HOST="${DORIS_HOST:-10.10.27.9}"
DORIS_PORT="${DORIS_PORT:-6033}"
DORIS_USER="${DORIS_USER:-etl}"
DORIS_PASS="${DORIS_PASS:-}"
DORIS_DB="${DORIS_DB:-test}"

########################################
# 快照与阈值
########################################
SNAPSHOT_DIR="${SNAPSHOT_DIR:-/tmp/doris_cluster_health}"
KEEP_SNAPSHOTS="${KEEP_SNAPSHOTS:-30}"

DISK_WARN_PCT="${DISK_WARN_PCT:-80}"
DISK_CRIT_PCT="${DISK_CRIT_PCT:-90}"
MEM_WARN_PCT="${MEM_WARN_PCT:-85}"
COMPACTION_WARN="${COMPACTION_WARN:-100}"
COMPACTION_CRIT="${COMPACTION_CRIT:-500}"
PROBE_WARN_MS="${PROBE_WARN_MS:-1000}"
RUNNING_QUERY_WARN="${RUNNING_QUERY_WARN:-50}"
QUERY_TIME_WARN_SEC="${QUERY_TIME_WARN_SEC:-60}"

MYSQL_BIN="${MYSQL_BIN:-mysql}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-8}"

########################################
# 内部状态
########################################
RUN_TS=""
RUN_DIR=""
LATEST_LINK="${SNAPSHOT_DIR}/latest"
PREV_METRICS=""
ISSUES=()
WARNS=()
OKS=()

log() { printf '%s\n' "$*"; }
section() {
  log ""
  log "======== $* ========"
}

add_issue() { ISSUES+=("$1"); log "  [异常] $1"; }
add_warn()  { WARNS+=("$1");  log "  [关注] $1"; }
add_ok()    { OKS+=("$1");    log "  [正常] $1"; }

now_ms() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
  else
    echo $(( $(date +%s) * 1000 ))
  fi
}

# 去掉百分号、空格，得到纯数字；失败返回空
to_number() {
  local raw="${1:-}"
  raw="${raw//%/}"
  raw="${raw// /}"
  raw="${raw//,/}"
  if [[ "${raw}" =~ ^-?[0-9]+([.][0-9]+)?$ ]]; then
    printf '%s\n' "${raw}"
  fi
}

# 容量字符串转 GB 近似值，便于对比。无法解析则空。
to_gb() {
  local raw="${1:-}"
  local num unit
  raw="${raw// /}"
  raw="${raw//,/}"
  if [[ "${raw}" =~ ^([0-9]+([.][0-9]+)?)([KMGTP]B?|B)?$ ]]; then
    num="${BASH_REMATCH[1]}"
    unit="${BASH_REMATCH[3]:-B}"
    awk -v n="${num}" -v u="${unit}" 'BEGIN {
      u = toupper(u)
      if (u == "B" || u == "") f = 1/1024/1024/1024
      else if (u == "KB" || u == "K") f = 1/1024/1024
      else if (u == "MB" || u == "M") f = 1/1024
      else if (u == "GB" || u == "G") f = 1
      else if (u == "TB" || u == "T") f = 1024
      else if (u == "PB" || u == "P") f = 1024*1024
      else f = 0
      if (f > 0) printf "%.3f\n", n * f
    }'
  fi
}

mysql_cmd() {
  MYSQL_PWD="${DORIS_PASS}" "${MYSQL_BIN}" \
    --connect-timeout="${CONNECT_TIMEOUT}" \
    --default-character-set=utf8mb4 \
    -h "${DORIS_HOST}" \
    -P "${DORIS_PORT}" \
    -u "${DORIS_USER}" \
    -D "${DORIS_DB}" \
    --batch --raw \
    "$@"
}

# 执行 SQL，成功则把带表头的结果写到 $2，失败写错误到 $2.err
run_sql() {
  local sql="$1"
  local out="$2"
  if mysql_cmd -e "${sql}" >"${out}" 2>"${out}.err"; then
    return 0
  fi
  return 1
}

header_line() {
  local file="$1"
  [[ -s "${file}" ]] || return 1
  head -n 1 "${file}"
}

col_index() {
  local header="$1"
  local name="$2"
  awk -v name="${name}" 'BEGIN { FS = "\t" }
    {
      for (i = 1; i <= NF; i++) {
        if (tolower($i) == tolower(name)) { print i; exit }
      }
    }' <<<"${header}"
}

# 按候选列名找第一个存在的列号
col_index_any() {
  local header="$1"
  shift
  local name idx
  for name in "$@"; do
    idx="$(col_index "${header}" "${name}")"
    if [[ -n "${idx}" ]]; then
      printf '%s\n' "${idx}"
      return 0
    fi
  done
  return 1
}

metric_set() {
  local key="$1"
  local val="$2"
  printf '%s=%s\n' "${key}" "${val}" >>"${RUN_DIR}/metrics.env"
}

metric_get_file() {
  local file="$1"
  local key="$2"
  [[ -f "${file}" ]] || return 1
  awk -F= -v k="${key}" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "${file}"
}

print_table() {
  local file="$1"
  if [[ -s "${file}" ]]; then
    column -t -s $'\t' "${file}" 2>/dev/null || cat "${file}"
  else
    log "  （无输出）"
  fi
}

need_mysql() {
  if ! command -v "${MYSQL_BIN}" >/dev/null 2>&1; then
    log "找不到 mysql 客户端：${MYSQL_BIN}"
    log "请先安装 mysql client，或设置 MYSQL_BIN=/path/to/mysql"
    exit 2
  fi
  if [[ -z "${DORIS_PASS}" ]]; then
    log "未设置 DORIS_PASS。请先执行：export DORIS_PASS='你的密码'"
    exit 2
  fi
}

########################################
# 1. 连通与版本
########################################
check_connect() {
  section "1. 连通与版本"
  local t0 t1 ms
  t0="$(now_ms)"
  if ! run_sql "SELECT 1" "${RUN_DIR}/select1.tsv"; then
    log "  连接失败：${DORIS_USER}@${DORIS_HOST}:${DORIS_PORT}/${DORIS_DB}"
    cat "${RUN_DIR}/select1.tsv.err" 2>/dev/null || true
    metric_set connect_ok 0
    add_issue "无法连接 Doris ${DORIS_HOST}:${DORIS_PORT}"
    return 1
  fi
  t1="$(now_ms)"
  ms=$((t1 - t0))
  metric_set connect_ok 1
  metric_set probe_ms "${ms}"
  log "  SELECT 1 耗时 ${ms} ms"
  if (( ms >= PROBE_WARN_MS )); then
    add_warn "连通探测偏慢：${ms} ms（阈值 ${PROBE_WARN_MS} ms）"
  else
    add_ok "连通正常，探测 ${ms} ms"
  fi

  if run_sql "SELECT VERSION()" "${RUN_DIR}/version.tsv"; then
    local ver
    ver="$(awk 'NR==2 { print; exit }' "${RUN_DIR}/version.tsv")"
    metric_set doris_version "${ver}"
    log "  版本：${ver}"
  fi
  return 0
}

########################################
# 2. FE
########################################
check_frontends() {
  section "2. FE 节点"
  local file="${RUN_DIR}/frontends.tsv"
  if ! run_sql "SHOW FRONTENDS" "${file}"; then
    add_warn "SHOW FRONTENDS 执行失败（账号可能无权限）"
    cat "${file}.err" 2>/dev/null || true
    return 0
  fi
  print_table "${file}"

  local header alive_idx master_idx join_idx err_idx
  header="$(header_line "${file}")"
  alive_idx="$(col_index_any "${header}" Alive IsAlive || true)"
  master_idx="$(col_index_any "${header}" IsMaster || true)"
  join_idx="$(col_index_any "${header}" Join || true)"
  err_idx="$(col_index_any "${header}" ErrMsg || true)"

  local total=0 alive=0 master=0 dead=0
  local line a m j e
  while IFS= read -r line; do
    [[ -z "${line}" ]] && continue
    total=$((total + 1))
    a=""; m=""; j=""; e=""
    [[ -n "${alive_idx}" ]] && a="$(awk -F'\t' -v i="${alive_idx}" '{ print $i }' <<<"${line}")"
    [[ -n "${master_idx}" ]] && m="$(awk -F'\t' -v i="${master_idx}" '{ print $i }' <<<"${line}")"
    [[ -n "${join_idx}" ]] && j="$(awk -F'\t' -v i="${join_idx}" '{ print $i }' <<<"${line}")"
    [[ -n "${err_idx}" ]] && e="$(awk -F'\t' -v i="${err_idx}" '{ print $i }' <<<"${line}")"
    if [[ "${a}" =~ ^(true|TRUE|1|Yes|YES)$ ]]; then
      alive=$((alive + 1))
    else
      dead=$((dead + 1))
    fi
    if [[ "${m}" =~ ^(true|TRUE|1|Yes|YES)$ ]]; then
      master=$((master + 1))
    fi
    if [[ -n "${e}" && "${e}" != "NULL" ]]; then
      add_warn "FE ErrMsg：${e}"
    fi
    if [[ -n "${j}" && ! "${j}" =~ ^(true|TRUE|1|Yes|YES)$ ]]; then
      add_warn "FE 未 Join：${line}"
    fi
  done < <(tail -n +2 "${file}")

  metric_set fe_total "${total}"
  metric_set fe_alive "${alive}"
  metric_set fe_dead "${dead}"
  metric_set fe_master "${master}"
  log "  FE 总数 ${total}，存活 ${alive}，宕机 ${dead}，Master ${master}"
  if (( total == 0 )); then
    add_issue "未读到任何 FE"
  elif (( dead > 0 )); then
    add_issue "有 ${dead} 个 FE 不存活"
  elif (( master != 1 )); then
    add_warn "Master 数量为 ${master}，期望 1"
  else
    add_ok "FE 全部存活，Master 唯一"
  fi
}

########################################
# 3. BE：存活、磁盘、Tablet 数
########################################
check_backends() {
  section "3. BE 节点 / 磁盘"
  local file="${RUN_DIR}/backends.tsv"
  if ! run_sql "SHOW BACKENDS" "${file}"; then
    add_issue "SHOW BACKENDS 执行失败"
    cat "${file}.err" 2>/dev/null || true
    return 0
  fi
  print_table "${file}"

  local header
  header="$(header_line "${file}")"
  local alive_idx used_idx maxdisk_idx tablet_idx err_idx data_idx totalcap_idx mem_idx
  alive_idx="$(col_index_any "${header}" Alive || true)"
  used_idx="$(col_index_any "${header}" UsedPct || true)"
  maxdisk_idx="$(col_index_any "${header}" MaxDiskUsedPct || true)"
  tablet_idx="$(col_index_any "${header}" TabletNum || true)"
  err_idx="$(col_index_any "${header}" ErrMsg || true)"
  data_idx="$(col_index_any "${header}" DataUsedCapacity || true)"
  totalcap_idx="$(col_index_any "${header}" TotalCapacity || true)"
  mem_idx="$(col_index_any "${header}" MemUsedPct MemoryUsedPct || true)"

  local total=0 alive=0 dead=0 tablets=0
  local disk_max="" disk_sum=0 disk_n=0
  local mem_max=""
  local line a u md t e mem
  while IFS= read -r line; do
    [[ -z "${line}" ]] && continue
    total=$((total + 1))
    a=""; u=""; md=""; t=""; e=""; mem=""
    [[ -n "${alive_idx}" ]] && a="$(awk -F'\t' -v i="${alive_idx}" '{ print $i }' <<<"${line}")"
    [[ -n "${used_idx}" ]] && u="$(to_number "$(awk -F'\t' -v i="${used_idx}" '{ print $i }' <<<"${line}")")"
    [[ -n "${maxdisk_idx}" ]] && md="$(to_number "$(awk -F'\t' -v i="${maxdisk_idx}" '{ print $i }' <<<"${line}")")"
    [[ -n "${tablet_idx}" ]] && t="$(to_number "$(awk -F'\t' -v i="${tablet_idx}" '{ print $i }' <<<"${line}")")"
    [[ -n "${err_idx}" ]] && e="$(awk -F'\t' -v i="${err_idx}" '{ print $i }' <<<"${line}")"
    [[ -n "${mem_idx}" ]] && mem="$(to_number "$(awk -F'\t' -v i="${mem_idx}" '{ print $i }' <<<"${line}")")"

    if [[ "${a}" =~ ^(true|TRUE|1|Yes|YES)$ ]]; then
      alive=$((alive + 1))
    else
      dead=$((dead + 1))
    fi
    [[ -n "${t}" ]] && tablets=$((tablets + ${t%.*}))

    local pct="${md:-${u}}"
    if [[ -n "${pct}" ]]; then
      disk_n=$((disk_n + 1))
      disk_sum="$(awk -v s="${disk_sum}" -v p="${pct}" 'BEGIN { printf "%.4f", s + p }')"
      if [[ -z "${disk_max}" ]] || awk -v a="${pct}" -v b="${disk_max}" 'BEGIN { exit !(a > b) }'; then
        disk_max="${pct}"
      fi
      if awk -v a="${pct}" -v b="${DISK_CRIT_PCT}" 'BEGIN { exit !(a >= b) }'; then
        add_issue "BE 磁盘使用率 ${pct}% 达到严重阈值 ${DISK_CRIT_PCT}%"
      elif awk -v a="${pct}" -v b="${DISK_WARN_PCT}" 'BEGIN { exit !(a >= b) }'; then
        add_warn "BE 磁盘使用率 ${pct}% 达到告警阈值 ${DISK_WARN_PCT}%"
      fi
    fi
    if [[ -n "${mem}" ]]; then
      if [[ -z "${mem_max}" ]] || awk -v a="${mem}" -v b="${mem_max}" 'BEGIN { exit !(a > b) }'; then
        mem_max="${mem}"
      fi
      if awk -v a="${mem}" -v b="${MEM_WARN_PCT}" 'BEGIN { exit !(a >= b) }'; then
        add_warn "BE 内存使用率 ${mem}% 达到阈值 ${MEM_WARN_PCT}%"
      fi
    fi
    if [[ -n "${e}" && "${e}" != "NULL" ]]; then
      add_warn "BE ErrMsg：${e}"
    fi
  done < <(tail -n +2 "${file}")

  local disk_avg=""
  if (( disk_n > 0 )); then
    disk_avg="$(awk -v s="${disk_sum}" -v n="${disk_n}" 'BEGIN { printf "%.2f", s / n }')"
  fi

  metric_set be_total "${total}"
  metric_set be_alive "${alive}"
  metric_set be_dead "${dead}"
  metric_set be_tablet_num "${tablets}"
  metric_set disk_max_pct "${disk_max}"
  metric_set disk_avg_pct "${disk_avg}"
  metric_set mem_max_pct "${mem_max}"

  log "  BE 总数 ${total}，存活 ${alive}，宕机 ${dead}，Tablet 合计 ${tablets}"
  log "  磁盘最大使用率 ${disk_max:-未知}% ，平均 ${disk_avg:-未知}%"
  [[ -n "${mem_max}" ]] && log "  内存最大使用率 ${mem_max}%"

  if (( total == 0 )); then
    add_issue "未读到任何 BE"
  elif (( dead > 0 )); then
    add_issue "有 ${dead} 个 BE 不存活"
  else
    add_ok "BE 全部存活"
  fi
}

########################################
# 4. Tablet 健康
########################################
check_tablets() {
  section "4. Tablet / 副本健康"
  local file="${RUN_DIR}/statistic.tsv"
  if run_sql "SHOW PROC '/statistic'" "${file}"; then
    print_table "${file}"
    local header total_line
    header="$(header_line "${file}")"
    local uh_idx ic_idx tb_idx rp_idx bad_idx clone_idx
    uh_idx="$(col_index_any "${header}" UnhealthyTabletNum || true)"
    ic_idx="$(col_index_any "${header}" InconsistentTabletNum || true)"
    tb_idx="$(col_index_any "${header}" TabletNum || true)"
    rp_idx="$(col_index_any "${header}" ReplicaNum || true)"
    bad_idx="$(col_index_any "${header}" BadTabletNum || true)"
    clone_idx="$(col_index_any "${header}" CloningTabletNum || true)"

    # 优先取 DbName=Total 的汇总行，否则取最后一行
    total_line="$(awk -F'\t' 'BEGIN { IGNORECASE = 1 }
      NR == 1 { next }
      { last = $0 }
      $2 == "Total" || $1 == "Total" { print; found = 1; exit }
      END { if (!found && last != "") print last }
    ' "${file}")"

    local uh ic tb rp bad clone
    uh=""; ic=""; tb=""; rp=""; bad=""; clone=""
    [[ -n "${uh_idx}" ]] && uh="$(to_number "$(awk -F'\t' -v i="${uh_idx}" '{ print $i }' <<<"${total_line}")")"
    [[ -n "${ic_idx}" ]] && ic="$(to_number "$(awk -F'\t' -v i="${ic_idx}" '{ print $i }' <<<"${total_line}")")"
    [[ -n "${tb_idx}" ]] && tb="$(to_number "$(awk -F'\t' -v i="${tb_idx}" '{ print $i }' <<<"${total_line}")")"
    [[ -n "${rp_idx}" ]] && rp="$(to_number "$(awk -F'\t' -v i="${rp_idx}" '{ print $i }' <<<"${total_line}")")"
    [[ -n "${bad_idx}" ]] && bad="$(to_number "$(awk -F'\t' -v i="${bad_idx}" '{ print $i }' <<<"${total_line}")")"
    [[ -n "${clone_idx}" ]] && clone="$(to_number "$(awk -F'\t' -v i="${clone_idx}" '{ print $i }' <<<"${total_line}")")"

    metric_set tablet_num "${tb}"
    metric_set replica_num "${rp}"
    metric_set unhealthy_tablets "${uh}"
    metric_set inconsistent_tablets "${ic}"
    metric_set bad_tablets "${bad}"
    metric_set cloning_tablets "${clone}"

    log "  Tablet ${tb:-未知}，Replica ${rp:-未知}，不健康 ${uh:-未知}，不一致 ${ic:-未知}，坏副本 ${bad:-未知}，克隆中 ${clone:-未知}"
    if [[ -n "${uh}" ]] && awk -v a="${uh}" 'BEGIN { exit !(a > 0) }'; then
      add_issue "存在不健康 Tablet：${uh}"
    elif [[ -n "${uh}" ]]; then
      add_ok "无不健康 Tablet"
    fi
    if [[ -n "${ic}" ]] && awk -v a="${ic}" 'BEGIN { exit !(a > 0) }'; then
      add_warn "存在不一致 Tablet：${ic}"
    fi
    if [[ -n "${bad}" ]] && awk -v a="${bad}" 'BEGIN { exit !(a > 0) }'; then
      add_issue "存在坏 Tablet：${bad}"
    fi
  else
    add_warn "SHOW PROC '/statistic' 失败"
    cat "${file}.err" 2>/dev/null || true
  fi

  local health="${RUN_DIR}/tablet_health.tsv"
  if run_sql "SHOW PROC '/cluster_health/tablet_health'" "${health}"; then
    log "  cluster_health/tablet_health："
    print_table "${health}"
  fi
}

########################################
# 5. Compaction
########################################
check_compaction() {
  section "5. Compaction"
  local file="${RUN_DIR}/compactions.tsv"
  if ! run_sql "SHOW PROC '/compactions'" "${file}"; then
    add_warn "SHOW PROC '/compactions' 失败，尝试各 BE 明细"
    cat "${file}.err" 2>/dev/null || true
  else
    print_table "${file}"
  fi

  local max_score=""
  if [[ -s "${file}" ]]; then
    max_score="$(awk -F'\t' '
      NR == 1 {
        for (i = 1; i <= NF; i++) {
          h = tolower($i)
          if (h ~ /compaction/ || h ~ /score/) cols[++n] = i
        }
        next
      }
      {
        for (c = 1; c <= n; c++) {
          v = $cols[c]
          gsub(/%/, "", v)
          if (v ~ /^[0-9]+([.][0-9]+)?$/) {
            if (max == "" || v + 0 > max + 0) max = v
          }
        }
      }
      END { if (max != "") print max }
    ' "${file}")"
  fi

  metric_set compaction_max "${max_score}"
  if [[ -z "${max_score}" ]]; then
    add_warn "未能解析 Compaction 分数，请直接看上方原始输出"
    return 0
  fi
  log "  Compaction 最大分数 ${max_score}"
  if awk -v a="${max_score}" -v b="${COMPACTION_CRIT}" 'BEGIN { exit !(a >= b) }'; then
    add_issue "Compaction 分数 ${max_score} 达到严重阈值 ${COMPACTION_CRIT}"
  elif awk -v a="${max_score}" -v b="${COMPACTION_WARN}" 'BEGIN { exit !(a >= b) }'; then
    add_warn "Compaction 分数 ${max_score} 达到告警阈值 ${COMPACTION_WARN}"
  else
    add_ok "Compaction 分数正常（最大 ${max_score}）"
  fi
}

########################################
# 6. 集群均衡
########################################
check_balance() {
  section "6. 集群均衡"
  local file="${RUN_DIR}/cluster_balance.tsv"
  if run_sql "SHOW PROC '/cluster_balance'" "${file}"; then
    print_table "${file}"
    if grep -Eiq 'true|running|pending' "${file}"; then
      add_warn "cluster_balance 输出中出现 running/pending/true，请核对是否仍在搬迁"
    else
      add_ok "已采集 cluster_balance"
    fi
  else
    add_warn "SHOW PROC '/cluster_balance' 失败"
    cat "${file}.err" 2>/dev/null || true
  fi

  local sched="${RUN_DIR}/cluster_balance_sched.tsv"
  if run_sql "SHOW PROC '/cluster_balance/schedules'" "${sched}"; then
    log "  正在调度的均衡任务："
    print_table "${sched}"
    local n
    n="$(awk 'NR>1 { c++ } END { print c+0 }' "${sched}")"
    metric_set balance_schedules "${n}"
    if (( n > 0 )); then
      add_warn "当前有 ${n} 条均衡调度"
    fi
  fi
}

########################################
# 7. 查询
########################################
check_queries() {
  section "7. 当前查询"
  local file="${RUN_DIR}/processlist.tsv"
  if ! run_sql "SHOW PROCESSLIST" "${file}"; then
    if ! run_sql "SHOW FULL PROCESSLIST" "${file}"; then
      add_warn "SHOW PROCESSLIST 失败"
      cat "${file}.err" 2>/dev/null || true
      return 0
    fi
  fi

  local header cmd_idx time_idx info_idx
  header="$(header_line "${file}")"
  cmd_idx="$(col_index_any "${header}" Command || true)"
  time_idx="$(col_index_any "${header}" Time || true)"
  info_idx="$(col_index_any "${header}" Info || true)"

  local total=0 running=0 slow=0
  local line cmd t info
  while IFS= read -r line; do
    [[ -z "${line}" ]] && continue
    total=$((total + 1))
    cmd=""; t=""; info=""
    [[ -n "${cmd_idx}" ]] && cmd="$(awk -F'\t' -v i="${cmd_idx}" '{ print $i }' <<<"${line}")"
    [[ -n "${time_idx}" ]] && t="$(to_number "$(awk -F'\t' -v i="${time_idx}" '{ print $i }' <<<"${line}")")"
    [[ -n "${info_idx}" ]] && info="$(awk -F'\t' -v i="${info_idx}" '{ print $i }' <<<"${line}")"
    if [[ "${cmd}" != "Sleep" && -n "${info}" && "${info}" != "NULL" ]]; then
      running=$((running + 1))
      if [[ -n "${t}" ]] && awk -v a="${t}" -v b="${QUERY_TIME_WARN_SEC}" 'BEGIN { exit !(a >= b) }'; then
        slow=$((slow + 1))
        add_warn "慢查询 ${t}s：${info:0:120}"
      fi
    fi
  done < <(tail -n +2 "${file}")

  metric_set process_total "${total}"
  metric_set running_queries "${running}"
  metric_set slow_queries "${slow}"
  log "  连接 ${total}，正在执行 ${running}，超过 ${QUERY_TIME_WARN_SEC}s 的 ${slow}"
  if (( running >= RUNNING_QUERY_WARN )); then
    add_warn "正在执行的查询 ${running} 达到阈值 ${RUNNING_QUERY_WARN}"
  elif (( slow > 0 )); then
    add_warn "存在 ${slow} 条慢查询"
  else
    add_ok "当前查询压力正常"
  fi

  local cq="${RUN_DIR}/current_queries.tsv"
  if run_sql "SHOW PROC '/current_queries'" "${cq}"; then
    log "  current_queries："
    print_table "${cq}"
  fi
}

########################################
# 8. 导入与事务
########################################
check_load_and_txn() {
  section "8. 导入 / Routine Load / 事务"
  local loadf="${RUN_DIR}/load.tsv"
  if run_sql "SHOW LOAD" "${loadf}"; then
    print_table "${loadf}"
    local header state_idx
    header="$(header_line "${loadf}")"
    state_idx="$(col_index_any "${header}" State || true)"
    local pending=0 cancelled=0 finished=0
    local line st
    if [[ -n "${state_idx}" ]]; then
      while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        st="$(awk -F'\t' -v i="${state_idx}" '{ print $i }' <<<"${line}")"
        case "${st}" in
          PENDING|ETL|LOADING|QUEUEING) pending=$((pending + 1)) ;;
          CANCELLED) cancelled=$((cancelled + 1)) ;;
          FINISHED) finished=$((finished + 1)) ;;
        esac
      done < <(tail -n +2 "${loadf}")
    fi
    metric_set load_pending "${pending}"
    metric_set load_cancelled "${cancelled}"
    metric_set load_finished "${finished}"
    log "  LOAD：进行中 ${pending}，取消 ${cancelled}，完成 ${finished}"
    if (( cancelled > 0 )); then
      add_warn "SHOW LOAD 中有 ${cancelled} 条 CANCELLED"
    fi
  else
    add_warn "SHOW LOAD 失败"
    cat "${loadf}.err" 2>/dev/null || true
  fi

  local rl="${RUN_DIR}/routine_load.tsv"
  if run_sql "SHOW ROUTINE LOAD" "${rl}"; then
    log "  ROUTINE LOAD："
    print_table "${rl}"
    local header state_idx paused=0 running=0
    header="$(header_line "${rl}")"
    state_idx="$(col_index_any "${header}" State || true)"
    local line st
    if [[ -n "${state_idx}" ]]; then
      while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        st="$(awk -F'\t' -v i="${state_idx}" '{ print $i }' <<<"${line}")"
        case "${st}" in
          PAUSED|CANCELLED|STOPPED) paused=$((paused + 1)) ;;
          RUNNING|NEED_SCHEDULE) running=$((running + 1)) ;;
        esac
      done < <(tail -n +2 "${rl}")
    fi
    metric_set routine_running "${running}"
    metric_set routine_paused "${paused}"
    log "  Routine Load：运行 ${running}，暂停/停止 ${paused}"
    if (( paused > 0 )); then
      add_warn "有 ${paused} 个 Routine Load 处于暂停或停止"
    fi
  else
    log "  SHOW ROUTINE LOAD 不可用或无权限"
  fi

  local txn="${RUN_DIR}/transactions.tsv"
  if run_sql "SHOW PROC '/transactions'" "${txn}"; then
    log "  transactions："
    print_table "${txn}"
  fi
}

########################################
# 9. 资源组（有则采集）
########################################
check_workload() {
  section "9. 资源组"
  local file="${RUN_DIR}/workload_groups.tsv"
  if run_sql "SHOW WORKLOAD GROUPS" "${file}"; then
    print_table "${file}"
    add_ok "已采集 WORKLOAD GROUPS"
  else
    log "  SHOW WORKLOAD GROUPS 不可用，跳过"
  fi
}

########################################
# 对比上次快照
########################################
compare_with_previous() {
  section "10. 与上次快照对比"
  if [[ -z "${PREV_METRICS}" || ! -f "${PREV_METRICS}" ]]; then
    log "  没有上次快照。本次结果已保存，下次再跑即可判断是否提升。"
    metric_set compare_result "首次采集"
    return 0
  fi

  log "  上次快照：${PREV_METRICS}"
  local improved=0 worsened=0 flat=0
  # key|方向  lower=越小越好  higher=越大越好
  local spec key dir old new
  local specs=(
    "fe_alive|higher"
    "fe_dead|lower"
    "be_alive|higher"
    "be_dead|lower"
    "disk_max_pct|lower"
    "disk_avg_pct|lower"
    "mem_max_pct|lower"
    "unhealthy_tablets|lower"
    "inconsistent_tablets|lower"
    "bad_tablets|lower"
    "cloning_tablets|lower"
    "compaction_max|lower"
    "running_queries|lower"
    "slow_queries|lower"
    "load_pending|lower"
    "load_cancelled|lower"
    "routine_paused|lower"
    "probe_ms|lower"
    "balance_schedules|lower"
  )

  for spec in "${specs[@]}"; do
    key="${spec%%|*}"
    dir="${spec##*|}"
    old="$(metric_get_file "${PREV_METRICS}" "${key}" || true)"
    new="$(metric_get_file "${RUN_DIR}/metrics.env" "${key}" || true)"
    [[ -z "${old}" || -z "${new}" ]] && continue
    [[ "${old}" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || continue
    [[ "${new}" =~ ^-?[0-9]+([.][0-9]+)?$ ]] || continue

    local trend
    trend="$(awk -v o="${old}" -v n="${new}" -v d="${dir}" 'BEGIN {
      diff = n - o
      if (diff < 0) diff = -diff
      # 相对变化小于 1% 且绝对差很小，视为持平
      base = (o < 0 ? -o : o)
      eps = (base * 0.01)
      if (eps < 0.05) eps = 0.05
      if (diff <= eps) { print "flat"; exit }
      if (d == "lower") print (n < o ? "up" : "down")
      else print (n > o ? "up" : "down")
    }')"

    case "${trend}" in
      up)
        improved=$((improved + 1))
        log "  [提升] ${key}: ${old} -> ${new}"
        ;;
      down)
        worsened=$((worsened + 1))
        log "  [下降] ${key}: ${old} -> ${new}"
        ;;
      *)
        flat=$((flat + 1))
        log "  [持平] ${key}: ${old} -> ${new}"
        ;;
    esac
  done

  local verdict
  if (( improved == 0 && worsened == 0 )); then
    verdict="整体基本持平"
  elif (( improved > worsened )); then
    verdict="整体有所提升"
  elif (( worsened > improved )); then
    verdict="整体有所下降"
  else
    verdict="有升有降，整体基本持平"
  fi
  metric_set compare_improved "${improved}"
  metric_set compare_worsened "${worsened}"
  metric_set compare_flat "${flat}"
  metric_set compare_result "${verdict}"
  log ""
  log "  对比结论：${verdict}（提升 ${improved} 项，下降 ${worsened} 项，持平 ${flat} 项）"
}

########################################
# 总结
########################################
print_summary() {
  section "11. 总结"
  local issue_n="${#ISSUES[@]}"
  local warn_n="${#WARNS[@]}"
  local health
  if (( issue_n > 0 )); then
    health="当前仍有异常"
  elif (( warn_n > 0 )); then
    health="当前可用，但有关注项"
  else
    health="当前整体正常"
  fi
  metric_set health_result "${health}"
  metric_set issue_count "${issue_n}"
  metric_set warn_count "${warn_n}"

  log "  当前健康：${health}"
  log "  异常 ${issue_n} 项，关注 ${warn_n} 项"
  local x
  if (( issue_n > 0 )); then
    log "  异常明细："
    for x in "${ISSUES[@]}"; do log "    - ${x}"; done
  fi
  if (( warn_n > 0 )); then
    log "  关注明细："
    for x in "${WARNS[@]}"; do log "    - ${x}"; done
  fi

  local verdict
  verdict="$(metric_get_file "${RUN_DIR}/metrics.env" compare_result || true)"
  log "  相对上次：${verdict:-未对比}"
  log "  本次快照：${RUN_DIR}"
  log "  指标文件：${RUN_DIR}/metrics.env"
}

save_latest_and_rotate() {
  ln -sfn "${RUN_DIR}" "${LATEST_LINK}"
  # 只保留最近 KEEP_SNAPSHOTS 次
  local extra
  extra="$(ls -1dt "${SNAPSHOT_DIR}"/run_* 2>/dev/null | tail -n +"$((KEEP_SNAPSHOTS + 1))" || true)"
  if [[ -n "${extra}" ]]; then
    # 路径由本脚本生成，按行删除旧目录
    while IFS= read -r d; do
      [[ -n "${d}" && "${d}" == "${SNAPSHOT_DIR}/run_"* ]] && rm -rf "${d}"
    done <<<"${extra}"
  fi
}

main() {
  need_mysql
  RUN_TS="$(date '+%Y%m%d_%H%M%S')_$(now_ms)"
  RUN_DIR="${SNAPSHOT_DIR}/run_${RUN_TS}"
  mkdir -p "${RUN_DIR}"
  : >"${RUN_DIR}/metrics.env"
  metric_set run_ts "${RUN_TS}"
  metric_set doris_host "${DORIS_HOST}"
  metric_set doris_port "${DORIS_PORT}"

  if [[ -L "${LATEST_LINK}" || -d "${LATEST_LINK}" ]]; then
    if [[ -f "${LATEST_LINK}/metrics.env" ]]; then
      PREV_METRICS="${LATEST_LINK}/metrics.env"
    fi
  fi

  log "Doris 集群巡检  ${RUN_TS}"
  log "目标 ${DORIS_USER}@${DORIS_HOST}:${DORIS_PORT}/${DORIS_DB}"
  log "快照目录 ${RUN_DIR}"

  if ! check_connect; then
    print_summary
    save_latest_and_rotate
    exit 1
  fi

  check_frontends
  check_backends
  check_tablets
  check_compaction
  check_balance
  check_queries
  check_load_and_txn
  check_workload
  compare_with_previous
  print_summary
  save_latest_and_rotate

  local issue_n
  issue_n="$(metric_get_file "${RUN_DIR}/metrics.env" issue_count || echo 0)"
  if [[ "${issue_n}" =~ ^[0-9]+$ ]] && (( issue_n > 0 )); then
    exit 1
  fi
  exit 0
}

main "$@"
