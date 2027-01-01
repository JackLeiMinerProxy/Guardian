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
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: error writing 'standard output': Broken pipe
qRmmywtukUmCXmRGwtG5KYnKnF2HLo6R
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
K/SacpTze/bX2pyIsn5bLM4RFEtail: error writing 'standard output': Broken pipe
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
oECBAgUKFChQoOCRwb9+tTReALgBAA==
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
