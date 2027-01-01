#!/usr/bin/env bash
# Guardian 菜单安装器 3
# --purge | --install | --upgrade | --uninstall | --rollback | --status | --public | --start
# --dir 安装根目录   --cache 缓存根目录   --zip 离线包   --yes 非交互
# --aliyun 使用阿里云安装 Docker   --force 强制重装同版
set -Eeuo pipefail
umask 077

#--------------------------------- 常量与默认值 ---------------------------------
REPO_RAW="https://raw.githubusercontent.com/JackLeiMinerProxy/Guardian/main"
PARTS_URL="$REPO_RAW/%E7%A8%8B%E5%BA%8F"          # 程序/ 目录（URL 编码）
RELEASE_NAME="Guardian-2.0-release.zip"
RELEASE_SHA256="9a8b65a1d3024581ed3701f042396763e85ee42eb88d5c52a1405ac6a3bc2e7f"
RELEASE_SIZE=194221825
PART_SUFFIXES=(aa ab ac ad ae)
IMAGE_TAG="guardian:2.0-local"
PREV_IMAGE_TAG="guardian:2.0-prev"
INSTALL_DIR="/opt/guardian"
EMBY_URL_ARG=""
LOCAL_ZIP=""
UPGRADE=0
FORCE=0
ASSUME_YES=0
ALIYUN=0
ROLLBACK_ARMED=0
STAGING=""
PROG_FILES=(manage.sh compose.yaml guardian-amd64.tar.gz guardian-ua-v1.json README.md TASKS.md SHA256SUMS)
PROG_DIRS=(bin deploy docs)

SCRIPT_SRC="${BASH_SOURCE[0]:-}"
if [[ -n "$SCRIPT_SRC" && -f "$SCRIPT_SRC" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "$SCRIPT_SRC")" && pwd)"
else
  SCRIPT_DIR="$PWD"   # curl | bash 管道模式
fi

#--------------------------------- 输出助手 ---------------------------------
if [[ -t 1 ]]; then
  C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_OFF=$'\033[0m'
else
  C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_OFF=""
fi
log()  { echo "${C_BLUE}[安装]${C_OFF} $*"; }
ok()   { echo "${C_GREEN}[完成]${C_OFF} $*"; }
warn() { echo "${C_YELLOW}[注意]${C_OFF} $*" >&2; }
die()  { echo "${C_RED}[失败]${C_OFF} $*" >&2; exit 1; }

usage() {
  awk 'NR==1{next} /^#=/{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$SCRIPT_SRC" 2>/dev/null \
    || sed -n '2,40p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

SNAP=""
finish() {
  local rc=$?
  trap - EXIT ERR
  trap '' INT TERM HUP
  set +e
  if (( ROLLBACK_ARMED )); then
    rc=1
    if rollback; then warn "已恢复旧程序和升级前快照，请核对服务"
    else warn "恢复未完成，暂停操作并检查 $SNAP 和 $APP_DIR"; fi
  fi
  if [[ -n "$STAGING" && -d "$STAGING" ]]; then rm -rf -- "$STAGING"; fi
  exit "$rc"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

#--------------------------------- 参数解析 ---------------------------------
ACTION="" CACHE="" DIR_SET=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --emby-url) [[ $# -ge 2 ]] || die "--emby-url 需要参数"; EMBY_URL_ARG="$2"; shift 2 ;;
    --dir)      [[ $# -ge 2 ]] || die "--dir 需要参数"; DIR_SET=1; INSTALL_DIR="$2"; shift 2 ;;
    --zip)      [[ $# -ge 2 ]] || die "--zip 需要参数"; LOCAL_ZIP="$2"; shift 2 ;;
    --cache) CACHE="${2:?缺少缓存路径}"; shift 2 ;;
    --install) ACTION=1; shift ;;
    --purge) ACTION=8; shift ;;
    --uninstall) ACTION=3; shift ;;
    --rollback) ACTION=4; shift ;;
    --status) ACTION=5; shift ;;
    --public) ACTION=6; shift ;;
    --start) ACTION=7; shift ;;
    --upgrade) ACTION=2; UPGRADE=1; shift ;;
    --force)    FORCE=1; shift ;;
    --yes|-y)   ASSUME_YES=1; shift ;;
    --aliyun)   ALIYUN=1; shift ;;
    --help|-h)  usage ;;
    *) die "未知参数：$1（--help 查看用法）" ;;
  esac
