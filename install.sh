#!/usr/bin/env bash
# Guardian 菜单安装器 3
# --install | --upgrade | --uninstall | --rollback | --status | --public | --start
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
  echo 3 > "$APP_DIR/.installer-version"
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
  echo "首次引导码请在服务器查看：sudo cat $APP_DIR/data/bootstrap"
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
}
do_upgrade() {
  [[ -f "$APP_DIR/compose.yaml" ]] || die "未检测到已安装（$APP_DIR），去掉 --upgrade 执行全新安装"
  ensure_deps
  ensure_docker
  resolve_version
  local installed_sha=""
  [[ -f "$APP_DIR/.release-sha256" ]] && installed_sha="$(cat "$APP_DIR/.release-sha256")"
  if [[ "$installed_sha" == "$RELEASE_SHA256" && "$(cat "$APP_DIR/.installer-version" 2>/dev/null || true)" == 3 ]] && (( ! FORCE )); then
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
      echo "1 安装   2 升级   3 卸载（保留数据）   4 回滚   5 状态   6 开放双 HTTP 入口   7 恢复服务   0 退出"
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
       compose_up; wait_healthy; admin_probe; show ;;
    7) compose_up; wait_healthy; admin_probe; show ;;
    *) die "菜单选项无效" ;;
  esac
}
main
