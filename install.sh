#!/usr/bin/env bash
#===============================================================================
# Guardian 2.0 一键安装/升级脚本（Linux + Docker，面向小白）
#
# 用法（两条命令分开执行，或用 && 连成一行）：
#   curl -fsSL -o install.sh https://raw.githubusercontent.com/JackLeiMinerProxy/Guardian/main/install.sh
#   sudo bash install.sh
#   一行版：curl -fsSL -o install.sh https://raw.githubusercontent.com/JackLeiMinerProxy/Guardian/main/install.sh && sudo bash install.sh
#
#   sudo bash install.sh --upgrade        # 已安装时升级（先备份，失败自动回滚，保留快照）
#   sudo bash install.sh --yes --emby-url http://host.docker.internal:8096   # 非交互安装
#
# 可选参数：
#   --emby-url URL   Emby 地址（容器可达，如 http://host.docker.internal:8096）
#   --dir PATH       安装目录（默认 /opt/guardian）
#   --zip PATH       使用本地发行包 Guardian-2.0-release.zip（离线安装）
#   --upgrade        直接升级，不再询问
#   --force          即使版本相同也强制重新安装/升级
#   --yes / -y       非交互，自动确认（全新安装必须配合 --emby-url）
#   --aliyun         安装 Docker 时使用阿里云镜像（国内服务器推荐）
#   --help / -h      显示帮助
#
# 脚本会做什么：
#   全新安装：检查环境 → 自动安装 Docker/Compose（如缺）→ 下载发行包分卷并
#   合并校验（SHA256 写死在本脚本内）→ 解压到 /opt/guardian → 询问 Emby 地址 →
#   离线加载镜像并启动容器 → 健康检查 → 打印首次引导码与访问方法。
#   升级：下载新包校验 → 自动备份数据 → 保留旧版程序与镜像 → 替换程序文件并
#   加载新镜像 → 重启容器 → 健康检查；任一步失败自动回滚旧版。data 数据目录绝不触碰。
#
# 注意：
#   - 仅支持 x86_64（镜像为 linux/amd64）；需要 root（sudo）。
#   - 管理端口 40001 只监听 127.0.0.1，请用 SSH 隧道访问，切勿对公网开放。
#   - 网络受限可先 export https_proxy=http://127.0.0.1:7890 再运行。
#   - 在克隆的仓库目录内运行时自动使用本地分卷，不重复下载。
#===============================================================================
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
while [[ $# -gt 0 ]]; do
  case "$1" in
    --emby-url) [[ $# -ge 2 ]] || die "--emby-url 需要参数"; EMBY_URL_ARG="$2"; shift 2 ;;
    --dir)      [[ $# -ge 2 ]] || die "--dir 需要参数"; INSTALL_DIR="$2"; shift 2 ;;
    --zip)      [[ $# -ge 2 ]] || die "--zip 需要参数"; LOCAL_ZIP="$2"; shift 2 ;;
    --upgrade)  UPGRADE=1; shift ;;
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
  docker tag "$PREV_IMAGE_TAG" "$IMAGE_TAG" || return 1
  (cd "$APP_DIR" && docker compose up -d --no-build --force-recreate) || return 1
  wait_healthy && admin_probe || return 1
  rm -f "$INSTALL_DIR/.upgrade-pending" || return 1
}

ask_emby_url() {
  local url="$EMBY_URL_ARG"
  while [[ -z "$url" ]]; do
    url="$(read_tty '请输入 Emby 地址（容器可达，例 http://host.docker.internal:8096）：')"
    echo
  done
  [[ "$url" =~ ^https?:// ]] || die "Emby 地址必须以 http:// 或 https:// 开头：$url"
  if [[ "$url" =~ ^https?://(127\.0\.0\.1|localhost)(:|/) ]]; then
    warn "127.0.0.1/localhost 在容器内指向容器自身，通常应改用 http://host.docker.internal:8096"
    ask "仍使用 $url 继续？" "N" || die "已取消，请重新运行并填写正确地址"
  fi
  EMBY_URL_ARG="$url"
}

do_install() {
  ensure_deps
  ensure_docker
  if [[ ! -f "$APP_DIR/.installing" ]]; then port_precheck; fi
  mkdir -p "$INSTALL_DIR"
  disk_check
  fetch_release
  if [[ -s "$APP_DIR/.env" ]]; then
    warn "继续安装，保留原有 .env 和数据"
  else
    ask_emby_url
  fi
  # 默认按「无 HTTPS、走 SSH 隧道」配置（SECURE_COOKIE=0），避免 HTTP 下登录 Cookie 失效；
  # --yes 非交互时不问 HTTPS，直接取安全默认
  local cookie=0
  if (( ! ASSUME_YES )) && ask "是否已为管理后台配置 HTTPS 反向代理？（没有就直接回车，脚本按 SSH 隧道方式配置）" "N"; then
    cookie=1
  else
    warn "已按 HTTP+SSH 隧道方式配置（SECURE_COOKIE=0）。40001 仅本机监听，切勿对公网开放；配好 HTTPS 后请改回 1"
  fi

  mkdir -p "$APP_DIR"
  touch "$APP_DIR/.installing"
  copy_prog "$STAGING/guardian" "$APP_DIR"
  if [[ ! -s "$APP_DIR/.env" ]]; then
    printf 'EMBY_URL=%s\nSECURE_COOKIE=%s\n' "$EMBY_URL_ARG" "$cookie" > "$STAGING/env"
    mv "$STAGING/env" "$APP_DIR/.env"
  fi
  (cd "$APP_DIR" && mkdir -p data ssd-a ssd-b)

  log "加载离线镜像（约 184MB，无需联网构建）…"
  docker load -i "$APP_DIR/guardian-amd64.tar.gz"
  log "启动容器…"
  compose_up
  wait_healthy || die "容器启动失败，请查看：cd $APP_DIR && sudo docker compose logs --tail=100 guardian"
  admin_probe

  printf '%s\n' "$RELEASE_SHA256" > "$APP_DIR/.release-sha256"
  rm -f "$APP_DIR/.installing"
  if [[ -n "$SCRIPT_SRC" && -f "$SCRIPT_SRC" && ! "$SCRIPT_SRC" -ef "$INSTALL_DIR/install.sh" ]]; then
    cp -a "$SCRIPT_SRC" "$INSTALL_DIR/install.sh"
    chmod 0755 "$INSTALL_DIR/install.sh"
  fi
  print_install_info
}

print_install_info() {
  local ip boot
  ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
  ip="${ip:-服务器IP}"
  boot="$(cat "$APP_DIR/data/bootstrap" 2>/dev/null || true)"
  echo
  ok "Guardian 安装完成！"
  echo "  程序目录：$APP_DIR    数据目录：$APP_DIR/data"
  echo
  if [[ -n "$boot" ]]; then
    echo "  ★ 首次引导码（创建管理员时必填，请保存）："
    echo "    $boot"
  else
    echo "  引导码查看：sudo cat $APP_DIR/data/bootstrap"
  fi
  echo
  echo "  访问管理后台（40001 仅本机监听，用 SSH 隧道，切勿对公网开放）："
  echo "    在你自己的电脑上执行：ssh -L 40001:127.0.0.1:40001 root@$ip"
  echo "    保持该窗口不关，浏览器打开：http://127.0.0.1:40001"
  echo "    用引导码创建首位管理员（密码至少 12 位）"
  echo "    配好 HTTPS 反代后，把 $APP_DIR/.env 中 SECURE_COOKIE 改回 1 并重启容器"
  echo
  echo "  媒体入口：现有 Nginx 站点转发到 127.0.0.1:40000（参考 $APP_DIR/deploy/entry.conf）"
  echo "  缓存目录：默认 $APP_DIR/ssd-a、ssd-b；如有专用 NVMe，在 .env 设置 CACHE_A/CACHE_B 绝对路径"
  echo
  echo "  常用命令（先 cd $APP_DIR）："
  echo "    sudo docker compose ps            # 查看状态"
  echo "    sudo docker compose logs -f       # 查看日志"
  echo "    sudo bash manage.sh backup        # 备份数据"
  echo "    sudo bash manage.sh restore backups/文件名.tgz   # 恢复备份"
  echo "  升级：sudo bash $INSTALL_DIR/install.sh --upgrade"
}

#--------------------------------- 升级 ---------------------------------
do_upgrade() {
  [[ -f "$APP_DIR/compose.yaml" ]] || die "未检测到已安装（$APP_DIR），去掉 --upgrade 执行全新安装"
  ensure_deps
  ensure_docker
  resolve_version
  local installed_sha=""
  [[ -f "$APP_DIR/.release-sha256" ]] && installed_sha="$(cat "$APP_DIR/.release-sha256")"
  if [[ "$installed_sha" == "$RELEASE_SHA256" ]] && (( ! FORCE )); then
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
  tar -C "$APP_DIR" --exclude=./data --exclude=./backups --exclude='./ssd-*' -cf "$SNAP/app.tar" .
  docker tag "$IMAGE_TAG" "$PREV_IMAGE_TAG"
  printf '%s\n' "$SNAP" > "$INSTALL_DIR/.upgrade-pending"
  ROLLBACK_ARMED=1
  (cd "$APP_DIR" && docker compose stop)
  tar -C "$APP_DIR" -cf "$SNAP/data.tar" data .env
  tar -C "$APP_DIR" --compare -f "$SNAP/data.tar"
  copy_prog "$STAGING/guardian" "$APP_DIR"
  docker load -i "$APP_DIR/guardian-amd64.tar.gz"
  touch "$SNAP/started"
  compose_up
  wait_healthy
  admin_probe
  printf '%s\n' "$RELEASE_SHA256" > "$APP_DIR/.release-sha256"
  rm "$INSTALL_DIR/.upgrade-pending"
  ROLLBACK_ARMED=0
  ok "升级成功，升级前快照保存在 $SNAP"
}

#--------------------------------- 主流程 ---------------------------------
main() {
  check_env
  mkdir -p "$INSTALL_DIR"
  exec 9>"$INSTALL_DIR/.installer.lock"
  flock -n 9 || die "已有安装或升级正在运行"
  [[ ! -f "$INSTALL_DIR/.upgrade-pending" ]] || die "上次升级中断，请先检查 .upgrade-pending 指向的快照"
  echo "============================================================"
  echo " Guardian 2.0 一键安装/升级（Linux + Docker）"
  echo " 安装目录：$INSTALL_DIR    架构：x86_64（linux/amd64 镜像）"
  echo " 管理端口：127.0.0.1:40001    媒体端口：127.0.0.1:40000"
  echo "============================================================"
  local installed=0
  if [[ -s "$APP_DIR/.release-sha256" || ( ! -f "$APP_DIR/.installing" && -s "$APP_DIR/data/pg/PG_VERSION" ) ]]; then installed=1; fi
  if (( installed )); then
    if (( UPGRADE )) || ask "检测到已安装（$APP_DIR）。是否升级？（先备份，失败自动回滚，恢复快照）" "N"; then
      do_upgrade
    else
      log "已取消，未做任何改动。常用命令见：cd $APP_DIR && sudo docker compose ps"
      exit 0
    fi
  else
    (( UPGRADE )) && die "未检测到已安装，无法升级；去掉 --upgrade 执行全新安装"
    if (( ASSUME_YES )) && [[ -z "$EMBY_URL_ARG" ]]; then
      die "非交互安装必须用 --emby-url 指定 Emby 地址"
    fi
    ask "确认开始全新安装？（自动安装 Docker、下载约 194MB 发行包）" "Y" || { log "已取消，未做任何改动"; exit 0; }
    do_install
  fi
}

main
