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
Tyg1qU7N59Q3ox1PkfK1Fq1nXnZd/dLLbu9Qn3YpM6B3l/6mGYEzjT1xtZ7brs72xlWtSqLrNXzX
DOiNeJUp9KXVObCnL5cv8XB7iUaurhfurcL1ELnEfR4Xp4siRsppi8IbT/F00qsM+6Mc7QfyJa3J
lSX0h4mD+9cLqvLebnl0VVC/95TYKc+Ejz6lWh5mH1Kvnc7vntpXmNcjoXhoUKjIU9O4RlZ9kFpI
tnOjaAjArXVecIWXhPIYB+Oq+RGo4iwEZVVYwPs8iNKqxvS2HuBISKjY+XcPiqqr5BvUV9/hcDgc
M3j89Ia6wRHnJwJUl5luer4tasSvRylf39uTty7UsdjV3/mm030e94zbdea55gHc1MeZkrsM9uur
XNLkKT5DnXp+p+4YX1KgnCa/hVeAcsAV1+GO41+8Mh2nX1gEuAsuFtJyPgZu0dnc43xq5Gbp+xn9
ezs01iqbPy7/trndrTZQ/oflOUPL+tVt5SXH3MrprjpivTu3GB56kESv4rEfjQr8EthTMlL8ieeJ
84/b9+9Y1y8078zz75o+OcPzxFQnqEMzsYik6XKRvtHCZW+AxeTZ47zm27zMn627NLPJLq97KmdP
DU1zPbXIWzHFTvtGDcRiFlznTva9APleRd30xikEbWqDZ0iE0wRBXgzOlLRbQp/ExcZIENTg7GJM
lUTF0javLRES6n4iEnul71nhekF1FbsEutNPCF0D5NruqMZEcpSfrVK+prentitfoN3IwGeXxuLJ
vhLMy5SXyvs2WFd2VZY5J/ScvJJNkjsVqzzJ7b+VFk3PzurS1qyX434w0u2qt7NwY1q9ZivP56tR
aQ071FV2q1ztXuCeCf/xvj5p28j+71e7Fp/6J3LPhCW0pLraZarVbTbZRfim4+xFj83qnSFNN24U
9Uwgve4uS93gJilq6HiK7zImJq3Y5u5N/0uP6YlV5c6bNjhw7qg/eWQ9b32nje+gtK+uVXqKXd5N
wBLAIK5z0r4XLG6GQsOnaQfb2NjSnNv+umrSBnlLS8Prru1VF8Ssq0EfqZESwNn5S/nJoWs06cFp
hcKXVE/xZR63qNIl9nHf3sRmHxB051RXgZhORvjFdU0W/rfsyOsFNatBkstK1i8njk5+cpbY7n3O
6wq7D/CfEnRbKLqPXffcbeN3UpXmka9c7VVNZS93Pd/GTmFnvB+xjBRlJ5fVdormXUJXxquc4jtu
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
Q3Ovwz8/S5vfafn/Yu9L4KMoz4c3IFRRvNB61+yCYSdMNgf3LJMVEjAxF0k4hBCTTXY2GZidCTuz
OUy2BPXDqoiIguCFV2lRa1EongWsogICIl8tVNQqeFVqFVvUPy3+n+c9ZmaTYO33+7ff7/d9xZ/Z
ee/nfe7nfZ/Z/WP2Y+vWPr215MuHvlgwrWPeh01rPn3viY7Vl915u/XHtw5//k1Hp3Ho2O4ln4cf
umD3X9+/ZuyBT+9entzY0vTQjyffM+uxr1qWLJq+ZO4349dXrpk7/sk9+5ZIixe/ODT7svPfGnvB
lCmN2nPRaTsLy0YGlZqRaypHvfbJ8tKb6ssuePOmB6/ectdlh7UV/TozFpWkzbheGvL62ZnnP1rv
nfFyyb6rBhQM2ef19H+9EJyVad43Xzp5QMG5g6pq/MtuhGDiV3O7f9g9bDzwSr9rbxt6b//Pt88e
Fj9z+zDz/szWvCv73SBlXFnT7+G13nM2Dth1c+nOH3a/UbJCEZ+pj4lvXLD4yQ8WPr++OHr2zssW
7lnybPSLwq/1/EBdfk5097iGpxIP5xfu+tH09xffPGyntfbHpb+13lv/6OkFu24au3Xpwe2jR/zu
YPTTI9dcrE/ZVHHq6XXrHx2obx5eJyfjB2//ZNzzv1y/52D8r0e6Np0+ZVP5axfft3n4FdElz3yx
/5U35z+z65o/3lpx44d5Bz99dMGhr1+7ePP6R88befhj7UjJ1x+9Mu/P4+5bc+jgmzOPl3/81xsy
Z9Y9+61n2zeHzPzt33pWHU3kff237GMX792z4L+OHT6+7oOqeV9d+s2ETQvWdowPfuuBLtuOLN/x
9f4l5XX7t/3yhes3V97z1Fv/9ddv3qkOXH3sqeMVI+7clnjXikcP/f2eVd9c2vTAo4WrDyWO7H/z
+XvebfrB0Oz947/8+z0dR/5+7+HRX/xuh3f18KaMzh/NuWFMTbD9/fc3PLln97Ibli2OV+4Yesqz
eRuDD2VGl65dtTdz1b0ji+6OWtvXNJWesmbyuUjSvKtvKPz1wuzCNxcdHb5uyJ6hD17dXTot7+ot
aD8GFn08cSLK/bmnVdRf7/Gs7fSknXzS0bziK9GO/KTeM2PJlCv3T8obVLhk0t4L93WfdflGz1kF
NWe/nlYw++zXsxaWKGePvj9rcPMdo9dlnXPL38aeOnzpkbO2vjL/3AV3J33jV867Zcfz5+xt/3TN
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
