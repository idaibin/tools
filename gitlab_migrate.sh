#!/usr/bin/env bash
# =============================================================================
# GitLab 递归迁移脚本
#
# 判断规则：
#   - URL 以 .git 结尾        → 单个项目
#   - URL 有路径但不以 .git 结尾 → 组（递归迁移）
#   - URL 只有 host            → 根目录（遍历所有项目）
#
# 用法:
#   # 迁移单个项目
#   ./gitlab_migrate.sh \
#     --src https://192.168.1.1/group/child/repo.git \
#     --src-token <A的Token> \
#     --dst https://10.0.0.1/group/child/repo.git \
#     --dst-token <B的Token>
#
#   # 迁移整个组（递归）
#   ./gitlab_migrate.sh \
#     --src https://192.168.1.1/group/child \
#     --src-token <A的Token> \
#     --dst https://10.0.0.1/new-group/child \
#     --dst-token <B的Token>
#
#   # 迁移整个实例（所有项目）
#   ./gitlab_migrate.sh \
#     --src https://192.168.1.1 \
#     --src-token <A的Token> \
#     --dst https://10.0.0.1 \
#     --dst-token <B的Token>
#
# 可选:
#   --with-tags   同时迁移 Tags
#   --dry-run     演练模式，只打印不执行
# =============================================================================

set -euo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; BLUE='\033[0;34m'; NC='\033[0m'
info()    { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*" >&2; exit 1; }
section() { echo -e "\n${BLUE}========== $* ==========${NC}"; }

# ---------- 从 .env 加载默认配置 ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "${SCRIPT_DIR}/.env" ]] && set -a && source "${SCRIPT_DIR}/.env" && set +a

# ---------- 参数解析（命令行可覆盖 .env） ----------
SRC_FULL="${SRC_FULL:-}"; SRC_TOKEN="${SRC_TOKEN:-}"
DST_FULL="${DST_FULL:-}"; DST_TOKEN="${DST_TOKEN:-}"
WITH_TAGS=false
DRY_RUN=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --src)       SRC_FULL="$2";  shift 2 ;;
    --src-token) SRC_TOKEN="$2"; shift 2 ;;
    --dst)       DST_FULL="$2";  shift 2 ;;
    --dst-token) DST_TOKEN="$2"; shift 2 ;;
    --with-tags) WITH_TAGS=true; shift ;;
    --dry-run)   DRY_RUN=true;   shift ;;
    *) error "未知参数: $1" ;;
  esac
done

[[ -z "$SRC_FULL"  ]] && error "缺少 --src"
[[ -z "$SRC_TOKEN" ]] && error "缺少 --src-token"
[[ -z "$DST_FULL"  ]] && error "缺少 --dst"
[[ -z "$DST_TOKEN" ]] && error "缺少 --dst-token"

# 去掉末尾 /
SRC_FULL="${SRC_FULL%/}"
DST_FULL="${DST_FULL%/}"

# ---------- 拆分 host 和 path ----------
split_url() {
  local url="$1" var_host="$2" var_path="$3"
  local host path
  host=$(echo "$url" | grep -oE '^https?://[^/]+')
  path="${url#$host}"
  path="${path#/}"   # 去掉开头的 /
  printf -v "$var_host" '%s' "$host"
  printf -v "$var_path" '%s' "$path"
}

split_url "$SRC_FULL" SRC_HOST SRC_PATH
split_url "$DST_FULL" DST_HOST DST_PATH

# ---------- 判断类型 ----------
# project: 路径以 .git 结尾
# group:   路径不为空且不以 .git 结尾
# root:    路径为空（只有 host）
detect_type() {
  local path="$1"
  if [[ -z "$path" ]]; then
    echo "root"
  elif [[ "$path" == *.git ]]; then
    echo "project"
  else
    echo "group"
  fi
}

SRC_TYPE=$(detect_type "$SRC_PATH")
DST_TYPE=$(detect_type "$DST_PATH")

export GIT_TERMINAL_PROMPT=0
# 内网自签名证书请取消注释：
# export GIT_SSL_NO_VERIFY=1

# ---------- 工具函数 ----------
urlencode() { echo "$1" | sed 's|/|%2F|g'; }

api_get() {
  local host="$1" token="$2" path="$3"
  curl -sk -H "PRIVATE-TOKEN: ${token}" "${host}/api/v4/${path}"
}

api_post() {
  local host="$1" token="$2" path="$3" data="$4"
  curl -sk -X POST \
    -H "PRIVATE-TOKEN: ${token}" \
    -H "Content-Type: application/json" \
    -d "$data" \
    "${host}/api/v4/${path}"
}

api_put() {
  local host="$1" token="$2" path="$3" data="$4"
  curl -sk -X PUT \
    -H "PRIVATE-TOKEN: ${token}" \
    -H "Content-Type: application/json" \
    -d "$data" \
    "${host}/api/v4/${path}"
}

json_field() {
  local json="$1" field="$2"
  echo "$json" | python3 -c "
import sys, json
try:
    d = json.load(sys.stdin)
    v = d.get('$field')
    print(v if v is not None else '')
except:
    print('')
"
}