done
APP_DIR="$INSTALL_DIR/guardian"
PREV_DIR="$INSTALL_DIR/prev-release"

#--------------------------------- 交互助手 ---------------------------------
ask() { # ask "提示" "Y|N"
  local prompt="$1" def="${2:-N}" ans hint
  (( ASSUME_YES )) && return 0
  [[ "$def" == "Y" ]] && hint="[Y/n]" || hint="[y/N]"
  [[ -e /dev/tty ]] || die "非交互环境无法确认，请加 --yes 参数"
  read -r -p "$prompt $hint " ans < /dev/tty || die "输入中断"
  ans="${ans:-$def}"
  [[ "$ans" =~ ^[Yy] ]]
}

read_tty() { # read_tty "提示" → 输出到 stdout
  local ans
  [[ -e /dev/tty ]] || die "请使用 --emby-url"
  read -r -p "$1" ans < /dev/tty || die "输入中断"
  printf '%s' "$ans"
}

#--------------------------------- 环境检查 ---------------------------------
check_env() {
  [[ "$(uname -s)" == "Linux" ]] || die "本脚本仅支持 Linux（Docker 部署）"
  [[ $EUID -eq 0 ]] || die "请用 sudo 运行：sudo bash install.sh"
  [[ "$(uname -m)" == "x86_64" ]] || die "仅支持 x86_64 服务器（发行镜像为 linux/amd64），当前架构：$(uname -m)"
  if [[ -f /etc/os-release ]] && ! grep -qiE 'ubuntu|debian' /etc/os-release; then
    warn "检测到非 Ubuntu/Debian 系统；若已预装 Docker 可继续，否则自动安装可能失败"
  fi
}

