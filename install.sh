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
D829Dv/8LG1+p+Xr/xd73wIeRXk1vAGhiuINrfeaXXDZCZPNhfssk5WrgVxNws0Qk83ubDJkMhN3
ZhNCsiWoP1ZFRBQEb3grLWotCsVrAauogIDIXwsVtQreKrWKLepHi98572VmNgnW/s/X/s/z/8XH
7Ly38573vOf6vmd2cx5bt/bprUVfPvTFgqr2pg8b1nz63hPtqy+783brj28d/vyb9g7j0LHdSz6P
PHTB7r++P3/0gU/vXp7a2NLw0I8n3zP7sa9aliyavmTuN2PXX7lm7tgn9+xbIi1e/OLgnMvOf2v0
BVOmRLXn4lU7J5UMDynVw9dcOeK1T5YX31RXcsGbNz149Za7LjusrejT4V9UlDHjemnQ62dnnf9o
nXfGy0X7ZvWbOGif19P39UngrFR533zp5H4Tzx1QUR1YdiMEE7+a2/XDriFjgVf6XHvb4Hv7fr79
qiGJM7cPMe/Pas2f1ucGyT+tus/Da73nbOy36+binT/seqNohSI+U9csvnHB4ic/WPj8+qnxs3de
tnDPkmfjX0z6Wi8I1hbkxnePqX8q+XDBpF0/mv7+4puH7LTW/rj4t9Z76x89feKum0ZvXXpw+8hh
vzsY//TI/Iv1KZvKTj29dv2j/fXNQ2vlVOLg7Z+Mef6X6/ccTPz1SOem06dsKn3t4vs2D70ivuSZ
L/a/8uY1z+ya/8dby278MP/gp48uOPT1axdvXv/oecMPf6wdKfr6o1ea/jzmvjWHDr4583jpx3+9
IWtm7bPferZ9c8gs2P6tZ9XRZP7Xf8s5dvHePQv+69jh4+s+qGj66tJvxm1asLZ9bOhbD3TZdmT5
jq/3Lymt3b/tly9cv/nKe55667/++s07lcGrjz11vGzYnduS71qJ+KG/37Pqm0sbHnh00upDySP7
33z+nncbfjA4Z//YL/9+T/uRv997eOQXv9vhXT20wd/xozk3jKoOzXv//Q1P7tm97IZlixNX7hh8
yrP5G0MPZcWXrl21N2vVvcML745b29c0FJ+yZvK5uKX5V98w6dcLcya9uejo0HWD9gx+8Oqu4qr8
q7eg/ehf+PH48Sj3555WVne9x7O2w5Nx8klH86dOQzvykzrPjCVTpu2fkD9g0pIJey/c13XW5Rs9
Z02sPvv1jIlXnf169sIi5eyR92cPbLxj5Lrsc2752+hThy49ctbWV645d8HdKd/YlU237Hj+nL3z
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
zoeJBpbAmKz5DWZpoc3Pfuucyz7lztSaTkRAEGCUet559GF65wo8pxic8LgVkoknXPkOQsRZrNv+
+HL79JftDy+uPr6OdWlrvx4BCsOUqEgeipsWoOi5IMS+oOEM9rJFViuGzPe1350Ma+EJ9WJ2D6dx
OlLlB1Aipt4C0KOe8HXLS5qwplgj8KfcJn9Rzsx0EuO04DDvft1e+rXz/b21W6fTpavQ+wSbnXMm
DYw4edzHatj0LFDJqJbqfPQdvND+5dT62ctQOw5rU1NuHavUXA+/PANHZRquoOqDJ2u/3uvcvdFZ
fheqoiEbtfDTw87DL2XxxKLZgl0x7UDXJmEsltG+enf95LX0yV/Wfv1pYfXhmfWry+nS/bUnX3Qe
3lk7e7tz+j5vltWV99rvffPPk++0r72Tnrr+z5On2qe+Tm9eTD+4sPb4u/VTH6aXr6QXPll9dCU9
swQtrj05C5UN0/WnksixjL3037O68mH6wxfyc4+fwAA75/+/8/351Yc3O+cutG/c/9ejC+mZn9Y/
vZMuX2r/iBX0LvLEUcu0X2EAF86t3f0tvXm2femD9StfLvAA0uUL7U/vpzdPw7A7107zvm1fuoVj
u/dr+4d3oAmo3X54o730ydr9M1B57clH6WdftC+cTe9e67x3v33yFH2GlhE+Qy2ky/fS974T31g/
exEmoH15efXBTfWN9NHJ9Nb51QcwIBzK6pPPOx9fbd/5a7qykt7+YPXxh+nSu+27v3DTcGYsg+e3
ff4TbHnt3rvp0vfQ+9WVk+KwPbq2du/z1ZU77SuX2ld+gw+tPr7YeXwXJgOmnNqRh84yOt+eat/5
mg/nQnrvH+mZ79b/8p3YRee/bS/dhlY6N+5yDTUT7U+/av/0cXrhAXQum61fTnUe3oJtgHDgxgX6
kjrT0G2a9PTMD6sPvof5WD/55UL73uX08t/Fapw72b5+jocMu6l96Zt0eQk6AuNaXbm9/vXnMGaY
n/b1252H7+OMX30IkAaWAdaT98Lqys+4hMtL6T/u81YiqGEZDCy48/Bl6OdCevk2jHb9+sm1b0+l
y+/jZoX5vvwJVr12mqu2z/01PXuZv0zt1YPAU63Rhk9v/rD28zewZgCmFngReDTQCN+mj76CF8Tx
uPVtevn9nhcGBnpgr/L26fztQc+2gQHcxO/+ml78uX39y/VPf15duZi+exF314Nl+jTBPfj28gVs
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