# ---------- 确保 B 上组路径存在（逐级创建），返回最终 group id ----------
ensure_dst_group() {
  local path="$1"        # 如 gansu/jqfd/fan-model
  local description="${2:-}"

  # 先直接查
  local r gid
  r=$(api_get "$DST_HOST" "$DST_TOKEN" "groups/$(urlencode "$path")")
  gid=$(json_field "$r" "id")
  [[ -n "$gid" ]] && { echo "$gid"; return; }

  # 逐级创建
  local parent_id="" current=""
  IFS='/' read -ra parts <<< "$path"
  for part in "${parts[@]}"; do
    [[ -z "$part" ]] && continue
    current="${current:+$current/}$part"
    r=$(api_get "$DST_HOST" "$DST_TOKEN" "groups/$(urlencode "$current")")
    gid=$(json_field "$r" "id")
    if [[ -z "$gid" ]]; then
      info "  创建 B 组: $current"
      # 最后一层带描述
      local desc_part=""
      [[ "$current" == "$path" ]] && desc_part="$description"
      local body
      body=$(python3 -c "
import sys, json
data = {'name': sys.argv[1], 'path': sys.argv[1], 'visibility': 'private'}
if sys.argv[2]: data['parent_id'] = int(sys.argv[2])
if sys.argv[3]: data['description'] = sys.argv[3]
print(json.dumps(data))
" "$part" "$parent_id" "$desc_part")
      r=$(api_post "$DST_HOST" "$DST_TOKEN" "groups" "$body")
      gid=$(json_field "$r" "id")
      [[ -z "$gid" ]] && { warn "  创建组失败: $current"; echo ""; return; }
    fi
    parent_id="$gid"
  done
  echo "$parent_id"
}

# ---------- 确保 B 上项目存在，返回 project id ----------
ensure_dst_project() {
  local dst_path="$1"   # group/.../repo  （不含 .git）
  local ns_id="$2"
  local repo_name="$3"
  local description="${4:-}"

  local r pid
  r=$(api_get "$DST_HOST" "$DST_TOKEN" "projects/$(urlencode "$dst_path")")
  pid=$(json_field "$r" "id")
  [[ -n "$pid" ]] && { echo "$pid"; return; }

  info "  创建 B 项目: $dst_path"
  local body
  body=$(python3 -c "
import sys, json
data = {'name': sys.argv[1], 'path': sys.argv[1], 'namespace_id': int(sys.argv[2]), 'visibility': 'private'}
if sys.argv[3]: data['description'] = sys.argv[3]
print(json.dumps(data))
" "$repo_name" "$ns_id" "$description")
  r=$(api_post "$DST_HOST" "$DST_TOKEN" "projects" "$body")
  pid=$(json_field "$r" "id")
  [[ -z "$pid" ]] && { warn "  创建项目失败: $dst_path — $r"; echo ""; return; }
  echo "$pid"
}

# ---------- 推送代码 ----------
push_code() {
  local src_path="$1" dst_path="$2"
  # src_path / dst_path 均不含 .git 后缀

  if $DRY_RUN; then
    warn "  [DRY-RUN] ${SRC_HOST}/${src_path}.git → ${DST_HOST}/${dst_path}.git"
    return
  fi

  local work_dir
  work_dir=$(mktemp -d)
  local repo_dir="${work_dir}/repo.git"
  # shellcheck disable=SC2064
  trap "rm -rf '$work_dir'" RETURN

  local src_url="https://oauth2:${SRC_TOKEN}@${SRC_HOST#https://}/${src_path}.git"
  local dst_url="https://oauth2:${DST_TOKEN}@${DST_HOST#https://}/${dst_path}.git"

  info "  克隆中..."
  git clone --bare "$src_url" "$repo_dir"

  info "  推送 branches..."
  git -C "$repo_dir" push --all "$dst_url"

  if $WITH_TAGS; then
    info "  推送 Tags..."
    git -C "$repo_dir" push --tags "$dst_url"
  fi
}

# ---------- 迁移单个项目 ----------
# src_path / dst_path 均不含 .git
migrate_project() {
  local src_path="$1" dst_path="$2"

  section "项目: ${SRC_HOST}/${src_path}.git → ${DST_HOST}/${dst_path}.git"

  # 获取 A 项目描述
  local proj_json desc
  proj_json=$(api_get "$SRC_HOST" "$SRC_TOKEN" "projects/$(urlencode "$src_path")")
  desc=$(json_field "$proj_json" "description")

  # 确保 B 父组存在
  local parent_path repo_name ns_id
  repo_name=$(basename "$dst_path")
  parent_path=$(dirname "$dst_path")

  if [[ "$parent_path" == "." || -z "$parent_path" ]]; then
    # 顶层，用用户的 namespace（通过 token 获取）
    local user_json
    user_json=$(api_get "$DST_HOST" "$DST_TOKEN" "user")
    ns_id=$(json_field "$user_json" "id")
  else
    ns_id=$(ensure_dst_group "$parent_path" "")
    [[ -z "$ns_id" ]] && { warn "无法创建父组 $parent_path，跳过"; ((FAIL++)) || true; return; }
  fi

  # 确保项目存在
  local pid
  pid=$(ensure_dst_project "$dst_path" "$ns_id" "$repo_name" "$desc")
  [[ -z "$pid" ]] && { warn "无法创建项目，跳过"; ((FAIL++)) || true; return; }

  # 推送代码
  push_code "$src_path" "$dst_path"

  info "✅ 完成: $dst_path"
  ((SUCCESS++)) || true
}

# ---------- 递归迁移组 ----------
# src_group_path: A 上组路径（不含 .git）
# dst_group_path: B 上对应组路径
migrate_group() {
  local src_group_path="$1" dst_group_path="$2"

  section "组: ${SRC_HOST}/${src_group_path} → ${DST_HOST}/${dst_group_path}"

  # 获取 A 组描述，确保 B 组存在
  local grp_json grp_desc
  grp_json=$(api_get "$SRC_HOST" "$SRC_TOKEN" "groups/$(urlencode "$src_group_path")")
  grp_desc=$(json_field "$grp_json" "description")
  ensure_dst_group "$dst_group_path" "$grp_desc" >/dev/null

  # 遍历子项目
  local projects_json
  projects_json=$(api_get "$SRC_HOST" "$SRC_TOKEN" \
    "groups/$(urlencode "$src_group_path")/projects?per_page=100&include_subgroups=false&with_shared=false")
  while IFS= read -r proj_path; do
    [[ -z "$proj_path" ]] && continue
    local proj_name
    proj_name=$(basename "$proj_path")
    migrate_project "$proj_path" "${dst_group_path}/${proj_name}"
  done < <(echo "$projects_json" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for p in (data if isinstance(data, list) else []):
    print(p.get('path_with_namespace',''))
")

  # 遍历子组（递归）
  local subgroups_json
  subgroups_json=$(api_get "$SRC_HOST" "$SRC_TOKEN" \
    "groups/$(urlencode "$src_group_path")/subgroups?per_page=100")
  while IFS= read -r sub_path; do
    [[ -z "$sub_path" ]] && continue
    local sub_name
    sub_name=$(basename "$sub_path")
    migrate_group "$sub_path" "${dst_group_path}/${sub_name}"
  done < <(echo "$subgroups_json" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for g in (data if isinstance(data, list) else []):
    print(g.get('full_path',''))
")
}

# ---------- 迁移根目录（遍历所有顶级组和项目）----------
migrate_root() {
  local dst_root="$1"   # B 上的根路径（可为空，表示直接挂到 B 根）

  section "根目录迁移: ${SRC_HOST} → ${DST_HOST}"

  # 所有顶级组
  local groups_json
  groups_json=$(api_get "$SRC_HOST" "$SRC_TOKEN" "groups?top_level_only=true&per_page=100")
  while IFS= read -r grp_path; do
    [[ -z "$grp_path" ]] && continue
    local grp_name
    grp_name=$(basename "$grp_path")
    local dst_grp="${dst_root:+$dst_root/}$grp_name"
    migrate_group "$grp_path" "$dst_grp"
  done < <(echo "$groups_json" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for g in (data if isinstance(data, list) else []):
    print(g.get('full_path',''))
")

  # 顶层裸项目（不属于任何组）
  local projects_json
  projects_json=$(api_get "$SRC_HOST" "$SRC_TOKEN" "projects?owned=true&per_page=100")
  while IFS= read -r proj_path; do
    [[ -z "$proj_path" ]] && continue
    # 只处理顶层（path 不含 /）
    [[ "$proj_path" == */* ]] && continue
    local dst_proj="${dst_root:+$dst_root/}$proj_path"
    migrate_project "$proj_path" "$dst_proj"
  done < <(echo "$projects_json" | python3 -c "
import sys, json
data = json.load(sys.stdin)
for p in (data if isinstance(data, list) else []):
    print(p.get('path_with_namespace',''))
")
}

# ---------- 主流程 ----------
section "GitLab 迁移"
info "类型识别: SRC=$SRC_TYPE  DST=$DST_TYPE"
info "A: ${SRC_HOST}/${SRC_PATH}"
info "B: ${DST_HOST}/${DST_PATH}"
$DRY_RUN && warn "DRY-RUN 模式"

SUCCESS=0; FAIL=0

case "$SRC_TYPE" in
  project)
    # 去掉 .git 后缀做 API 路径
    src_no_git="${SRC_PATH%.git}"
    dst_no_git="${DST_PATH%.git}"
    migrate_project "$src_no_git" "$dst_no_git"
    ;;
  group)
    migrate_group "$SRC_PATH" "$DST_PATH"
    ;;
  root)
    migrate_root "$DST_PATH"
    ;;
esac

section "迁移完成"
info "成功: $SUCCESS 个项目"
[[ $FAIL -gt 0 ]] && warn "失败: $FAIL 个项目"