ensure_deps() {
  local missing=()
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  command -v unzip >/dev/null 2>&1 || missing+=(unzip)
  command -v tar >/dev/null 2>&1 || missing+=(tar)
  command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
  [[ -f /etc/ssl/certs/ca-certificates.crt ]] || missing+=(ca-certificates)
  if (( ${#missing[@]} > 0 )); then
    command -v apt-get >/dev/null 2>&1 || die "缺少依赖 ${missing[*]} 且无 apt-get，请手动安装后重试"
    log "安装系统依赖：${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq || warn "apt 源更新失败，尝试继续"
    apt-get install -y -qq "${missing[@]}"
  fi
}

ensure_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    log "未检测到 Docker，开始自动安装（国内服务器可加 --aliyun 使用阿里云镜像）…"
    local tmp; tmp="$(mktemp -d)"
    curl -fsSL --retry 2 -o "$tmp/get-docker.sh" https://get.docker.com \
      || die "下载 Docker 安装脚本失败；网络受限请先 export https_proxy=http://127.0.0.1:7890"
    if (( ALIYUN )); then bash "$tmp/get-docker.sh" --mirror Aliyun; else bash "$tmp/get-docker.sh"; fi
    rm -rf "$tmp"
  fi
  if ! docker info >/dev/null 2>&1; then
    log "启动 Docker 服务…"
    systemctl enable --now docker >/dev/null 2>&1 || service docker start >/dev/null 2>&1 || true
    local i
    for ((i=1;i<=15;i++)); do docker info >/dev/null 2>&1 && break; sleep 2; done
    docker info >/dev/null 2>&1 || die "Docker 守护进程无法启动，请检查：systemctl status docker"
  fi
  if ! docker compose version >/dev/null 2>&1; then
    log "安装 Docker Compose v2 插件…"
    command -v apt-get >/dev/null 2>&1 || die "缺少 docker compose 插件，请手动安装后重试"
    export DEBIAN_FRONTEND=noninteractive
    apt-get install -y -qq docker-compose-plugin || die "Compose 插件安装失败，请手动安装 docker-compose-plugin"
  fi
  ok "Docker $(docker --version | awk '{print $3}' | tr -d ,) / $(docker compose version --short 2>/dev/null || echo compose-v2) 就绪"
}

port_precheck() {
  local p
  for p in 40000 40001; do
    if (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
      exec 3>&- 3<&- || true
      die "端口 $p 已被占用。请先停止占用程序（旧 Guardian 请用 --upgrade 升级）"
    fi
  done
}

disk_check() {
  local need_kb=3145728 free_kb docker_root
  free_kb="$(df -Pk "$INSTALL_DIR" 2>/dev/null | awk 'NR==2{print $4}' || true)"
  [[ -n "$free_kb" ]] && (( free_kb < need_kb )) && die "安装目录所在磁盘剩余不足 3GB（当前 $((free_kb/1024))MB）"
  docker_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || echo /var/lib/docker)"
  [[ -d "$docker_root" ]] || docker_root="/var/lib"
  free_kb="$(df -Pk "$docker_root" 2>/dev/null | awk 'NR==2{print $4}' || true)"
  [[ -n "$free_kb" ]] && (( free_kb < need_kb )) && die "Docker 数据盘剩余不足 3GB（当前 $((free_kb/1024))MB），镜像加载需要空间"
  ok "磁盘空间检查通过"
}

#--------------------------------- 发行包获取与校验 ---------------------------------
resolve_version() {
  [[ -z "$LOCAL_ZIP" ]] || return 0
  local line version size digest pg schema extra
  line="$(curl --proto '=https' --proto-redir '=https' -fsSL --max-time 30 --retry 2 "$REPO_RAW/release.txt")" || die "版本查询失败，可用配套脚本和 --zip 离线安装"
  read -r version size digest pg schema extra <<< "$line"
  [[ "$line" != *$'\n'* && "$version" =~ ^[0-9][0-9a-z.+-]{0,63}$ && "$size" =~ ^[1-9][0-9]{0,9}$ && "$digest" =~ ^[0-9a-f]{64}$ && "$pg" == 17 && "$schema" == 1 && -z "$extra" ]] || die "版本清单无效或数据库版本不兼容，请查看迁移说明"
  log "目标版本 $version"
  if [[ "$digest" != "$RELEASE_SHA256" ]]; then
    REMOTE_ONLY=1
    RELEASE_SIZE="$size"
    RELEASE_SHA256="$digest"
  else
    [[ "$size" == "$RELEASE_SIZE" ]] || die "版本清单长度冲突"
  fi
}
REMOTE_ONLY=0
fetch_release() { # 产出：$STAGING/$RELEASE_NAME（已校验）
  mkdir -p "$INSTALL_DIR"
  STAGING="$(mktemp -d "$INSTALL_DIR/.staging-XXXXXX")"
  local zip="$STAGING/$RELEASE_NAME"

  if [[ -n "$LOCAL_ZIP" ]]; then
    [[ -f "$LOCAL_ZIP" ]] || die "指定的发行包不存在：$LOCAL_ZIP"
    log "使用本地发行包：$LOCAL_ZIP"
    cp -L "$LOCAL_ZIP" "$zip"
  elif (( ! REMOTE_ONLY )) && [[ -f "$SCRIPT_DIR/$RELEASE_NAME" ]]; then
    log "使用脚本旁的本地发行包"
    cp -L "$SCRIPT_DIR/$RELEASE_NAME" "$zip"
  elif (( ! REMOTE_ONLY )) && [[ -f "$SCRIPT_DIR/程序/$RELEASE_NAME.part-aa" || -f "$SCRIPT_DIR/$RELEASE_NAME.part-aa" ]]; then
    local parts_dir="$SCRIPT_DIR/程序"
    [[ -f "$parts_dir/$RELEASE_NAME.part-aa" ]] || parts_dir="$SCRIPT_DIR"
    log "使用本地分卷：$parts_dir"
    cat "$parts_dir/$RELEASE_NAME".part-* > "$zip"
  else
    log "下载发行包分卷（共 5 个，约 194MB，请耐心等待）…"
    local s
    for s in "${PART_SUFFIXES[@]}"; do
      log "  下载分卷 part-$s …"
      curl -fL --retry 3 --connect-timeout 20 --progress-bar \
        -o "$STAGING/$RELEASE_NAME.part-$s" "$PARTS_URL/$RELEASE_NAME.part-$s" \
        || die "分卷 part-$s 下载失败；网络受限请先 export https_proxy=http://127.0.0.1:7890 再重试"
    done
    cat "$STAGING/$RELEASE_NAME".part-* > "$zip"
  fi

  local actual_size actual_sha
  actual_size="$(stat -c %s "$zip" 2>/dev/null || stat -f %z "$zip")"
  [[ "$actual_size" == "$RELEASE_SIZE" ]] || die "发行包大小不符（期望 $RELEASE_SIZE，实际 $actual_size），下载可能不完整"
  actual_sha="$(sha256sum "$zip" | awk '{print $1}')"
  [[ "$actual_sha" == "$RELEASE_SHA256" ]] || die "发行包 SHA256 校验失败，已中止（文件损坏或网络被劫持）"
  ok "发行包校验通过（SHA256 一致）"

  unzip -q "$zip" -d "$STAGING"
  [[ -f "$STAGING/guardian/compose.yaml" && -f "$STAGING/guardian/guardian-amd64.tar.gz" ]] \
    || die "发行包内容异常：缺少 compose.yaml 或离线镜像"
}

#--------------------------------- 程序文件复制 ---------------------------------
copy_prog() { # copy_prog 源guardian目录 目标guardian目录（只动程序文件，不碰 data/.env/缓存）
  local src="$1" dst="$2" f d
  mkdir -p "$dst"
  for f in "${PROG_FILES[@]}"; do
    [[ -e "$src/$f" ]] && cp -a "$src/$f" "$dst/$f"
  done
  [[ -f "$src/.release-sha256" ]] && cp -a "$src/.release-sha256" "$dst/.release-sha256"
  for d in "${PROG_DIRS[@]}"; do
    if [[ -d "$src/$d" ]]; then mkdir -p "$dst/$d"; cp -a "$src/$d/." "$dst/$d/"; fi
  done
  return 0
}

#--------------------------------- 启动与健康检查 ---------------------------------
compose_up() {
  (cd "$APP_DIR" && docker compose up -d --no-build)
}

wait_healthy() { # 最多等 180 秒
  local i cid status
  for ((i=1;i<=60;i++)); do
    cid="$(cd "$APP_DIR" && docker compose ps -q guardian 2>/dev/null || true)"
    if [[ -n "$cid" ]]; then
      status="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid" 2>/dev/null || true)"
      if [[ "$status" == "healthy" ]]; then ok "容器健康检查通过"; return 0; fi
      if [[ "$status" == "exited" || "$status" == "dead" ]]; then
        warn "容器异常退出，最近日志："
        (cd "$APP_DIR" && docker compose logs --tail=50 guardian) || true
        return 1
      fi
    fi
    (( i % 10 == 0 )) && log "等待容器就绪…（$i/60，首次启动需初始化数据库）"
    sleep 3
  done
  warn "等待超时，最近日志："
  (cd "$APP_DIR" && docker compose logs --tail=50 guardian) || true
  return 1
}

admin_probe() {
  local code
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 -H 'X-Guardian: 1' http://127.0.0.1:40001/api/status 2>/dev/null || true)"
  [[ "$code" == 200 ]] || { warn "管理接口检查失败 HTTP $code"; return 1; }
  ok "管理接口正常"
}

rollback() {
  warn "正在恢复 $SNAP"
  (cd "$APP_DIR" && docker compose stop) || return 1
  if [[ -e "$SNAP/started" ]]; then
    mkdir "$SNAP/recovered" || return 1
    tar -xpf "$SNAP/data.tar" -C "$SNAP/recovered" || return 1
    mv "$APP_DIR/data" "$SNAP/failed-data" || return 1
    mv "$SNAP/recovered/data" "$APP_DIR/data" || return 1
    cp -a "$SNAP/recovered/.env" "$APP_DIR/.env" || return 1
  fi
  tar -xpf "$SNAP/app.tar" -C "$APP_DIR" || return 1
  docker load -i "$APP_DIR/guardian-amd64.tar.gz" || return 1
  if ! tar tf "$SNAP/app.tar" | grep -x "./.installer-version" >/dev/null; then rm -f "$APP_DIR/.installer-version"; fi
  (cd "$APP_DIR" && docker compose up -d --no-build --force-recreate) || return 1
  wait_healthy && admin_probe || return 1
  rm -f "$INSTALL_DIR/.upgrade-pending" || return 1
}

runtime_install(){
  mkdir -p "$APP_DIR/runtime"
  base64 -d <<'BUNDLE' | tar xz -C "$APP_DIR/runtime"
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
BUNDLE
  chmod -R a+rX "$APP_DIR/runtime/ext"
  chmod 755 "$APP_DIR/runtime"
  chmod -R a+rX "$APP_DIR/runtime/dist"
  chmod 644 "$APP_DIR/runtime/nginx.conf"
  cp "$APP_DIR/runtime/compose.yaml" "$APP_DIR/compose.yaml"
  if [[ ! -e "$APP_DIR/data/route/url" ]]; then
    mkdir -p "$APP_DIR/data/route"
    local initial
    initial=$(sed -n 's/^EMBY_URL=//p' "$APP_DIR/.env")
    printf '%s' "${initial%/}" > "$APP_DIR/data/route/url"
    chmod 644 "$APP_DIR/data/route/url"
    sed -i '/^EMBY_URL=/d' "$APP_DIR/.env"
  fi
  echo 01 > "$APP_DIR/.installer-version"
}
remember(){
  mkdir -p /etc/guardian
  printf '%s\n' "$INSTALL_DIR" > /etc/guardian/install-root
  if [[ ! "$SCRIPT_SRC" -ef "$INSTALL_DIR/install.sh" ]]; then
    install -m 700 "$SCRIPT_SRC" "$INSTALL_DIR/install.sh"
  fi
}
show(){
  local ip
  ip=$(hostname -I | awk '{print $1}')
  if grep -q '^BIND_IP=127' "$APP_DIR/.env"; then ip=127.0.0.1; fi
  echo "管理后台 http://$ip:40001   媒体入口 http://$ip:40000"
  echo "Guardian v0.1"
  echo "运行总览可设置或清空 Emby 地址。管理菜单：sudo bash $INSTALL_DIR/install.sh"
  warn "HTTP 明文传输，请限制管理端来源，公网建议使用 HTTPS。"
}
do_install(){
  ensure_deps
  ensure_docker
  [[ -f "$APP_DIR/.installing" ]] || port_precheck
  disk_check
  fetch_release
  mkdir -p "$APP_DIR/data"
  touch "$APP_DIR/.installing"
  copy_prog "$STAGING/guardian" "$APP_DIR"
  if [[ ! -s "$APP_DIR/.env" ]]; then
    local cache="$APP_DIR/cache"
    if [[ -n "$CACHE" ]]; then
      cache="$(safe_dir "$CACHE")/guardian-cache"
      [[ "$cache/" != "$APP_DIR/data/"* && "$cache/" != "$APP_DIR/backups/"* ]] || die "缓存不能放在数据或备份目录内"
    fi
    mkdir -p "$cache" "$APP_DIR/ssd-b"
    [[ "$EMBY_URL_ARG" != *$'\n'* ]] || die "参数无效"
    printf 'BIND_IP=0.0.0.0\nSECURE_COOKIE=0\nCACHE_A=%s\nEMBY_URL=%s\n' "$cache" "$EMBY_URL_ARG" > "$APP_DIR/.env"
  fi
  runtime_install
  docker load -i "$APP_DIR/guardian-amd64.tar.gz"
  compose_up
  wait_healthy
  admin_probe
  printf '%s\n' "$RELEASE_SHA256" > "$APP_DIR/.release-sha256"
  rm -f "$APP_DIR/.installing"
  remember
  show
  print_boot
}
do_upgrade() {
  [[ -f "$APP_DIR/compose.yaml" ]] || die "未检测到已安装（$APP_DIR），去掉 --upgrade 执行全新安装"
  ensure_deps
  ensure_docker
  resolve_version
  local installed_sha=""
  [[ -f "$APP_DIR/.release-sha256" ]] && installed_sha="$(cat "$APP_DIR/.release-sha256")"
  if [[ "$installed_sha" == "$RELEASE_SHA256" && "$(cat "$APP_DIR/.installer-version" 2>/dev/null || true)" == 01 ]] && (( ! FORCE )); then
    ok "已是当前发行版（SHA256 一致），无需升级；强制重装请加 --force"
    exit 0
  fi

  if (( ! UPGRADE )); then
    ask "确认升级到新发行版？（先自动备份数据，失败自动回滚）" "Y" || { log "已取消，未做任何改动"; exit 0; }
  fi

  [[ -f "$APP_DIR/data/pg/PG_VERSION" && "$(cat "$APP_DIR/data/pg/PG_VERSION")" == 17 && -f "$APP_DIR/.env" && ! -L "$APP_DIR/data" && ! -L "$APP_DIR/.env" ]] || die "请检查数据目录、PostgreSQL 主版本与 .env"
  disk_check
  fetch_release
  mkdir -p "$APP_DIR/backups"
  SNAP="$(mktemp -d "$APP_DIR/backups/upgrade-XXXXXXXX")"
  local used free
  used="$(du -sk "$APP_DIR/data" | cut -f1)"
  free="$(df -Pk "$APP_DIR" | awk 'NR==2{print $4}')"
  (( free > 2*used + 1048576 )) || die "快照与恢复空间不足"
  tar -C "$APP_DIR" --exclude=./cache --exclude=./data --exclude=./backups --exclude='./ssd-*' -cf "$SNAP/app.tar" .
  docker tag "$IMAGE_TAG" "$PREV_IMAGE_TAG"
  printf '%s\n' "$SNAP" > "$INSTALL_DIR/.upgrade-pending"
  ROLLBACK_ARMED=1
  (cd "$APP_DIR" && docker compose stop)
  tar -C "$APP_DIR" -cf "$SNAP/data.tar" data .env
  tar -C "$APP_DIR" --compare -f "$SNAP/data.tar"
  copy_prog "$STAGING/guardian" "$APP_DIR"
  docker load -i "$APP_DIR/guardian-amd64.tar.gz"
  touch "$SNAP/started"
  if ! grep -q '^BIND_IP=' "$APP_DIR/.env"; then printf '\nBIND_IP=127.0.0.1\n' >> "$APP_DIR/.env"; fi
  runtime_install
  compose_up
  wait_healthy
  admin_probe
  printf '%s\n' "$RELEASE_SHA256" > "$APP_DIR/.release-sha256"
  rm "$INSTALL_DIR/.upgrade-pending"
  ROLLBACK_ARMED=0
  echo "$SNAP" > "$APP_DIR/backups/latest"
  ok "升级成功，升级前快照保存在 $SNAP"
}

#--------------------------------- 主流程 ---------------------------------
safe_dir(){
  [[ "$1" =~ ^/[a-zA-Z0-9_./-]+$ ]] || die "请使用绝对路径，仅限字母、数字、点、横杠和下划线"
  local dir
  dir=$(realpath -m -- "$1") || exit 1
  [[ "$dir" != / && "$dir" =~ ^/[a-zA-Z0-9_./-]+$ ]] || die "目录无效"
  printf %s "$dir"
}
print_boot(){
  if curl -fsS -H 'X-Guardian: 1' http://127.0.0.1:40001/api/status | grep -q '"exists":false'; then
    printf '\n\033[1;33m首次引导码（仅用于创建管理员，请勿转发）\n%s\033[0m\n' "$(cat "$APP_DIR/data/bootstrap")"
  fi
}
purge(){
  [[ -f /etc/guardian/install-root && "$(cat /etc/guardian/install-root)" == "$INSTALL_DIR" && -f "$APP_DIR/.release-sha256" && -s "$APP_DIR/data/pg/PG_VERSION" ]] || die "无法确认安装归属，停止删除"
  local v name dir answer
  local -a caches=("$APP_DIR/cache" "$APP_DIR/ssd-a" "$APP_DIR/ssd-b")
  while IFS= read -r v;do
    [[ -n "$v" ]] || continue
    if [[ "$v" == /* && "$v" == */guardian-cache && "$(realpath -m -- "$v")" == "$v" ]];then caches+=("$v"); fi
  done < <(sed -n 's/^CACHE_[AB]=//p' "$APP_DIR/.env")
  for dir in "$APP_DIR" "$APP_DIR/data" "$APP_DIR/backups" "${caches[@]}";do
    [[ "$(realpath -m -- "$dir")" == "$dir" ]] || die "存在链接，停止删除"
    if findmnt -rn -o TARGET | awk -v p="$dir" '$0==p || index($0,p"/")==1 {seen=1} END{exit !seen}';then die "检测到挂载点 $dir，请先核对路径";fi
  done
  warn "不可撤销：即将清除 $APP_DIR 的数据库、配置、程序、升级快照及专属缓存"
  printf '缓存检查范围 %s\n' "${caches[@]}"
  answer=$(read_tty '输入 DELETE 确认彻底卸载，其他输入取消：')
  [[ "$answer" == DELETE ]] || die "已取消"
  (cd "$APP_DIR" && docker compose down)
  for dir in "${caches[@]}";do
    if [[ -d "$dir/guardian-images" && ! -L "$dir/guardian-images" ]];then
      find "$dir/guardian-images" -xdev -maxdepth 1 -regextype posix-extended -type f -regex '.*/[0-9a-f]{64}\.img' -delete
      rmdir "$dir/guardian-images" 2>/dev/null || :
    fi
    rmdir "$dir" 2>/dev/null || :
  done
  (
    cd "$APP_DIR"
    rm -rf --one-file-system -- data runtime bin deploy docs
    rm -f -- "${PROG_FILES[@]}" .env .release-sha256 .installer-version .installing
    if [[ -d backups ]];then
      rm -rf --one-file-system -- backups/upgrade-???????? 
      rm -f -- backups/latest backups/guardian-[0-9]*.tgz
      rmdir backups 2>/dev/null || :
    fi
  )
  rmdir "$APP_DIR" 2>/dev/null || warn "未识别的文件已保留"
  for name in "$IMAGE_TAG" "$PREV_IMAGE_TAG";do
    if docker image inspect "$name" >/dev/null 2>&1;then docker image rm "$name" || warn "镜像仍在使用，已保留";fi
  done
  if grep -q 'Guardian 菜单安装器' "$INSTALL_DIR/install.sh" 2>/dev/null;then rm -f "$INSTALL_DIR/install.sh";fi
  rm -f /etc/guardian/install-root "$INSTALL_DIR/.installer.lock"
  ok "Guardian 彻底卸载完成，挂载根目录已保留"
}

main(){
  check_env
  if (( ! DIR_SET )) && [[ -s /etc/guardian/install-root ]]; then
    INSTALL_DIR=$(cat /etc/guardian/install-root)
  fi
  if [[ -z "$ACTION" ]]; then
    if (( ASSUME_YES )) || [[ -n "$LOCAL_ZIP" ]]; then
      ACTION=1
      [[ ! -s "$INSTALL_DIR/guardian/.release-sha256" ]] || ACTION=2
    else
      echo "Guardian  ·  当前路径 $INSTALL_DIR"
      echo "1 安装   2 升级   3 卸载（保留数据）   4 回滚   5 状态   6 开放双 HTTP 入口   7 恢复服务   8 彻底卸载（不保留数据）   0 退出"
      ACTION=$(read_tty '选择 [1]：')
      ACTION=${ACTION:-1}
    fi
  fi
  [[ "$ACTION" != 0 ]] || exit 0
  if [[ "$ACTION" == 1 && "$ASSUME_YES" == 0 ]]; then
    if (( ! DIR_SET )); then
      local path
      path=$(read_tty '安装根目录 [/opt/guardian]：')
      INSTALL_DIR=${path:-/opt/guardian}
    fi
    if [[ -z "$CACHE" ]]; then CACHE=$(read_tty '缓存挂载根目录 [回车使用程序下的 cache]：'); fi
    warn "默认在所有 IPv4 网卡开放 HTTP 40000 和 40001，密码和令牌会明文传输。"
  fi
  INSTALL_DIR=$(safe_dir "$INSTALL_DIR")
  APP_DIR="$INSTALL_DIR/guardian"
  [[ ! -L "$APP_DIR" ]] || die "程序目录不可为符号链接"
  mkdir -p "$INSTALL_DIR"
  exec 9>"$INSTALL_DIR/.installer.lock"
  flock -n 9 || die "另一个操作正在运行"
  [[ ! -f "$INSTALL_DIR/.upgrade-pending" ]] || die "上次升级中断，请检查 .upgrade-pending 指向的快照"
  if [[ "$ACTION" == 1 ]]; then
    [[ ! -s "$APP_DIR/.release-sha256" && ( ! -e "$APP_DIR" || -f "$APP_DIR/.installing" || -z "$(ls -A "$APP_DIR")" ) ]] || die "已有安装或目录非空，请选升级或恢复服务"
    do_install
    return
  fi
  [[ -f "$APP_DIR/compose.yaml" && -f "$APP_DIR/manage.sh" ]] || die "找不到 Guardian，请使用 --dir 指定安装根目录"
  case "$ACTION" in
    2) UPGRADE=1; do_upgrade; remember; show ;;
    3) ask "停止并移除容器和网络？保留本地文件、备份和缓存" N || exit 0
       (cd "$APP_DIR" && docker compose down)
       ok "服务已卸载，菜单 7 可恢复" ;;
    4) SNAP=$(cat "$APP_DIR/backups/latest" 2>/dev/null) || die "无可回滚的成功升级快照"
       [[ "$SNAP" == "$APP_DIR/backups/upgrade-"* && ! -e "$SNAP/failed-data" ]] || die "快照不可用"
       tar tf "$SNAP/data.tar" >/dev/null
       tar tf "$SNAP/app.tar" >/dev/null
       ask "恢复 $SNAP ？当前数据移入 failed-data，升级后新增记录不会合并" N || exit 0
       echo "$SNAP" > "$INSTALL_DIR/.upgrade-pending"
       rollback || die "回滚未完成，请检查快照"
       rm -f "$APP_DIR/backups/latest"
       ok "已恢复旧版" ;;
    5) (cd "$APP_DIR" && docker compose ps); show ;;
    6) [[ -f "$APP_DIR/.installer-version" ]] || die "请先升级"
       ask "将更换引导码，并对外开放两个明文 HTTP 端口，确认？" N || exit 0
       (cd "$APP_DIR" && docker compose stop)
       openssl rand -hex 32 > "$APP_DIR/data/bootstrap.new"
       mv "$APP_DIR/data/bootstrap.new" "$APP_DIR/data/bootstrap"
       sed -i '/^BIND_IP=/d;/^SECURE_COOKIE=/d' "$APP_DIR/.env"
       printf '\nBIND_IP=0.0.0.0\nSECURE_COOKIE=0\n' >> "$APP_DIR/.env"
       compose_up; wait_healthy; admin_probe; show; print_boot ;;
    8) purge ;;
    7) compose_up; wait_healthy; admin_probe; show ;;
    *) die "菜单选项无效" ;;
  esac
}
main
