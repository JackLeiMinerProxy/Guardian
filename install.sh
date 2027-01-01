#!/usr/bin/env bash
# Guardian 菜单安装器 3
# --purge | --install | --upgrade | --uninstall | --rollback | --status | --public | --start
# --dir 安装根目录   --cache 缓存根目录   --zip 离线包   --yes 非交互
# --aliyun 使用阿里云安装 Docker   --force 强制重装同版
set -Eeuo pipefail
umask 077
GUARDIAN_VERSION=0.1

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
  [[ "$version" == "$GUARDIAN_VERSION" ]] || die "安装器已更新，请从仓库重新下载 install.sh，再选择升级"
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
H4sIAAAAAAAAA+z9B1wUTbcujnZPDgxhyDlnhgwKAiI5iqAiUeIQJEoSFGV4jUgOkhEJYhYJKqgI
mEhKEBUQAyooKCZERQS91TOgvu/+vr3P+d27z/+ee/coU91V1dWrVq1a61mrqqdV1aD/9o86+KzQ
0UFSjRU66n+myx9IQ0dLQ2eF9gpNbS1IXUNdU10bktD57ycNgmKjY3yiJCQgn0B6eMx/Uu+/Kv+/
9KOqRo+P+W+Wgf+N8dfV1AD1NDTU1TX/Z/z/T3xY4x+9NdYniq66JTLwv+MeyADramv/m/HXVNdS
X/Fr/NW1kPmvpY7Mf/X/DmL++fn/8/H/OfxzDOK0sbC2gGAYgmDwD/o5CplCGBQajUZhwBcGfLBE
HBZ8yAQCjkghUygUMhsbOycPFzsHNwcbG1WAys3Lx8/Pz84lKCzIJ8TDx8+HNAIjV2KxJByOxMfB
xsH3v/352QZxEeBz8Dk0LAWhuGA0F/zzBiQCQSg0DCP0Ln1gFITGYHF4AihV44TQEIzGoJA/NLMS
jEJjuDSwVEkf3BpHqa3ZeG6tCh5NaadkGRNwgTCos1Txd3vM5kChJBcMIWVo5v/lQi4MVVIDy83j
qPXzIcQGClBcaC5oNbQQZcIl3ThgpkHASHJ2QllWZoxkKxkUpyIGHPMwhNWnY2LmF42M9haYu608
fdG6N/B21WHMcPLwKugy3nu/N78/57RoFsm+8MYIQ9d/OKxIF46Tux5qz/BMaRD2DW2zL8KNZGHl
OsOSz5HP6fpNQzy70d68R9iMeShs/ZDzGkY/qV/gBmzV7waROtXPwNggX6iabIySPGAsSZUyhQnG
1RgrGSn3ZFSWFYZkZiVhZlzNiVojtcYKPhdHYm+Dpq+JMjx317O3D2PZb/95+3OjUqHMhNubP4Cf
r6ql523Sjnj2W9OLDrqb0zOPGcTf8zs7YZO0/ic0KfI2S1c8wngYO4yexqG07fcNU6AjQXGMfgKT
QBzaGLfXjxOLNtWGeJKDIBxDXQgi9d9AcXH6YyRRWVwSWYow9ZEB32TULcpmg4vp/oXVj4wEt7nd
933wWaU4TSihnWfB7AOjc5/VHisCz188DNhK0gr6K2udEyQj+lcW8r1vOAWigh6knCPXAVrWDGNG
B3RnjW4MY0ZyA5Bk6ZT0Re5mCTrCWO42Zbu4byh2B1x5K/kc7zQuVQht7NwvJHpEG9WobNoI8Va4
iR6BTjtfAN9HggIYqOSKYohkDAoq2ZShaiqXBGmNJPURChnyFDYmm0nGZoAYEkqG50B2g5r9/RdT
dbVX7L07vxQvnNOU4fkrqwuiktZY+TM2gEO2LEKWk6jEiVlUqNhT02mxfm7f0NVBcaiWlLqB9rsz
E1OC+n91pVvov41683n1D4ELSEFA21tUSwva90m/NjaMNBBSbhxEeshb+WAvSNDm6aR+Qv8ZPm0c
48wR7VVIEdq0Eccw1l5lwvjVA7T4ls4y2qskhdEZkbJVqjXKNc+urKtQ2vD18WIh6J8FHwNv+mLu
UpynfZ/TnfgKv3CPM19rq3hPON8zfJXEtuEvjCAskcx5w8wKhci3IlZKhgd0P5sTdE3tjMX2wbWH
6wdvqsUKz5kHYyWkTGXM9llBWV1YyRzYSVAyR1CCS/KFqFOYbXD0C0Z1+FSZpWqmbTnOYKutwZfB
E49rh9mI+MadKeeID0X3v51d+3SYceLu4fsOgbOUVF2565UtyQ9dR79zX+yfrL3YL6QynE5VisKl
uvEeUQqi8DUqG28A3Qc9PlHhRgtyZpw4ou3SfwY+Vjn7qMXW8HlH/LMb+uFvwtlc6Tebkxx8Xp4U
+2S/67YFShu3yqQRBVcMH1E4E7rKGDb342JU1h1oS7ZCw6hsTuMD3jKaxqAfBH+MlT+SZnVxSeag
ZDTNrGIYRDZkFFGmMjxIR0Ef87L7T2CtXls46Ss7aebclHQy2XhCPnhL1pfkTcGrbHfsBNTzNEvn
vOvXQxVIRHmMsxtXdAqpRiln7aXBlUNSjVYs6lN4taXN75D6eRqVzc+Q+nm1lZHx5W1UXhpm9n4h
GOvXCGYbzGhzMxZwhrOyNOE1xgKEfcZWwVA1z4GsLpgqKgFIB5Tl7M/DWCWY5WkaW5tWm+1HhgTn
X+/POGlZJOadkGfpdNafLnvSYl3n5AnjbvIGjbzVba/jjzUaHn18ePewvuJb+eBt3qsszQ2PRHmO
TpZVVe6XiNo8vkm6cr+UnrYeX3WeVjNXV2W1TZZCkEXqa7MTsiQ3vuwQk7sy660sUoupWbxOXJUP
TZxQF/YG1VUIwUK8FQ95j3Ad7PD2loV8XEg4HYigidmDlvTIUmaQBGE2hiJbFqCdZGojU3EUonMo
UFNlYVn2bFkOBaJCfFkXd3OotaMUWc5U05XTrNvEP+Gvzr+GbznTw5UKk5Jfko8J+r+Y3TS+tcy4
m6Is4Lza9MQL/b/ihJIucLzNqCg/lyleZemzypB7MO0sNnLLcd52Q0vBUtL43TGbvywCpZq17/He
Sz5cbZNrbnVIZjbwhPIJ7Q2H7uXs227ipHZCuRq7YU+1u5WNedbJrLzUYKIV6QTR6kJWHuNMhZAK
ELozB3sEMhm8B3ukNrrlf7F/2zo2MjS7Ulv/QMfuTUIpxze83lU+xh55OoAEnUVLCEZiPNKSDSgS
PJqYtCY46y4jawbOMzhiI7aOopBgDI7YKiZQjnF6UmtSaCkYqelIZ3pQcgd2eGzlkcFUwQx60F9+
HZOXNPJfdLQOVImpWSheGnCO75is36q1wWfWdaWN/YO5ehW71Q91e/nnyG0/IZTq1v3f/ePvHDrg
1jF5xdV134rM/rOGQo/ILj03TnaOsVNUscc/uFcpJ2+hqJqfkK+SNT6EO/nX5b+2Z2gCHhS/szlr
baojdSnX3NpTytciJOeyRUnOKbOKw9meUt/NY1JMik2caNWyUuZMHp3N4r1LTVWwYFhIj9dViEPS
47ydfcleEA3yMU7NTpZWNZaWULU4bKwQ21mv/QFtNbM3z1UBrVC/rt5VAZdnUEHns5EyNXlccI1b
SPXWwW6Hg9sC0tapCur47BY9Gr/bZ7eziHF72uhu/qrNX/0P7hOxKHXZye99fXJoP+4nZHG+kX6w
wa+9deCUfeWVvJz8mEte9le+UYt2Oez48BPa79/78pTw6BftnWIP6aJFAX3ExkUDB4e5L6ENj54B
Nn1WTZv9+DLO6KmX8PWKgYh1ubYfEt+8UuMZP1F2RcgoYmrtfFRr2sOE54e+J75x3H2heLiyrszQ
LiKi/fDHw3/lzwe5CSiLXdsgHCLoaZlrSM9weUTcOvZgzGa3jFLHOtk1Z4+cHcvOqT5bPRS5McrB
wj2nJNezy9lalq1AdoXc5ZySnM6A6o1BA0FnB9S13JQagxqlOjZtkXI/9kz2i40gELeBk9dzcZsy
VVae7w6qyVbfu+HgFN9d5WrA8LxURaLxJhMjW5BI82znY1jgO+/RYH60Fc4D8g8eIydnsTWJJfBG
aTPuukpZ+zPupsqSFRLgCT4TqmO4zvjpVB/+Zzmngwb32dw+Qz5n3eAgXF9Kjbj7YmyopUiZ3Djc
u6+Ey7lAHO9gm5qJy7ikq+w4+OxpBN6vOuZ1X75T2VfumqnNdikyO6Xnd3zsKFdZIVyV/ebzrY1F
+U9c7Y+li0NzuXe2bsxcFPeeFBe7XnlXKRJwdstchElHTbtaXUTd8JvGxnl9247d13YkVeycnbtx
2eUZT62X9o+jIdIOfz1328yxb6HEMPDe4NMk+cHVJ4WGEsJ3ZBa8OfrEuW/TQmhl0Y2eojcXwzrE
5TRLC3vz7QISC/vsy0pHTcu3Tp4ce5wrnnM6e2z09Lke3nbPNfUvwFc+j99x5SZdD14P7nsa4LtE
1UbT2idn/OT4/RybMG60nLVil9yVA1VSNEK+3YGTA8ekFBttBN+SU2XH+vS2tpwUm8p/qNjoCt87
r/e5+OS9LWqXZaNu56We4X3IuXfDJvNGMDK86/JSFWxQl7jy1+VhI5K90FfNvaXHOJL3otiUxumd
bPs9DjYLGQeL7dpzmCyfJWQrY62SJQa+xYzjzYezPfh9N5O6N/laXKEGXLtSFVAm8FbZ1Lk4sUxU
JtL/rgPewVJEaPvI4XMjVR2Tb4LOvbs73FXZ0T46JbBqxmZ4/P0x4YT7k0aCd59UOYofS5J/knTM
k7TV5+DWz3MG+NnL1V8frS+f3dnzotj6ek1Z/hMOjsXy0NsLvp61ch4Zl4Q8tFKp1mH1K1dr94xW
t7Tiq2vnDzu82vgTmmgd/vQjqcXn8rH7XuzfPl++7/Uu/vbcT2h9YN23g+/AWULacF/FXNjtZ9ee
rFLd7LErbWRrmcHw7ZGt86uKXKvio+v9FLvEKN+2zis0zUYM1AYIZ2JdJUYj1+ewfaiue3TIA2ia
cOuNuTJ5/rkB1loT2WActMYtbh/oO8QnGMbjb3HKXJArSDBKKu3A/WzBGan+k6nmuqlved3kcDvM
nVPf8owobDSPcTePcSUdt1Gpv4S6NG4zVr+n9hy1mWvGkOzByMz2kr5qnpjML61qfhiooODxYD6L
w1DCvJhZ9iuGSvb48hhY8bXv0nbMzAu65ezUSpoJa0sr5M8NL0qwUK51XpT5ENuoNSHyWEj/Ie+E
yOKxqTqrWG2u9te7aDU/XlbyPQ0sm/o0IfZirGnVZ8cX02PfYybo/bdaCoZ/QjWihhYCO1stB2ez
R1KkO35CDjGvteteTH7JupCX+Gq0+qnrto+1Sod+Qs4JDqUW8yGLmS5zBl97tm6bOvVF/durYpOh
hUTpiabyhZKPXxKuDPeFfKKtKjOf+25QUyWev6OVr6x65eimt9130u4UCA7eSespEHx6rXdX1iv6
rcAusYx8j4DEpt7DUfcb9Ub8AhxzKN+87+TYF+briuQ45tg3+/fl20qnFXGVK+mMWyQel8xV0pqw
OH287xA3WtXMMVtIs7J075GAzrRvFD27b2ST01820kdIpxtJmjwjO/NGFNabONJ5BxQ2Ae4Dk8Db
f6iLvjPFI9l9zE30g2wkakiqH2gk+exj2YHZx7KELDzI0qpQbOeM1HgCqkslp1klSyWnSzmnazyF
78V4q6CFke3HQ3nnvXWnfqS5UC4lVfH+hASVXgf9yGh1cJ+O0k6y9Du2KHLnJyQseHmnXoJlf+ux
yMMnV0e/almVt5NjPsF6S9VXy9IfmbuoU99+Qj7z+Gec+Tmr/QbPcmh8OPjUWrxuagjfuyg+b3vZ
4YZeyzaOXYev7BSVKvPf9jyow3X8c3Bi4Cs3ufrB4Q+Xbru7G13/dLb8sY6NQ2FsulbHoTnDwE8X
U06blrQYPWIbvt28dV4/oa4oqn3qyrzepY275bR0E3eIiuTWlazLuOqmXbtJTVtQa81An5zd3bAH
01psgo4lKiXR0qqumubZtwwAf4UapHU3bJZla3YsV9Ke0KLTSPUTCg1r1xuZ9GuNa41r+2uN0wiH
+NbTH6ynV5BCa3pO13SZnbxqM1n/TbnShzT5dtbTwWJwIcTtvEvr5TM9jc/tk4ZGblRekpFdTPHI
NNkkIf2d2iQKjqFGGsWkn5ogBCyB5jgu+1hyYHY1/rDlYUx5xThZpt4GjMWImM14PYHfD4zBYfLH
+vr80xxdF+0Wqtjx4yPHApRrN22y6L2a/M2S39pDNIySYLk6aD707ubdxzbl7aj9K+DtvY7yhraY
72Ofy3nuJUU4iu3qM3x3LER1H3fXrtw5XKyby6fZHQo7uo38FrWGTl4nX56cd875XieX+H7E+mzO
e7rhyX6nx5h9Vcp7Z+ypd/ZdEVf5FmEXPzP41uj+yRv1pnYfW1WnyDLrnWIMNqf0PvJ5ULb/lk68
x6BGQKb8iTeL+nX+tXcjdVYWh4Vu/wmpVcpJdg+tUNMu0uoa6MMZfIirGzm6XW9kvOPw2oyEWb8+
eZPi828tV4NyNZXJwFyxYN2QOMVT7P702+nN412Fd9wV1TsK7+TdL+3J66FWX1d1DuwMuh3QuZmz
SrFcWps+die7YI9i50Z6/kYwLKdreqKA/mGJvw3vgCefoyeVevXGWfvm+bhacfv02Och7DYPQ2Zu
63SS5qhNgh9orOGAwVA4MmI770qNx3ZSDPgcZKMMFmH/fL/HjTmPD1mH60fbHP3mEINLm9MKnlob
Gks5c/foRYZ1xLqh17HfAuWOSV8qciqv3ihD9m7l/hC4zzMlW3HLtYWqzWWFW7U2kzQe8u13AEPl
yftha8z98amg95ly+ecDq1vY/5ozxJv3jeRsfnWof3zsbcz0qPbXlU9Kv1Menf4eONtxMu6RbdVb
T/SG+qmj72d3ec95rY/X6nj93Wjig1iDXuS1mHiHNwkBtJn9ET3H/DKPZJ2yPeR/q5h+7HCE9Izf
a33XO+k16YyQKN8E6VflypM7X5/0/vbeY2rbwadTY98ftFrrVdRkSs84ZPZuXOu3KBohfinYIP9C
c+xH+8142px6YIZDwtA8zi7W3nLeoNVx6pvGxSsNg99aYht32pbVrOcwPMyWMPZmS6QTUL8WK+b0
v4U9KJt8GZjLl6DvlqKxReZpn0XLyVeBFipvciuOF8xpvJa6MrdCMU54426NTI2GdRcedZSV6OQr
7gutbS9Q1qYHhJ6+Q1Lsvj1iW1+fVtuew7s+9GQPLW+UhrqsWN9Dd+5ao3B2f+UlOU5b6r4KhawR
Hb039vrbexx4Wu69fyb4Znr7+NkmOMhtfAvXDJSY6rF3RnmcoDm2sS2QIRqpSQUGpi5K+8D+w8b1
ljknVLJo+a6yTgbnaPme6d8U8l3ZTrrVtcqVausWrHDwFJczKAx+XbYr1eGaucDx6hpREZ4Y7YL2
rnaLxzrTd3Yq9bhui3FdqT8vciXB4GWBPH69ecnusqs7Q+/2ud/ViRDtsZv3mv0J1V7Rk/L8CTW8
eCjyPWx81pDjuLNIzn2xpNHxdGX1SZ9a2fny5y2+OgLyn2sVZpvqlcsGjbAfvHKvxHK7rh75nJn+
+bZb2vr5oZn4iMCMETfP0vOppvc4T+GCuxRr3KKLBr4p3vMuzW2wamIk/DgzsPVlwbzj+KVXNzdu
0+v4kVmj5zB5TLeYlmD1sOd+4qvXLm9LXT88OfPR1v6t+OSnFtMXrhOt/X3982dz98t9v/aDPfzU
i0K1pP7W3Wf2f6F5PTizUKfWu702c8sKoNp/sG372GK++mPr2CJ3yfN4sZ/Q3NAH/3uJgbZ7dZ8n
7T5a/rX4wcfVq1tTA0a3pf+E8MpnYrzm+r96iG/9pkvjy6SEPbxg2bkr4d65y837Mvr2Pz77ZWF+
S0R6MMfhz1aO2VWHjgeangx43znS02d5sufK96i381XKmhO7bOsHSpRn7pw81326tr1c+YP7oTmF
zttZKZtCa0bo9SX0flu6c8eFjXZKbso1hrwD3o2bTNflofrzYs49n6qtpHfl6pxxOzpCjA96qc47
oyz4QXoMUvCCvIlCCVxR6uzNQgmc/ujOGWcgEFOf7TxXiOXauxkMJWxJmjm5mVujRyl7Ijm0vovu
1JGPre+RPWQr5oq20PVML/KZ9mI7XSOsPlCLLZ3eWHeKUviWfOPSpdBSUVFVzwsr4zV3rAie+Th+
727a+Yb+yU8fx19PnhfWGf8k5DEaNj4VHCvWGzd8IXhbw+Ti2g8Pt2QeSTSd2La3O0F8JnGH7YnR
CHn3NbXHQ7asvFpLiclsiqA3Xp/tu7VrY6aKTQL/zPbH+I3Xize9sZx4t3/GoEloMeKbYa3xt6M2
h4DETLR4dTY6bJl89Tplced7sfijzypvWi+Wq0+t1u5wutjZmtt89Ntmkte4V1dna6pb34stOqdb
aiZLqno6uhrfJmUnSXTNhOkjxZmLO1c/fzp+6p7+oR6lnnIRNZrYCveZac7DI/wzCU/OfzqQ96W7
NddoFyVi9UH3LdcnRR1OTX0wfVKw+3ri9ZcCkS/O67bmtiXmvuLf2R21evyDuMQ3sTDzTW927Ty8
+/qCdVFKg2mE/y7Tlk9J+U8qXwfKfzfa+iD2a7l0eMmj4kVP/5rXzXrbS0sWDw92TNRsHDfNvNAQ
/H39iZbRAJVZz8PfNF62jOrf23f0qLPb+J2cK/n0Kl2bmdCNaUVef5X4+dfK6t7OOp0/srHuzCF3
lX29Z0qOPSlY21gYrnn77aGLP6GA6KAt9JiuPXyFebdqNtllNd6oOG7jTdNQTj6+qZNs0u8ldQ5L
9sDOkMYhTd5IQbgAbXUq66xxbNvkmSj9cbxdgnL20eTQuolDtipALDryN6okeHuqXBQVnMg3VdIx
Vb0Z4FI5XNlANrvo2+AsUrKz9JFz0M2AVRvjC7xw4QYljd8WSw1cKfHRO3Rqy12VA48MbjEsaZwv
Dyy9Xj7SwF41crSG7fPAVMz8hdYf6fObq7ZeuPcTyu3xufdd+/n9Hdq1L1MCz9YGVr8pqvsYOjn1
w+Hwpm/iM/Er7+9QKfNqWPtDqW9a89Ynjoq+nuijPywXUkomRh7+hKR/OMA/IdpPaJp0v3XxoOWn
Tz+h1KQ6NZ9T34x2PEXK11q0nnnZdfVLL7u9Q33apcyA3l36m2YEzjT2xNV6brs62xtXtSqJrtfw
XTOgN+JVptCXVufAnr5cvsTD7SUaubpeuLcK10PkEvd5XJwuihgppy0KbzzF00mvMuyPcrQfyJe0
JleW0B8mDu5fL6jKe7vl0VVB/d5TYqc8Ez76lGp5mH1IvXY6v3tqX2Fej4TioUGhIk9N4xpZ9UFq
IdnOjaIhALfWecEVXhLKYxyMq+ZHoIqzEJRVYQHv8yBKqxrT23qAIyGhYuffPSiqrpJvUF99h8Ph
cMzg8dMb6gZHnJ8IUF1muun5tqgRvx6lfH1vT966UMdiV3/nm073edwzbteZ55oHcFMfZ0ruMtiv
r3JJk6f4DHXq+Z26Y3xJgXKa/BZeAcoBV1yHO45/8cp0nH5hEeAuuFhIy/kYuEVnc4/zqZGbpe9n
9O/t0FirbP64/NvmdrfaQPkflucMLetXt5WXHHMrp7vqiPXu3GJ46EESvYrHfjQq8EtgT8lI8See
J84/bt+/Y12/0Lwzz79r+uQMzxNTnaAOzcQikqbLRfpGC5e9ARaTZ4/zmm/zMn+27tLMJru87qmc
PTU0zfXUIm/FFDvtGzUQi1lwnTvZ9wLkexV10xunELSpDZ4hEU4TBHkxOFPSbgl9EhcbI0FQg7OL
MVUSFUvbvLZESKj7iUjslb5nhesF1VXsEuhOPyF0DZBru6MaE8lRfrZK+ZrentqufIF2IwOfXRqL
J/tKMC9TXirv22Bd2VVZ5pzQc/JKNknuVKzyJLf/Vlo0PTurS1uzXo77wUi3q97Owo1p9ZqtPJ+v
RqU17FBX2a1ytXuBeyb8x/v6pG0j+79f7Vp86p/IPROW0JLqapepVrfZZBfhm46zFz02q3eGNN24
UdQzgfS6uyx1g5ukqKHjKb7LmJi0Ypu7N/0vPaYnVpU7b9rgwLmj/uSR9bz1nTa+g9K+ulbpKXZ5
NwFLAIO4zkn7XrC4GQoNn6YdbGNjS3Nu++uqSRvkLS0Nr7u2V10Qs64GfaRGSgBn5y/lJ4eu0aQH
pxUKX1I9xZd53KJKl9jHfXsTm31A0J1TXQViOhnhF9c1WfjfsiOvF9SsBkkuK1m/nDg6+clZYrv3
Oa8r7D7Af0rQbaHoPnbdc7eN30lVmke+crVXNZW93PV8GzuFnfF+xDJSlJ1cVtspmncJXRmvcorv
uKXJBfQl3jp33vr43brKvheU/f8abmwbPpMszFuvK+3NdyM0/eAwV527tHco9GQsND25hUFJznJu
23e4aPCzp6WO712/bY6qxbNpd6aNCtaX24d/oJ+OtQ2YeHsJdblA+2X+HcPCtJCwC6OPr5pDclzr
2jQljnsLYjW4h70F/KV84EHdGKuB8dcrX3jl1I0lfTnh3ui7xo4idH+fToK8w9o6pZ3pixXcynb+
bXUaucp2islb/OQ2FHaxkvWo8WtFTj6AJyS69d51fDViz6uvP54mr9rdvHn8UQZ5VcqjTc0rRPjC
7bu/yr1I/t6ye+uqluRzoq3eoZbGoVl3kvvP7g3FhTqD3jLcec/pKnvz3fzdW8Lwmexz6hLVyBEB
18aW9tfFJk7ml2IyJ47kW8MpMPnqzqC4yc1UPrLbzYirox8G7thJqK/nVWdcl+QmsBeu59LIhQdJ
vnI8gPrXW8Tu03ZN1oo2nbft7YuOcHudsD0/vidXxPTA+sa1j+Ai9Rpn0KN714rcQI+4SfTg/ZEq
doY3g3MjaY/Kbu7IjVR5t9j1+Puhr7vG3y22NTSVHHpn37ZrTFd1LAZ9Qdn3HW6RcSe5bhvuJ5RF
9g59fP/j7PR2Q52gT48nTjzVPPrctTcUNSyMRnojLL2DNMzV0jYijN4BY/3R3hZtxrqYUMyvA0RS
s9UFFBkMZm/a7Ta+yALfZl8EQL/lNL3VmT0Dkth4rZBPjqd7kH3MtWm98mNA8SPFQ8emVzG+749q
ud56Tjzy/XRt5Dv0++myJzcelTC+f8c9f0dp29nVVPIdN4kPJcd9sY27+ajB8nDjw9MJE3LPL1rX
smHPr/dsLA6ZSm2uOh0CYMn7jTlyW34cDU0Do7SQXH+Hb+WdUx2pcuYZ4Tkxc+ZlEfaplveigj9s
kTdw4DdQ19K1OlOvFBJz+Psu89DR41NFW2NCPc3Hb32cOHtfqRXomjF87ZvG+cdm/oNT0mtreJrL
L37Tm56MTfTUEsu0d1P5mrBlxR3t1te9Id58bRZAJH7zxgQcOHESlHfsPQcTPO/Obk/fVR9zKWhb
zpzJ63Pjg6/V2F3fNu1wWlDnUj/I0yZph0Efvf95fufmTPv97BnqDwQevku4+C0Ac9NOQgNrKgfb
SQFtoH7QDF3DAyZCLvvzd/b97KI32Md0J1elXCJwNK/gjhNtC+vfZhJu37ZzMTfJF0nbL/FHhaPD
7W8+Ej4nHGd/EzeJeyS8OxLaJh2WfC4clu4K59lmdP/ao3W6MBhshsmKc8IQV1aa81foAgo+R/bN
YhjrWrRhJKFhjpq+Aoci+vWcylcHCxpMxrsSNFd1rT15+G1rnRWak7PMqcj9wherxOH3fJaZMs0n
JtR5NfZKwX8VckuwrVnXxVhPqLZjTYMD696hw7ms0Pit2+QA8VJZuEer6lb4PGaM5jJzxh95djVR
mlcwCW+/jJsWPicgfIQT3bQCN/4IRWkzlgYyCBjdadHGCKVkEUx0lXcw3GECcvbOWBJMvnTGHvTP
kf+TWyb+f+rD2v8TGOsT5R/sE64ausXX7//j9/jP9/9orVDX1fjH/j8tbW2N/9n/83/iI2xngyJ5
QzAOwkGcujAE6cEwTEVDkDwGBZnAaBQ7BEMuKJhhC1IqBob0UGhYHouBTFBoFBULztFY2ASNgu1Q
KIjkFxoRTccr+RCj6D7++ChfYkQkPRwfHHELhlBEmAxJ0VAQhLQuh1yNRoG7QJAu0goWhdXDorEm
WBglh8aidTEYSA+DxVBxaEgej4NMMGgUBdzVBcvJoOJBGRaPoRJgyASLRnFAWMgFR1rKJ2BMsKil
PCxDF0sEeSQsFY+GqAQUs74dFgXh28hR9HCfMDo+IppFNWlbVHAMHb/tF82EyGB/8raIqBB6FCE8
MJ6oGhMWqQmhCDAMEZndAAzSQ0GACRDEhgNMwsEMRZAq4iHIDIWFsG3E4HC/KDsIwqEwEJkGmK0H
/mgoeOlSGCUPKEH4yA6hIBc0zJBHoSEzcAy3YdvwO3aS/SLCA4IDCYH0GLI/3S/Cnx4CwUQYi+Ki
wQgbAdtgCKb+wUJd0E09PAZvgodRgngIj7BCDrBREZQr4iBICQ9YBuNgZDABfTHBYXSkb6SA0IiI
KGKYT0wQk+YjK4/8IB0C9yABuRDQBlQjkkED40bFghugYTTSmAkaDa2BIYwLho2BAz1BxgAHyl1w
BJCCscLhGDRQj0rAQXo4LI5KxEImODTKAIeFzDFotBNmJskO9BbbhvSQw58eF+xHX58Q7keiR0b4
BS31ngLKvELoCdHk4Eif4KhoUwjwFgORdMEQGEIwCkn1UCgUIpsmKBTMOgfShUGGAQUR6fHBMYRo
nwQymOgxsdFIf99jULAAkHI3GlPgIVgejfAFhdIGA2AJjlejWd3VQ6PQ8qBLvDgUxIeDcaDLKEQ0
qeDcBIPCuOBRDH4ijDcgENHmeNAl/EISEFtYHoeDdPF4MBYEvDyRCJngwTjg8DhwDYoMCHPBsiYU
EE0YEVsqAYJ4iShImQTYRUZDKmwUSJEdsBhLROnhyDCVACYcDgWTgawhcsa8FscG8hGWolAEHMJ+
DEMPR1nOY46xNmA/Io96BHaYSgL5BBSKnwATFIkwZI/nY2iTQTkbKKdwwFQOUE4B5RSYosgOytnI
DD5OmIPGBcq5OLn0uLlgKi8WovKRICo/B2TCjYHWcEEoAy5OsgPb5yQ+NphkQGbDOeBfJ+nhAR3I
cOOBYgC0odo41jmCgYzzCY2lg4GICg4PZF/nCMaXHuofjRzFxEaG0qPZ1jn6hdJ9orjXOUbRo2ND
Y9Yzx4yyzjEgODw4OohrnSM9nu63zifKJwzkWnpZblzjZEYGLdPD48BU9gyKiI4x1NBcoaoO/mlI
xEbTowyXjZuEvy8y43+fAwELp/vFeCHTICI2xlBTIjo6NAxMM0P/4Ggf31C6RKRPdDRQAf6GnIAw
Vm1/3yVB5AEZ0TESfkHAfCi5r/YkhNO3cYQG+0ZuVY2OUNUhhkb4+KMZjLYiICdzYNy40FTIC9EC
8kBCTSBER4HBhIUZ+kCjcDC1rACDBo5ZExuGEQ2sDyYu+MMy5xUWxVDGshSNMqI5YAz89/qYpfqo
/4X6QEgxuL9peEVkjqMQzY8HCoUAURFlAa5bAzTVsoZChEoXTQR6ALSHBhMAJ8nQJZAgfRJQOkC4
dIlkSI/IRjQhwiiYSIBciIIMVh6FqEdkJ1LJQB8TYaI+G4ynUVCI4FG0OdCQPicKbwSETZ8TDVIU
ByKIuuzgOnY2dhN2GCXJzk4wIWJhXSInuJ4LtAP6wUaATIhgpsNEyBwHJh/ucRIN9G1ZRyGTkNkH
NIY5GTiBVoXbCGE+8UxNR6aHIyqVHEmPAKJHjgbjSPf/pRIpMRHhsWG+9Kil0QbnLLE9DEfTQ4Ec
SMREhNDDVWKD/VVYmkuFHh8ZDKRWIiAqIkwi2B/AheCYBK8wn0iJbUH0KLrEUrkRAFxRPn4xCkwt
x6odHrFNQVFRwifcf7mWvr5vcGBweIyEkaGEjMavMyCL9CgJ34TlahKhwWHBMRIaTCT1hwpFNCp7
ZFRwnE8M3SGcGBMVS2fz8/ELAieEaHpM+FIf/CP8aEbyTrFg6smDA2YNcGAk7xAur/KPwqXWlotZ
hMfRo6KDwTz4TViwv4Q/PdpvmbAuoIG4cMLoKpi2ZPzkl8w/MgXYmVMAGD4wPIj4IUobKHMI0bnA
MGJcsGSGLg7DNB96OByOZUrwTFOiSAJDi8OAaYSDXPAwgw/ocXNg3p2wn5JooA2WkSUAIwvaxSHG
AYg/0O96KCKKBu5DA3nyeBK0rJfZIQxTL8tjyIgh+SXy2mBK6KLZfom8FU6RASQLciHIg5QCUlkw
BdghKgnP1K94AgfIk2DwAloVge6HCERwzsegkgDtBE6cPJkL1ENgC5geBE5wLRWIMigjceMUKWBK
koBZJUBgKvEAUecl6gKDoUfmI5uQgU0nw2QTItDRRACnkOlFACYWwBoqiQDaJhCoZCDybAgdGNiC
OSXugymBTAcimgb4QAPTQZ7AD8kBu4RgA3YmTAJ9xpKRvoFzoDYwoM9gjHQxbIBHGKads8JjGCuJ
eDSYvWBKwwwDAh5twbR380k0wGcqMkYYAkYeLwDRCOB+BEECFfQD8ANaA4wtDQPyMEQMAgdoALbJ
E4UgOQKRgNgu9qXxk8eRoT/HQZuJawDfgX0EtGKsCBwMXRK4D4mPZEIC6oUE+EoiMWjArlHZSCCf
QKJSgNpiJ0K6HKAeBx+HCQdQHRwcRBMSFrYgAHoJ75MQVUBsw7OUQRuujRQc7k+PX9YGS6ADzJEY
MNmjmfrgD3hEiI71/aUaSJuDImKjSCAfoBVWFjEmIZLOxpR9uj+JqTkAkGOLjg0L84lKWEJxyAyk
RPsE0L18/P3JseHBW2OX9Q+iegiy8crkQGarWDbWlI5GHVmpyQtBYPpAaGQimUAwU6dR28qBeJKw
BFgXyaaiWCCTiWcgNIqIzC9IjvG7DMUsU8QgTWBgFrRDQ7/VJuYf0A6BcPAShIP+BYSbS6LBSJtY
iDXGOADZIWQcwfUwy7TAoI1feBUFzA64PxZmmSOEHhQeYskoDsgoMtYwtAbI35qlLmKRMQJjxd72
i42ssWIN3D/xIcJcNmCUwwMBN0EZShSCkZ37WJauQTFpMYFZbUNQHdAaWDQBFudYUkVMC7fkByHk
sshGM63rn9ZSHsZCOPDnAmOYTcqjwXTHYJE6TCuL3ILVDh4GxyghcCNFAF3B4RIZqF9kAO8I3J0p
a2zRQETC/aOxhNioUIR+UhSAJn+Kh0EyaB0DSObVZboUMHNUgUCgCMzRhhmaEIXBKgNcBbNJEbSu
BUYISAT8Ox+QC8jRQuOZ+QgZyB9XG7mNuw0i0YFmT4DwPjEkhKoo/N98IcgAEUU0TPwnBSx5QzH+
FFHutn9cnAUEhB0tCYX9eTVrdHCM33lo6Ld1wCwNCRYMCY7JTpalwANLQfjDhQJggwn/YRSi5Vl5
PH/kkZbyOP7IIy/lkRh6KDaYdYwHx5SlY4CqUezwsjXQQ3HAumjOZWuAwqO5mPn6oC2OpWv/Xk4F
eSgGHviAywCK5VlwA8+Ch1lHF8MLZg4fRh7Hz9SAiKbWwwoAh1gQS0PQO14Ar4cXYnp1iCfASwQe
AwkF8ZKB5mVDQ8oUxFMgwDSmFyi8dA0VTyWigZWUACgczGYshKIBJK6HE8HpEhCPQJSgRxAjsCyH
OLAcWKZVYkesEtDw8gQJpmdBxWMhfQKM0yeicDZAE6Pa0GAu4t09mV7p37DTknYjx0R4BdHjOcyd
13mBAk0dXaKV/RpTnCkXE6x7rTc3dTLf8Buz88WGRwcHhtP9mVDaXUuTiaSXnARSDILDmVpV0IVm
Twe43SQqYhuA9bQNCP6iutDMw3wTaGsig23pCWw+kcGILuBaymVWEQuKiYn0ivcKQy72ZV3sxQRv
AksldFDXa+lSvj/zmLWEmK3IRisZgj8pBffNUp7KilIsrc+FKJ/YqGAvn6jAaEIUfSuWn3m9T2xM
UERU8HafGACOxP52mz9LCHE+zClxBnhIZBQnMFuIxKMwDJY7AKQGhn4FX+RRCPQGI4hGo5GYgzyw
uQi8lcPisYgUIZiKVY5FI7qUpc+B/BGQUSegFIkYpu5WZEFilq3/QyLlsUREGoF0A1uKJqMRaZLH
EUH7OKw8jg2xCUDCEXxAZiBhGT0MBU0FPivwcVGKwC4DKUPJAxxkgsHArHIONJBmpg4gA3vLCrPg
SKxAC85nOc6ybOKYpvVfW0VcIiHMX4dpG0FlrCwETBcwDMvOlCL6589lHQZBy9a3nwDDPFg5TCvM
Us+I1kctq2YMU41jEF1Zz2AhGPAH5okJBg3rAQvFRCHM8lMMXQRJYtAYPQwGYwLu/Psci5wDrmCY
zhYeOFQIctGEyn8FqRCURQVmYTk4JQ/Q4O+gFY4BgC3Tc8dhSSAFbQAkhuQj8xx4+Bh5IoU5asso
VxNKAYgYQZsYBPFh5MkcyLyF1uAAYsQjo8HJ1BO6BC5InkRlIlLWHOcmyJN5IB02XgQdoqhkkEfk
I8izAetOAVLERmFDnCl2iMic/5pQJHDcQHtETqYzR8UTAWrjB/cFdYkkIg2gOxbqEgCoi4igVhSN
DPIowGkjC5Dl2QUhKgeoy87BbkJGoygA4bqwcTEobKB/bBwgBf1lozAk2cg4JQoybABJsxGY55IU
El6AAlP4KCgKRGED+cCRBXS6UIAjy4bYCpBHUQGzBLRBUWIg9fXYhSCYwg7O5RhUDtA3ijABOJEw
DbQtzyECsY4x4Fh06RjQykEB9cQo8pziEJUL0MrJxakIUj2qECTJTcJLUrmpJhQs4D2gjZ3MYLUl
wbxel+m8SlL0KFIUPQ5QnxPU5+Dk0OKUBuXopXIZiiLHbUgTghhm4Pz3PWUpVE7gRHPhmfcSoKKR
+8DMMaYARPtHPXlOwV+0Ublwf6v/Zz+X7fc//8htPG28bZg2ShsCjJjBsN9WfXmq4KIIYM6REDRr
QvKl+8REg/kXGuEXQgE+Jz0qzicUF4noe1wQEckFcIUN+J9IE2iYbSl6gml4ebsI3fAy7QeaxIyw
MOMhwEWNSVBFLmID2jEWuKwE4OtKSEVGRAcjGjAm2C8kWgooVn3wpyDrr6z4C10LSQVHR/rERtP9
l8sRL5YYAFAfJTIqIhA0Hc2B3Dw20h/4pRJSALKExyARnuX6LGWttKysSaER2+hRWCqis30j/BO8
wGU+7EikmnmKqG9ExeCDfCkIrYDyaEbN5S/ijMYUbsa1ITVMM7ChXFgxOIYVJYGY8UYAIiAWOPBg
6AH1y1KRrgwEUpugYTTLncEyEFWthwU4EgnlYdFMpcBSHGuB+4WFdHFLru3SxGa6TmBSI+pXF6hh
eQKJZZCZUJyMkyeyQTokCtMFphJBHp4dJ0/igBBDLkcikxB1zA7hmUqDqeKXlAMNgAJWFIaLSGXD
Qr8mPQkYfSKVGarUBgBBF2mTyM2c/LokHpZbSUJhXCh4hiQHO1GPkxeCOTghFw40gxcIIh8HxGHA
zkEwpwC3gPI1iRdROmQ+YNjAJCWBCQz4hNxDGYVi8YtEYSB1+EgQyYBIIvxWKPxAoQB3gh3Qyy7A
TuUEAI8dhdLjAIoLuHEsV1kQB2iBOZbAHBNQYZEoGpapROWxQkturTDTpNHQYOJjRZbMG7geLYpW
xHZCZmC8licJzJwkzAnCnAhmlEh6VHREuE8oOTA0whckrCmx5Hwgs4nkFxEbHkPeBiQyYtuy+wHE
exkdLXl7/vTQ/3ra3P4vpg1LeJfNIC5WSA2JbUarARFXA3hEDUzjsGi1ZUFHpjXBJzQU2NZQgLOi
Uf0YCMZD3CgvBEfrIi4NGoVGkATL40czfudh0EgkHMHHushyD/D+ETvHEmNQ71ceDoNESZhIBc3P
YA0FL0MRDAXwksAxlSEN2K0IvEIYg9wDDAsGiCOWzFACU+d3HsCbWBzIg5GHtpfyiEuRGBJkh9hm
BA+jydDfUQioB3wXO/Sf5RRmOatPbIzf+ex/5OP+yOf4R3uEf7TH+W/a4/o37VH/0R6J2Z48mshM
2dV8omKCgVpRY1saPXY1lpBFq3GpBYf5BNKj1UIjAiOoyycxQUAV8i6f+fr4hfhHRURy/84ID6dH
MVUimfUTDpTIiKiYKJ/gGOK2YADFWRWoAJ16hfnEB9GDA4NiOJAz1iHXUgGoGxPEjpwwj5Zh6S9V
/Op2UQMOyOhP9PU3Vc94O66d+on+hPjUwD5LLqOwP6UKcZblUJg/YnwYhi7MCjsromdhM+D8IkgM
cZoRVMYqw8PywIM0RBH+OCeDc9LSORtzYfJ3faQtMIlBW0TgtZIigcMQQwmPoEXHRETRqcxgphdw
pmOiIkI5mBxT2xJJD+RCsoCl8EKcCnIQUP/0KFJ0UMS2cObkJyK/ggHOfSLpBL+YeIQPYNwiI5nr
5PlsEMRJXgnvRv3pu7IiK2hmUH8puoDCIfMFQfCISkKhGaxlP5i5JMXyXYH/jf34E/Fd8cCPRVA/
K2oJM+XPDIVeqkdgIfNfPi6Qw1/5pD/ycX/kk5n5HEv5SNTTBAVjkOgKayGUaYKWlsrYgA9MQYFy
QAfATyjyUjscoB3O3+2gsH/4zFxLbS+FS5j5VBQSxQEmD0VD8C4zIsiDkcfzMhdvWaZOC+gPUBcD
YxB/l4Wxlf/I41/Kk/sjT2ApT/KPPEHM72it0NK9OMC9hJn3YtXnZbDmIZ7xd3pEftfBcjBYc5j0
R9uiS/fD/pEnhuHGsPSfMhgf5L7KQC8ZYrhRehhxeNlXYPKCeY0ERhcHUpwkTg8ntRS15gEmW5qJ
5X9HPIUgebwMxPLHYeCPowjyRHBOAuckmKRHkiWxIxiXjGP8zpNbygPXk4QgORyJGb02xMijDGEF
lB5WEWZGdbHyDBoSRccivg44Jywt4YOx1yWCtogSRA4EHoC2kaixPJsywO54SI5MIbNDCEaHGcyY
ABF4lgQiwZCghKKBfrB8CR7gS6hAemxKKDkyG/lXNJtIZCgD2GJIoIG6eOB/qCL+B8zqnxpBkQRm
K4FlcmnMBSYkbgFox6oDujWW6F6CK1hwPV4TKYflsVrM8UOgEGuF3R9SJMCQPU6CQSPhlmADD0me
og1R2UE9CjsF8UeY/gEZz1AmAZpIgCYSaJNNB4ExMI1EhMyAL0MjkZau12XCDmTlU5GDhECNpetR
DEOsFoq5mYA5BitISkALIG044MaY0WS2Nr42fibORmKV5DaBNkEAJkjRoXR6JAKsiUHBMdG4MCYI
YAuNiAiJjYwmMdUTS8+wQAc9LDImgQPU8Ql1okeGJuD8cPr4YH9iWEREOPCVY6IJSGQDUdJMXRbj
E8iGnIAUuMexUaF/DxQCoEBi1vv30Yd/Ear4Y8koPEKWthTN+JsmFWZmBQd4hUX4BwcE0/29ooPD
/ej8y9nhEeF0LyYM4WRdDPob/HvxCYloAmwdlYAoVw5mjSgkVktZtmlMa0awNN/AgeD0MDqgzh+B
5tyb1ZAuqMUBuxYBLOfm5SN+tWjgCSCLUGqRoT4JweGBMiwYxKMWBGogy1TIWnIYHQkwiP+HymrL
voQMq/1/W76EwGKjgpft49eBD/OEZ5+zF9FTyDIPVh0zCv+yCzCy+oSGWHpSZEl3YlDApWYu9Oqh
sCwYjOJlsNwJ3B/bF/AoZOWKVU5h/M4jgm8gkyjCH3lk8M22ZGOQdih/a0cZWExDNOFv23j0wBmL
Lizj93YUDjAH2RF9Dy/TSkAgO0oO0Mr5b+pz/q0+q2+Cf/SNDxxzLR1z/3EtFSWP5UZ0InNO/7ZV
pKU+8DL78Oe9/lGf6e+y6vItuWH8S+6AKrinwNKxBOP3SqAgCnELlttg6WdhnAkO2DO8CCwAjLAE
cL+Wj01QWOZq4e9rRSHFX6uI8B/5v+lCypev58Ojl9oArgdGDLgn4gAfSkByS7jZEPCFRb8kk34X
lMoffFb8g1dSTD4v7ywCbaL00NIwGsHYKPF/OR5/77MMoI/zX/RZ9o8+y/4v9BmhVY5JqzxKHkLo
R8b2T/lG0JghGoP6u+wp/ONc8R/nSr/O5dEq4Fz517keGhnTZSytyrSx8mg1UIeGYrltGKBvsW3E
No4YBJ2BGRsc/u+Q3r8BhkREkfIuV2T6dmDScy9nhNLDA2OCsCzlTAS6LBTnRwzwCQ5l7pNago2/
EeNvpPhrCSomJpS5sIMLY7mMyM2ZOp1Mj4qKiIqmIL5eBKKygXonRIQyF61AJuiMH90fWTph+XBM
68ERHhEV5hNqBewJeY2fHz0yhujsE5XAt6S2VSR+ddIUuQ/NlNVJPhea5dKmF5pDFLKTYBn3xvmE
Bvv/YXSWNkmxVDTL6iyB4Cz0JD6ecYvkAYERx0CcfwJg1toZ6dei05/rZ0YAqi/nKwOlaASzAAAB
GK9f3Vy+STfwkTnROJQ4jSkCEEqetauLGdhmLW+gsYp4FKQEIIUiEVn4hiBeMgRMOAzxUsBUYEcB
8y0BYAMJRUD2vvxzDwwzGoBiLnSyllmwWCpoTxFZ7gBwyRSIJBpCt2GgpQWIpdUMPkBtRLhmsL9X
kE90EDBZ28g+0cCFi/nXqxcMBgZaiXjcaAi/zAzdJc9SkeVVQqYg/5eHRUSuXrplExGGOXGS8Ik/
A9csRxsoeX0UzFqMYjoMyFLuVwCQYEgTKloqg5gLTvoAiGtChxjMJQEECDIXo5BFKDUGcNGWlnux
zF0yv5xWtAKzjBf8KWKMIQhx0tHSf9THg/qEP5xfkaX2iX+0zw/qE5fagGBWG9SleqQ/6lFAPRKE
A46zC5qdecy6BqArZjn2jzwIZgYM0BhmXE0RmwUjwQBNaDODxmQrQhsFjTj6yPKGIlM6DMC9cChF
DAH6+7VnYMTx14TWMVjLzpxoeSwXky4tDBXZPcVc9NLDcmPlCTyQFhEYIywGRUOWNHB8ANDz45jB
eQAglxfN9IlolCLJmBmLIyBbQwBYRJbNFQmATqIAKwAMrtfFCULyBCFmHA9RxIjUKQMpRpwCZNFO
nigC2kVDNOaWD1EyFdkOQgb0sIFzdhKEZwe8Ykcz9NiJwKgCZ40DZiD5VA5Qjw3QQUGjTPA4FBPY
E4CsEGA8c0GPAOgBgFmRVATLk8VY9BDAfQjYJUBPAYBeHFIEs0gRWUwEU4cGeCiPLB4CFKAH6iLX
2AHwjjimSDDDDPAO+eNs4wBqGFkWxLZ5BIcjc0IC+OEREj6x/sExCsygrKIEc+NftIL8eOvZl3nN
r85WvMraN5FdONlY8/LAxYnmCy8bjk/lMcavFE/WlskrSkTRY2KjwsFckGBez9oQys+qzWpiorpu
svHo0uyMWQoB+/iHBYdLADUrwdzoJ6OhEu0TGmPIisMpyGiqyIPK8ooqyLa+X7laS7lLu7T+Vqa9
XPabIKRlkm9CDD2aixWlA/DVPyJsOU7HP9GSO5GSPlG779WR5Km8osnaWqqpk+u6DQ4Ay4b5hUXi
TCG8qioxEIBRiDs02JelWJAtgxrMLYP8L3PTx1tKJ1v3j1/KmKrMftWcTAJqgR7NtDhyk7UXX1Yx
XpYffZV3HGFdVvpE5sGlux1qnbhUg0X0D2JH8LJ+TCyNl12/tEWFpV6ISA+YK6pLDH1Z/Nd4E2im
FjS5ZmljGFJHhRXpVEB4uMy5pSyEScusYe4DY3IeOg3UGxkjCgUsG4c/N1X8fQ8Kmrk/ZXkLJEtH
YmAkpsNSdHx/bIVEMbcq6jLVNR6ry1zdxuCRvbXMADfwbOXxRGh5rzOySQODrJvC2KV2SaBdMiyP
ZluKHSF5FJgNxVpbRXZHGKLY4d80cMB4mBNcr/XH9VzMXQd4mAryaX/kcyP5MLKZQw/mAToeiQSS
0HpoXjQSCVneT4VEAP9U4noovl9KnIV2+IGiyoKR6JAuSgDSwQgiZg/jggVKEs8Hr8Tj8KxJTfx1
juwIYOUBxYYHSpIIlA1JGDIDx+ZYNNoJ+zGJ1TYFZQiLoFh7aTBtMJiwRGSbkyKQpQkw/PnnJrIy
xltaEYnKP/cq5cBUYf3Lg9WTZ6++ajmLdwiHMRDEDvBCVAyyNEQODg+IjaYzsdBSzJvlvzI3Cv59
cWUpAv57jYW4zmH9n44dJ8BLwWpL29yBZwWKwulRrLVxAAnIpkznkYu5J9iLBVmYq+w8LK/Sa3kr
L+LuEhHP7U+fE3HTWJoDgVTU4GgvMOeWVnYQsFEOBouM4oVXL0vr8v4ZZhwHYkkqC85goKXII5AA
ZMuPEAM514NxzM2yiMSxRpbnj51OBBiJY7OkloSlIjEXPKhPIv/aj4FIK6ucDauHpWCXd+MpMlEC
I9IEzAaWpLEBSWNfmhlUxp95iLT+9gGQ3Y6cwExxwXo4Ku7vvgph2Vf5VYb0EwPUNtsSfPzt/YNR
ZyHVZb+dNbpMsfnHGPFtXh4EQwX3zas8lRV/DQYCeDl+F/9dCyEKiGM9PYbGGuMlQPrHJv0s9FVg
inhIhpgy1D/3GbE4gIaR+Ypf2oSFPMGC7CDCIXOCGW+GmKOgiM5lxpuVwTkeKQPe95+7hEwAaGLB
TRLqd8SPzFzZ/x1lZGPCUCqMzE8KtPSwAQrHjJguz2HCH3MYYnlkKE4AYbkgHcB5lvdFxRnieJge
L21ZV2B5/9iHycYEInoYPhQReU4Ag12KYgKdgeFHk8BIumAwS5FJAkYRlw2bgTzWOZoZLdUG0oMH
+mMZhDAfkwGAwxAnhHXBXWLgMcKgzIS1xwRnwNDBiUDaQKfqEkQhGgmFGHyMFVmMsZJChnXZQV85
KcwFOF0OcMwF6ONAobDsHACIcDJWspMBlEKACBdDiB2mEAH8dmEnMfAAZLiwoxiKAJwgIAWJqkHI
6jwAL8g1MDuyog70FjvQW5xAb3GJQ2bg2IBCxluQge4ijyXRAMhCAAgNwHs9siQZiU4CMAStIcCs
XUqI3iMgO5xmAaiRgv4OaKQBoJGBaMizDWySbFR2cC0bci2A/wjgBR4wlbnzIg7wQxak0kv8kGTo
4uQgJHrJakeeoEiGlndYYFyIbAwqhQToUSCxIoWAt2QMCk9WhFzIgN9k/NIOCCUyFfTdhIyGzYmg
P8SZJBoOu7SPUhonT1Re3r8M6CEg9MDKOBRkiOMHY+QIaFIBtNiC8SP+ohV5lsMQR8MqMlPVpVQN
+5/Ty/6f0Ith6JFVsXxkmGwIUhcykDGy2tK5GpZF94ckRRw/M/KgSPj50x4ny9AlqQOQqkHSZfJW
k82EDUYJsqHZTEgolCSJSNIls4P7aZH1KDSsNjsGMiLB7DQO0HcuDkiPQ5tDnqoDUblJkByyu4ID
zYxFuXACGQFgwIgD9Y+6uv9JXTSyswR2wI0mITtoWPOLAEB1HmwGeMk6X4GTx+tBhviVuN/nq8C5
/tK5AY7GjE5LEpaej0H4xtqU2SbURgC2koRoyDZcG3cbexvyHNG/CSTwAs8/NNiPqRfVtkRHhP/L
dSbmyjJrowVziZgFmP+5y5gNMa7I7reAYKB1Afyjh/tzM02lP/A+fSOAQl2OLyxFB5DoQqzvP/fC
sq5hWk97JOKwZGiBWuZ/WXDkZcOhiX1FE3uPTu1NB5Z+aWH719ZnlV9QE0GhGftfMJJfFlyYKmic
yEl7ebri5aFzk2m7J0oaf+0RYW13hiHc0oo4mlGFZcIEdNsAihk0Qfv/qowexiChEaSItYyOnsTz
MMmNjIqIARAUsJGJVLmYmT5+zEoIRsBHhCxZCSICKcgsJAHGa+kIolht2LDOy9J8A1mNGd0GNiwS
oHc6BQlzIO3+sakQ+18BFuaSIIJakJA0ToNnKZr+C3gAjPGPQDXLdqGgIyvvEtGQCKQBGS0/Qbf8
mJkuaun5SmZkA2I97sDcCMp66hFZXNfFYpjRCSbk/fUIBAGHQF0dAgn4pWRIi8QGaZEpkBYbO6RF
4YC02DkhLQ4uSI+TipKnckMmnChYixP4sFy8kBaVD9LiFoAMuflBKghp8QhDhjxCIBUFqQhIxSAt
XnFIi08C0uKXhLQEpCAtQWlIS0gWMhSSAak8SOVAqghSBZAqQVrCKpChsDJIVUFKA6k6SNVYviKy
p5kAxg5iWwqpQyQwXfxCIIg5btDSlIBIzI2ZS4+jEsHMioRIyDO5MeAsODwYeeb2ERYZK396gAQA
D7HAPYkMRKZduMQ6SyRZRfqPxazHx0AF1sEqEquqhNIfD3Ip/PkEl+IqUlxEsL/E8qNmCssXKCLX
LjWn9OfzZ79qqPzZjgqQ8KWMX6Eh5Mmdv9diHS/n/VnOOgbf4L7I8d+fhFsi+TdBv2otPUH3n1Rg
PWz3ryqwaPr9hN5/qMPsFIumJSYxlYrCf7jNfwiTKfzJBJV/f8K6I7NxJZXo4O10r3+d97ezpZv+
zb9W+NtV/6IJcNHfYnYSSsj25D8u+/OqfzmcyFW/CPpH7p+dYrL2DwJ+74hWQDJAKdEPSO2S6MMQ
27LiNGDt4EEhW3jg3ypTDB/ki2JpVAOWPkUzdagYC6ujmGFlFGvZb1mrkrjUEMWmxlwcVCMhNaLJ
MRExPqHRrP1GfzxZsBTQYAF0QkBAMIcfYshUkU25y/GN/zcfN/+fz/+XfVi//7C8a+i/5w0w/8X7
XzQ01DX+eP+LJvL7D1ra6v/z+w//Jz7/F7z/BWUMM/75/hfm61/+9gKYX+9/oXFCAFbBGBQS9f8X
73/Bc2/NlpKu4NFK1vRlvf2F+YaXP17/8vvtL9K/3/6CWnr9C4ziAqVUSQ3uNVKaWo5/f//LD00r
b3zjizZQj0iRkmsRS3ewbcAruQ71Xq6iDAjUUgPLqwEghHgjoeDDmR2np87793quLRrFuzs6br93
lfGJcXmVZ06kW8aCnERwkLY6scoYuWUkmEN//29yl8IGn+jnESKfgCfXGEOYtv5iAYwVzwCNKwaC
NxArGBB0l1itvQ+GH/dv92xZLxW7kR4ZubskOr9ppc2eCXyT9c15n8jTqXtzdj94/nlszUS6RHX2
VWxWlebl02dcBaxX4K9rQsVv3hTFvPysrKnQkWEgt7BJjKsT4oagWX4CvmL3+hpDNvjokbsCGCH9
Sw5ru1+vsDltUzpBaNZuJUzo3OhqFQqPcVcadQtXczcOXNl055atvaEGOqzl4oU2AQgC/7HVQgJQ
I02ToVpN4svSZmznhCDMtSB7nm2fww/F4cR0zfOHFMY7Lilpjnp16ryCHnKvARNQvZjLmEtCdw+/
vSQD0wZp75YSMoWKIUgOwuzLcuqfVccxIAK0nYKVGFSA3AKatK8tdL+uv+8RKFP6lHAbPnv2Yspa
fqcGsbQD4yYcN7OflRabQrutgERZIQSZQny7TaEtMW1HSFliWUEYCFYvprChXtvkvZLJq37oEfaB
QjzCCaGJFZoMoSxhExKmvw3c2QmWUYcYUDBWZl9WmxDEYXtqdFDl2s0MXu6zw9c32TjcKLQs1t6X
haWxQRLwpDZjTc06qBHp/T4hijokVhiEQfcHM3ZbaV+3Y3HlxjpYwjmrEcW3D5Lb43iWl9rdc/ZA
0wlXWZ7x2SxnKPbzabL+tnWHZXP3TLB7iA10slGoA8bcTuigNcZMObB1I58EIJwqZEqi/koxf0H9
dwXIpvAkuF2bG4UNAkz3OcLJYbXd2IoHQv7zVtMkOIM51hyRX1MxCWUpuBlLajvvQfXnBr811F6n
jSo9qrjN+sLTUe32Gv6JoY35Si/0ZF7OpZSYoE+d9d24997pjiopPc7dH/3jAwVNghTRECGfUaHN
w4AkhIyzrk1CQmuIUjlAoqvVqaZwNQrwGxIy7eeumPQ5QoFmhYyZg0bhsNvuvXa3eZA2ZlLbebcx
cujmvbaQRR+sz3ewH5Zel7u7PGSrR0u8sGWsqNPrS7ItujoPnoVeLi1N6kqa5dCrALWLFStgFRK3
sZzcPsiKUoGV27OuGGZQJDD7IE6KhJU3pL0PZeWtDdhjrM0w7e+HgvAVjMbrpoNiDDdj5yxY329Q
2e4PIsChG31Su40x4EaBhSi8RwZRcOXeI/ImigzqjQF7AhG3r7+Q2s8jx8jfs07nnIw9G4TIyPtJ
Q9UnJ7L1T9Y3rVxzp7nHfaDD30Pu+TeHzSjuPLEXcuU1EozqZAkIsKgNlwUkydTKW2YfQpufVRAm
667YvizymspGbYbTnsrcrcFGBlFCgRX39Q81DxfOunpudfn4dq3GYFLXdTBolZ8ndSYJd8Va+I/0
c9Wa3NXuD2Kb3W2OZA5ym09q47ZT+PobMRra7ib9nDcGQu1hNiEFe5gCmwQRg8yJR2QrAPF2OcnJ
UkGAO8mSDIRNaCuqAHQXs4+By+q/C8s4GR+0AlQtUCSrUVbBPFl3UU6KktVOxiamVi0UM0J/0OCa
I9Kbd18cOBYUN482erpmdHLwYn9ccv5ui2IKnL9n4FRmBaBKLl2I2zhggCakLce4U6EdNECDKcTK
h7JHZCtdw4jJFEJNIwWmECq0MY1Se/qJOWDo0iWlGAiD4GoiBZLKkqyGsq1RplawVA4GkJRtTZHK
gWW0D1pVM/L2ZVvzVGIU8irdDtwz3sv5VttRPEjwy/5gQNNPYPTHHY4ZpW6MHdTJr3708um+DPan
FmWtbXHJBUEri7/Mcx8QjEup2sS1MjnVJOj+DXuYmeQzuirddILyGXcq3bRBsi8laKDSDSUIemCL
cpOpaWQOezHKjcsywnnKeczXb9yVHpVht6OyinZ+IflaVttWY41qvWuR2/M83BeOQIrIVLCqTpas
RoNvhHQ342xrSMbJ1Or4Eaq5Ql62NawkCxIbCRtTR5rZ+8uoAzHbZ14cIrrqBd9rNht4JWM0aM51
PB3p18kD361O7zBtHD3necTvoTx3INfKAsfUA8W6W2VvBN28sVburFRQFT9VaEXQfk6NoPz0Yskj
miBxkzyiBRIh2eVEMqcnyD6UEGRObcvX63Y66JQbvPVi24iE9saoyOKcCcOUSG38NvfXzp9XPQs7
P4QnKMgS3uxOl+SBDgKpYA0ELHUXc/AgXL1hnTk/D8zjsc6cLwtlLrOy8gU16BD1nk2aoZAFZqA4
xUauLtkGc9//iFPyyWQbtIVh8nDEsGjVxv3eccJfUm5sUY+UbZsC5FeV3djPfbQtxYx9G1VkbZFZ
ryMalxL00FHK6lKa/4GcFTlSVlVEKf/06rRx5giBc7aHklUWKUFsw8W0ShcuGTlHFSK3kok3VlLV
grFVScpcQkhJCkhJMF9Wpcc6doWmCkAp+qCqglTqQfgmLw+XxfkbySa04mtYE7ms5LTuGg3tNPIe
SoVXlaiHn4CQhVh6lfuCkEX9zgKR12IHN5aRKg/ZFeu1hq5iLx9l7zMfFDlbv4P96jW6a0yHcrIq
fn2yZrJj93O7yphuXBRDZCalFBzJ2MgO9CgUdctveE5feUhkxsxauFcuyvyen0ygTAT4c0zLplrc
tYgypsvYWuSYWcMlchZp+zBWBe2h+Zic9eNO8Fk8Fw86xZGqCD13M6v2MD5e+TzloDbogJA5N08w
Dxb0SaHKSk0me2NH6EMuHqkwjzg/zTpUU8l9l9enX59s8BjJM1E+/fDSnZOnkizNN8zr2I/c9Phw
aqB6S9Luszzz2ulGaas7e14/37idY3TVfY4PiuvPOvpOfY68tEh9s+qoI3ur3NYALXZ5eKVo1OkC
11IbPRFCHnuzqd1+1OSLPOTQuDdS816HyFigQll0ct7zDVHdcutTBlcWdcumiDSklA4MrizslbU0
AP0ctIgy3+MnY5bdmF2abaFpZi3UxSWDs+eStpZyEews4uvyNh2zqzQOyT5rTq3EqtqkaNAi0Slb
TTJlb8KO5jeZ3V2z3G3hjVSJ9LE0+iaPtcXegXZruyVCGusPeOrM608ed/lcNnd/69jLltGQDQNr
f2RcOj4bkWlZdZmbt9daobTgTfr9qozTgapcr2OupsbZ5R/5vCBu/dErzbMoNOnBwvxq57mOayG3
bjq7uj25OjC+w2hTufidxdiomYfvO8LmbryuurRuKLP902MHji+ntw58d3jNo3C9ZuNNWvUu2/s/
oZFsuVa595mfvRp3Ht2/y9GhM97p1EDeydntzhv8lBbF7oc+L4y0adBz3ra2tUrR+Cn1msf65NIj
cb246OSclUfRejemS9kC4aqcSI3StV03bnUWmaycTkl7HjvCTZbyzwiuEqyqCeoOOqdXk1aTkVIl
WFklKK0nHQz+ZBCZCgN/OCcpq7tWKXBpSnYY5xyK3qWp+MF2DNekGGltm6XI1ywbtcH4eLHZgWIz
UsppLi5tBj9gqBlFIkXarSB3+1CufvaAzYyfMmUy5XEmpaFcTL4qxQu/2lb3gajA+a1jsx8VX7Tv
E3UfeOMz2P4qbiqjeGON2KpcW8vhBbUXn253/jUdtmLO4H3a7Ii/v7nC+67vx6a23fIjPdPb9BPi
KPumlpWhXf50qOLVs68Fx+Z3fhSarOEuC8ls3MnR9cKZwyHnoK3VvJ1IkN8LmfzGzJRFh+7pm8UO
k3PFca3HBr6r+QaLTM0tWH6W1twUYC//InTO/c2jksB7CxWXo+UWD4ve377a/MON9aVmBuw/oQsF
uWEWfJvGZ98ef3mhYfhVIG/FqxHXtDeGZOUPfvq9J3s2NAWi9doAu4+hdTWfl7KpJD/2Z1NJ8bWk
ZAPe90j5+NuiMzoLXbnrb0SPcitYR7mkBWSUcO0ZyNGbttCytD9w7YZ/RkIV4H6VHh9X2kBpekCg
Zlq1WXb1gSzBzv1dUWNFMFtOucxVY37Zs9aZsoDdW6UM+MWMm4rNeuWy0VYgwZ1DPQ9BrxR6kCK9
feB+RgZgf62o0HS3aPzATOZ6dhERgdSuN97Xd2c2XrwrlkFJFHtqV3UpWCbhsZFIvFHJC5enl7Ox
tQ03Z2c7i+Jmzl79NHuxctfnD7nJ339CN7cnatRJ5Dl9SMRPrbZdV0N9+xPa/7opa90JmV3bZp4U
TT3wef+teXFLgphiUvu3ba+Ppg9p76o69BM6Wp6/6/iaptuv5p4uVjQM/IQ2vRB1Ex2h7urTnO/b
dmLjj2/xBm/erDb55DUjxuF2JfWU3tnagdeeXlXFD/sC05pqOTS7FwRG0P0XGg53Jqw6OaBKlhy/
tXXVmeQ+f/s02Q7/tTt841y5yb54Sp3e25TRLXphFqY5N3y26J+2NDx+To9mwSd98l60W9qzVGIV
mWtA288n61WdoN3DgPUqGjH3d5vN6zTn9OwJ29N4IrHhdvbptJeOeWnjIVp6cOmBAlzO+P42Lil6
l5OcMZeSzI3jH7CqFOkurrGmGeyNu3KR2gwh47u4SO0Doi1qeHmjkU3pXolVYq8WSFxbS9KaNwsK
bHucuUIpNE8YODSbyWcu0i5OFJ7a3rxKI0N/7XS4fdwPzVP91zc7eKGMHCd81BS+6CcpfPre96Kq
5OHUwNj3iL9efH1p2jHy8bFOguXk6mOcDppiRn1l38gTslMJLwLEr+4qfaH0Yezz7M68ROlXRhSs
iED8vFHWwuhg2JTmPPvWQ+ZvYhs+1d4rDVR6ObsrU7Zp8ptame+ulwZPrqYtFMzP7nkjvGlscfPh
0YkX0zPvawc+i8vciuwqyGxov9rw3qAsTvL5l1Ndl1otdc7PG9qemo0ecXz/4XLv1KZDsbsybCu+
bB/hDQnk/TAw5dQbvL8kdG2I97anoiIXboxSb17fovfWkt450Swop6dqSeucPi9yofKaHs3S8Jj9
McN96/TCWEc16272aQlTTms05CoIuPgZ2Z/W3y5u03qKfiU0EKvDL1P9ub7qdnZeb+mlwMxs/TC3
UmF7kRnNPXQtPSGrXmOzA0n0zpSdydSxIp45OQ/I7PgHO5sD/NQXXcVjdw2SI7WTS+0lcFnaKaUU
Kdw53VO5AiUbuw5eUlxV17xyyyqNdIT9967tcpyO+eH4/FmL2C30TObqK7v09a7ur1mtsMgx+zyY
fv3bar2pnJnM5jnZxaKsT18Sn3ZuClZz6Ft97kfBnEFu+/4POwU/Pj2WoBQf+Wl2557Eqk+ZZoHW
O2bL54omFvaLuqfL1lbd0+o6s/ZC0cmG3NM1OnOZd+Z37J0JFhc+5FzitjrwW4f1YqeNjfxESwT7
RneZoZHPSaKvH94weG+5eqj3Mbp4eHK2Xnn8+VUho6q+kYnZqr4uS5yZg4OUPLuZg3v5JtHjnyJS
uhIdTOZmtnpxn7y4pbgp3F6kQPrS7NYn6XXA1K7KcF97OcM2PVvF40Lpg7IVIg+Krumd0XurT9M7
o7lPRQWwPrhwmI4mE0++CTrvap+zZ4hdzdzFT6oyvPR0XW9UVN7h0aQALe3svNsVgp29FrlaWVxS
sl88DiQB81oUuaEJzIzx41nNqgbJjmBamNkeEDJ+e3vqm0v87OOda9Vbtq354Xidu+ZRybuznBdG
bHTOmK9oI+HOaaZUGz/A3W+V49JJlol1XiiLn35+psxleihg3exH8dyh9gJ8Srqawmf1Y+0dD8/M
FtyNGfmwc9MtzdURUhxJgTdn36yc2Ym3br0QPP2hJfGLnOhC2PyPzEXl11s2DPFLf2YLPnGvaOHN
vNeD1VsmzTsXR1+4DnTeTHV6uvtTbe6nPqNctaS+pPOb29SNE9YWlN//KL2TFrQw9LKM65ZTqQ8w
LA/8LzQmiEbXXJc69kN+U8mAwemhu+VBSas/q7hu0i11UJNqVVlcPVEukudxVCDp+rPtFx3qi7Sf
9535+D0k/seV3kdbPyVwjj/r3C9fd2i9+0ODhQNROx7taFK7M+FvmbtfSv5ENhp8V/WdbT5jWZSV
ofwg01JSRJDw5ujDAJEVpdtELy6WrijTyW/eT3ulc8z89sT5kord5JE7ISvOlz5olYu8mXc7VKdE
va4orYauZSuY18Pmers3IFcz28yu17yz19iuWcqDV0q2jVvKf0NKgYRUgcxZkge8FYxSaqaEh70U
ndsq+TRFAiTndJJPC6a5VrvKxNxbEOVplZd16BpYD6w1h6mY5dH9RhxSKQmWcdoLVSVHk4RD1I60
XbRPMLxaFlc8k3hV9EqCYRq5aSZhV8b2168CnyS6H+9OHbt3fnyxY3ZoXKO+yWT9T+jYpwj7rq05
weXRH85eVnGv+LH90zcj9/GF1eOnW7xWRJxuPXFOUzrW+lhLVfXC17GncmfnfQRdWhvenZupiOF2
cgi8HvciPK5rB88VN51+RZmh7CPaDQmPHY5tShTaankrseD5x4bmWyLzq800Lx1waby74uOsV+kP
9fNSfe3672+Fn+lZlzQw89i22ss9aaxvir1iILhl9QevgU+P1z/ndb9wymvg3berfm++BYo7qP6E
xHu/FTp3JD3vWyFPfdz6MfC9608Im1ZyP+nDp/A51OjjpA9f5haG1L6qKs9NLyhNC0/c8JrdOhHz
pvLC2E+o6mto+V7HTLxiO2270YqX8S6Fh7rMLdunEn64tdAORcfM3PGjf+PbGd6s3bdC8vBQpzx/
zOUk+b3Zqg7VL7Q0avU/5rxsLs1vlTefGR+/YOnpRj90+mXdN50Lm+1Udtln3SxLu3Yr2E+jRNMi
OiBKNbTX7tyB7LyeEq1sM6sUXikZTCf4FpeQ7+LIKZJQ+LDB2iOvGVXVHrS3yxFtNePhWgompXmx
eRH4Sz4NRjtPsNpF2Ln3gFaOypMTAt0ta1MPbdYNVb1wKNTvtuz1FWUfL0rFWZBITg8PzhucHI9d
r+VZkWc7dLNx9sO7B1cOsxvu30V70rv2yudLF3bqslucH/9yKdxvT67dNxHbz7XyJ1JyO3K731/3
TJz3m31/MDHjtrv0j4jvq13mIm5X+EsLjvyEHF5Oq3TwNfYdmXwc9VCmuO7MDqPoxx9jp8Q7qjoG
dZJcYs42WJhxr9+88/DRbSYh1y0/ld/6EUL3POm8Wqzv0mSS3llHzwe1098iLG9+rv5hevfV1Jny
kzWt0kZa5InhT7ZxatPvasfn7iRNe420G4Vn/yipOuplY5dnNJv4uFXhlvVPqC4psKz8k8r25599
f/R4qbk7jMvMnja69DWT51FjvGfEyWcvTOy7jbg+JEl9W5AWVBgFFPf+2Pgptfad4/mfUOCZF3O7
Hst/7hm673Z9eteOT0rKaS88hr7s0vjEkTVSFNra194xpH9zRCt8/a6d5YZF0blhDe+MVr0Ivib9
E6rlH5gsqett7rW/kDDU+VQqkPJpZifHyoQv+Zt6ruuFZh+9q3c6e9C5OdD/SoOw4Prs9LRRNkdd
uu6GkbwRR82AKLp1UVeRVMDt8e5crVyUf2e2k5Qd0f8qXsofc5WYyCvlj1I41PYcW5nNpSQRdDCl
mKaunaqdqpmqqkKpvCN1W+qOVNtDlbtst1Sa6q1e78m4pNTc/35j1xD/MVq8ZblHY++8/j77nUbx
jnUnA74qFN5Wsd0Sqj950bLAYzbmvs/J+w+2qgUKfWoVlvYK3G1/6bv+ZOvIncH8Cw/6qm91v+ia
9KN/N9qclr6zrJEeMv1sqv1qi/jG1HKFxnuZDhxn3DefX7FYLrzWq6HmSmsgh4OMwxdR3unvt71y
x9eofWmdnt5/W5M69K51emFG73D3T6jnJzSvF/hiavVUvSH1+5sfPjlDP4YWD4dHdM2oPP3u9SUx
rX6xyPXQdO9h9q0/cnbc/gldPF9+/935luGfUENnT3fehUcZtvU7Swv8d6z6lvC8tTN6tLonNPXi
l0h/9+mS9yMdsceSjOJfnc/4zm57bJrW0Cev0zCv/8b5RM6FQMMc0Vz10vQBNjmbLoFe03qL9dml
GooNehpdRV35nNUs9isUacroacq0OflbheUMU7/Jpn+wham35jhJ0mZ5jGonSV5OmuagVop1crXr
1gDr/EKhm8XmhTcL+HADAdkBXAHZ3mF8IR4Z8fXPO/UrpLe8qsrg1tmTFsD7eON+87jDMXIhZDa5
05Wbj27aob+l80sC58WRRpqOe8nKhpFa+ZErmi2HZVS/hAgvFgemaaW2HJ9Y3ZX0zWEm/uRPSCTz
JyQ9Urug3vPui2zeT0jGQX5kYtViytPpulscl/sbpEf6wn706nn8hOSiL47UXym0L+N73NpwuGdn
Ye/TgPXnHrupFwXT9xvmysUJ+T4bn3AMa3wwQXJ++RPCDe/TUk3o7I7qX+umUZpWd6A0bfyaXYqW
who5s0LrbLl11d3XyzR6zrpyRZ2x3ib7Ja26Mxd96szI/sB19fE63ZfEf0KFXW9LNf1yZc/xHPAL
zUcl5nwTlv2ASjxoKsuQrFzXVu2oEJwcVN1pF0ThVtTS7rajrFdV6dLMRbs0WDUI1Fe2PVFpaiDU
P0fEWHPgL7rcmkFisYWlUvbW/JSDr9PuSPstlGYXORbLCb1NP3rraSC1yCZg9cahLU1HtzXsdRje
9WIh9/Wld4vv/S9nrH6UlBX9xajm0tGIetmIhs0luzAaEa4b18bZrH4d/KEXr7loH6ZMyLt9VOeb
1HpVuca8/Zs9712LPDlioeWW45B7eL1kZw+XU35nLre/7gYgCO0Nu3IPOcslql068JTwiRjZreff
mavTe2kF3TVUeeMtoE6ficx4U/2tM+z2tQlL1l2w9ZbrAjxos8vXvdHmxEkylqyQMHZSyNtu6Pau
KEBMJfJEKS1NJzr3oxye6me3t8vYjS4XUGSdXLmc1PiD5CS9xhck9dnBhTVOWcJyTtkHs22Mt1SD
lC5nJ6xIseto2tkWWgNk4n1SLvuzr9y8F3cspNz5YXd57yP1LS/lpY2e6fFzhZtESdbpqq/PpuWM
22ab69oVqZpdQIfua68Xhi/YFZbInsN1hQqzvrm3w7pybPmQXHsdpLlmN8rRLF1dUSNHu+3tZELM
s89CM2od6R/2qxewpZVI55brDXmEpOd+5L0RF81TKLoYUTM6qLbXecTj0VhNqezVtWZdeRPyzdY9
37wZjd12d8BQm90qKqbL4VLyior9wPgraskgYqBodVNroKP2mFFKWL6nTn71ZYmCfYwJJ6HsHD8n
NF3inaaTeKTQtC79kdGY9jtK0VdyE2XV7qa+prXGQaBDotdCyVGy9e6y5xTr3bn9Qc/ybwyXwBds
fUPtGbq23sMl/Wj/c76hcJ0uWxasSzkA5d8aZlin5eQOU5CeVd+yGkQNYmbBd/+gJM/htupuuz23
CvmKRgbnd20OMBxydM9TyIx5+kxEscRvwss8eq9zN1fdFmsjY+t0phhzCwUEZ3oH153YoWW3A22f
2dTj9+4LruzJ9ctzWk/PvfsBDV6eY38fsPNpWyhl1d76VS2p3u5ZJfK+ETNYXVpunS5Wl0nqqGyd
rlxbWAryLcyNs/XWvdFebwyfC81C90+tiOn+UF9VYvYqtOJHAf9R/ulPozKQfXoOhLLzdkLZGGsj
ncgVlLYj2fn/5e3mJ6tuR7YLzirs56+rMfEz3nyrvF5X2Dj43IiwWFvLd7HbXwyTd1CyW31avTdf
948Yjhjmr4sYWfWFdkR7z71Qp5Bm+ZZda3tbyizizFQ6buzTT+NxyxxdOLzr5gVAcqrvMKUu1A5Q
zI3QPVzC7d2GGdaVYPJWmNsXgmQZ6rAuSsgXOgnLqR+0Iwp5O/nJcKNyFTXXQwrBOYVtR+yyp0nD
XZCaT32csLFLWI4wQsfbfW1n9g2soiS7rwHZqAvC8j4XsGEHys7Bb3FdDymMm3UQ2pt2ADcy6fd4
kN/kwqngktvRa7kdrlmWAsblDKMhQBAEp9RB4PbQMAOV4ycT/Jf3rUIGCW1nsGMm4Jm5U93NsONn
pgQbB4Nn/hJCiNpXpJhGQlkU8hR2QQo7/Kd1saH+DB5h/8xQ0igl99ww77mRVWsasaG6a/vDYHck
hyMUe4GWbDLMwNeRfc4JlHBCUAk3fEECB7hQAkGsWzNC7Q8IQJBkjaZF4SYvm9d6O/Wn3FP89hzj
51vUKnaKKsndEfb2AAqQELxXo0YG5mFkT+MMU72xoUSl42t7eCRKj8pXFwxDYQW5G5u+6teeXVea
kOoW1BdEGg4jQGeOyEBL/x/KQDvW1EEcoSaAQ22AV9PGFAZ0QUIYjAPuxvBf+yAYKsHd4IcgtFOR
GUPDmHhogzz9YJN5t9N26517rAbV5FK3vov18qhY+UmQph3AP3+E6rcGGuTE3oel7XDCFIbpSA3t
i9+4yeujoysNb/4QzILv3/ukqfVJ/lDuilXyPXpdYm3etH39vBeEOaEvv/58IQojjOytznfznII7
JxQK6UKo0DWRo4BbUAlBmBsiL0DQsLHcjWFsGxDi/pCUnYXfOC+diOu92NR6XRM6e/ZYSfY9LXAT
o+/ITeyC91yHoOAabSvYGNzNTn0Y0v5iWGmsxMh+u5sNe27YTp1yBFmS175V+Sj10IYhxV4PC+Ww
3FBZzwzu1LTK2cF5lDE6CMI2CuMEyKFrtrrz3YAWhCGoGBLma/MNNeaBIJ2n9y9tHBaIH+Fz96jK
FZs83hOWJA+98q/OySux3fMUo8tNqYNwxpD9nrtAuH0ZedrXBCDsoF1wDnQTyhW7BkHkKr9hhvjB
hyhjgSN8w6EC3rSKtxjmToEhS7s7nW23M5y1v6vsZ+tTeqOpKR9b/670yTgw1t6gQj9cFwa1uVPO
NfnUGwvs4GuD5yBICBLWbj/L/3KTfb5SFbK4ukajhDvQy/PGMfIJ10wLuyhJ/PPOD73qTbOa+vb3
Y/QvlZ45c21k5fETSTk/oWev8l6twOLlHza5f7DShnRtfQD5XJFQruAGCKJo1FhxaRjLdNQDrl3S
NTyAOk6knCs8wtfRCIZIG4I8QZ2//+c2xvVfQMNhB1TFbp6DjkCoIIjbh5JSBwPh4jWGSv7nzTv/
t39Y+79YvxP137P767/a/6UBTlb8sf8Lef+P5godnf/Z//V/4vN/wf4vKAvZx/W3/V/M7Vj/YcsW
Hofs/1JF9n/BaAzzD/27lEsDR5Vc4+jDjZfSJPBuTeaJMsmu+7cbwLA4DLIBTIoL5MMY5h6wP27F
tQZL1ZDEcfP8Y//Xghu0iiMNbyvseKv22Lu2fEr0pa5jwk81vPDarIvZ81PP+E816bk0XmPXi5wu
yXlcHe0lsdSyvp6Q+b3JjVsyHpbFdd1cY/tVbTY6Ve9O+5quL2f5fkDHWbWMC/MrjTHrUI5bNhxB
kfJSMJWV1lYyNsY25jn6QjqX6PGujncq49wVwmxTR8yLFTFUlSyremOqSraG+QtOpUpXy8krvjFn
b3c0mJ0irYxMP5cbPnGbMXE842lVVeX6/QEVHlrTh2JWfD/KOyHwaUuNXpyl2NqNirtuDeUz7r6d
Z5fr8GGHQpoObdUVIdlIeAedsgg2q67EyR1spOco9As8VBrIrjwDW2y4bO5GqpKsnD7OC/9F+svf
mAFJnfyG6fzrBoRZx+rH6IC6yr3PQh9el0oqr8x70iW055rTnstVcsVfGF1lmSoePRqvFLo3dt1s
ahnUoI6GXfgaMQLBzXEFJc6HNlfpF3dc8Kwr6NFu+1+ScjJUP3ZSxYYB1Zn0/HUq53ojefDh6bUh
8e8ndvKosD8Wq7hod1npYo2j/qmNR3Xkr858CZKSbg/KJ6pk99+8aOdGOe9u9iSkeCFO/pm0iSQ1
O+bAQTUelEIXj5ljDhcsUOTDRSh6w+DZw5Z9usczIGjTLO7S6frayYfpXub3jVbKS9t+XOR8s6KV
Y8B646yekObpmyuFP9VO3qTThbRSMhx1p5PTZYV5ih/LX30qscVmtblMRu26l45l2WSFG/sM/LB8
VW8XSkck1Lt4gnpknKzYwnjpD5UlThpZJeYn8ibCm9qxB7MEnW4YrVkH8ZocPXjVKg/iOw4tCxV0
x+B0ynNLoU32g/gr3k/33Jb492yC8LZux2xq8Xwu/L09xyjv0woONBQvFYmqlFkK9ZYfQ63Uufb6
5aNaj65EkX4I1a6cY5UiYwWReTVk9rZLcSGn9E6zfKVmlWaFepVsrvFGExqP/0GpJhvrppvnxdw8
+P9C9Vtsee7UGHhWYnNT0etknhsPK1uGhYe9Rn9CDa6eeXcm9FS7jj2TFt2wU7BO49GFDzEfI0c9
hOp7Ldbz6wv8hMwfrJpbtXGs5eJb6o3RgT33DhWcSlESb7cenI07lj7rfVF8sm9k5dawY5MPLrRk
3JwNm7x3tbZK0eXD+Ch687Co8Knh+5dwjkK6Zje1w9y5sQeqNltVZ+cHdUhodFZpWvNk8Sht9jhU
ILkhMVvqrrIqIeYvGatE0kmG2/ETrgIX6yPCfuBNqq3efS5f61qRdLP8Vfp9+t3Te158nXxm+5es
MXTemKxg337H/MvZzU8ISv8LkrmJV1ma74v99NP2lnsuAvO77GNfBJjKaZ2x7jYqmcUbLNcDkJI8
sF6MKBlpDUGbc043Qex7zpLN9rZrjFUO0Kh1Y43xqIGxKzY3rpjou1mcCGeXszCMHZLNFhvRs4xr
bT+FFrE7h6YFDdfICWU32KB9C8vY9C8Ghwa/6IjLuFXgPGMh+ERaJVBn4O657w8/7NxmG/PS4lgB
W+L20tLDT7iODrp45UQezMzfVfHj8HZpcWH7jKO5NlEhsZcMLhbODAYfi3p772FY+FkPg9oT+vz8
NfNxuhPVM7TMAwtiWwv2XR51/Nj8rvWebKa8Z8zRRp9n0t1aW3Uj2g10X63fZBF4IqHxSfCLDA+/
1dITtJuv2k/tMnqSWdV1azQJt2+jmPjugZ65V5t6x+9emdMb0QndiaO7h0c1SPbt9j8dkpqLtpgs
8yiciZ6RHh9RFnr1mHvzjXCP1Cl9evGhTydPSeIJeiv0wtpz9LQsFIX5b16LSh390nJFQAanx1OA
HXcydjL3d/2w8QOva6TpWEE7tAFam6+EHmfP0fKfGB/f5LnNU+/W0Uaew4vHr83BH8w3QJsPiIrs
3Pw6Rjnm/Ma1l/2rX774XvBdr43xX40yfHcgZiH0isqpd3f2cleK9u9pLpkzDh5/Pu64Mc7T7pmw
84ewJBmfgJdHTwYE+jlm5oaUxX98eyZR2g6+e2uw7vTU94aJMg/Vs8EW+28XdN1ZajRGf9tqcYeu
+tulK/1vxTYd7xvcdUdY5qh/dX5Xy905IHvkuxvOIgLDA/FXn4Lw5q6RNmN725X/SlUlq5LOklWh
Kzv5U6zm1cRQmpa5tACFohC0b9WW3c5VWxgrtm7Kba3s+Hpj7PlqhfnTHg8jjold+li14aS7je1P
SNriotHpD/OzHIN2Vl6n/IZkn3WJN2xXZr+yuaTy5F3bj7U/xNOT7Op91p7K9C/fK7Pr9uTpkzOX
ksQig8/e2OW+uLHnqfjcZzGtTLePtUOimluH6CGbZRLyw+ULxhYl5y8P/oQeqYuZb32y1XLv6+Go
mhELx5Eb339C5U/9Yl7qLgQ/ndwclhgQtyL8B7tRWHBE3We3ox7lhidMw/q2Hj2jmSHm4uplWCa2
1sh3/O1rclivasj4fN2ZjZ09m117uzzKVC5OlD4qDxi+1lirQ1dcc1FQ54fg+aQGpyd2A7WBcopF
oRp2bFEK39SkcsZJRqSrZPCHOjmn5PphA1vWzc7DMvV+do/X7bAJjre7Fr7+ZMDGo67HTB7UTRfE
VM3c0Ywx95IwMt6DHsO3866Dt1tBhCOs8Q8kHldsujp0fbR9fVX2qcdxe53zX5/YtKE0715S9E/I
O/q/lCDWBzt5woNqFi/DgNSsneFIPLBmfu0b24Py3Az4MrG+bhKbjVJvdIiRb0ir2J1Tb+vB4W7a
PTxaHNsQUAS3ZnwJmg52fisTeSJ74NrFgMMvr7zSyF9xcHZt7p2FOBPrD333ng5+dRnIPWaK+k7N
c+6J26U7EL1K5srh3QOG1nFlhzzvPXz+fIhtRiz6JlDUxwLDr3bE/jAobwo/e6V0GzFMoUsscH5/
v+pXg7SVCbviLDKnLr6+KmahotBXZ2EddjmwyuezWHaBTV7UqeDa0IWZ4HcX9FuVW98eO5M59PJw
9dSiKTUqvXDw43u/F7Geq5W3nef+CQ3Mjx5v2O71w+BYgb7Q1/YX4icXPQcF7q0tUxNqtq+5nDP2
+bDa7XCdqEJ7/Yl3ccXxvTsPE09bbBxR6NIeaOstyI/bnqkz7t87VP8usDfQ/fIuhx0Vd25Fjb3q
WJ1ucCIhcJXkN936wK6qxMyzOs4tt++fL3qXfcZP00KZTUvTvrAaK7O5NDT1TX33lrwXbk/CVElW
w+33PqnX1VaJDRH8LS/cnGHcTeRJ5Mt2xZqOndAc29/GC3ED+2uMrmYkQnNSJyE1MwjzH8ZQ4D/k
gImMFl/XVX+ltNPPgrdZ0WF0c0a8sVvn8RGFY5cc/H/YLEuHcDGlUGdLbJ/jSWe/2lcCLSXqr6mV
CRd6hNi1m406rzqho+XXAuA51ZcRC4DneSV+DS95bVS7hsyBGWsqhJpFhMea085W1easNfHum5xN
srY8m2UrHfkPWFg1yAjuU+niw20fOXxC6FzAlnHcZ03dj9MjM9Fbiuo23BS9opLx4ErZHS2nyNGv
4rL2Z4QLv9Ei7wgVr1c7U/jqev/snajY6vvpSQ2t+x+43hsa3exx9ydUN7EhUGd6ZF8VrTX7zv2P
lxKeDs9HPppYtV336P2REd6mkQLd1unEBydOdN96VDP6PbDPwTEsSdpt4dZi0eR05OA3gVe1Ud/d
E755jn7Tc90U0ZpTMB7Ro6N6Mbpqn4hRSIL5l4jp+5fMzxSdCb2TfTC/s91PzT9Ni85Toijlf+dh
LNv2WeXIo/uJ7v6D6X2FR/Tq6TJu5gJcqjadOaeVZDZ+sB1P4ZyCPxAKUCchthiM7V9W2SQGHMT8
GZA/59ypnPTsXPfqryHjx9EV91zn5vfZx/n5XBdSP2N+y+jhl+i2fzNZKd0xV0ZjTukIbHhi6PQ2
76pgDchEOYVN57+dR8FaaRXyguY1LZpkOMrlBL2dE+JTaFbZUD8Wl6WyoTCZDia1R745f0pQyUOj
ivSUvYfshyOvbroetNajfaHKNMlHUKrnZmGuGh/OpUFFxjsVHNyWCTgbUO3vv4fx5Ox1bRVtSa0d
1je679EOxZ9v7taICpmCi/l1pi+1TAc1N3XdnDl8+1DgyErh3q8zTptWTN9baKXTvcdC1/Y1UPIF
jvocjFZoydWanN95qQwYUuXde0RKSi889bOIVjidt/ljrsMUozW+1zGie4eAf1deWpS3WZG1pn/3
Bay7UlfoKdL+dg7GN8lkrKvaXwSMkbUS6XyUY71mSMzht4klj83LM4/7DwUYiWhUke55+L2tDTQg
VWzq8q22gcgbIE6ItkE+LPtsU7ONg3/BOSW2og2e6Ttq5ic8Xtz2vxB0C7pzrPtAwH2VQj2n6svP
m4OuQY+GTrdfXF+/PdapVvQnROh6N1CzNALoo7nHX7gOzo5Z4po8PUYPvSlS2138b0YLAGW20wd8
bYVW2K9fceVI+T4AlPG2cmVKhqvtz3utKH55/9D5Z9LFUM/ubBWP7hlJAeCbWCvSBjUg3c9XvusY
Wtzu8SHY9Pph6y2OQMQUOMotFSJUaEjwHXWRYGxMMfe1UVKjduWpHB7z1OwqHFQptDBDBlClULBK
6mN2sma3caiFRaLd5Y8vJ8zrd4cEPP/yWMjGPI8xspDeMvq4fsedWMkneAeLVmqLCXfvWed1rXm+
X0Lby8I0e+pdPm490fVFvtuiPD4KrVLj5KTRzBuFmsm2tjqV7dxWpFnvr7vxHOVQKPPbv77CYoOm
AGePDffBtY7BtvuGZNfuqz3lWb4/PZO+8drK/repaXERC1nR1cbexhCXoyqBI8uFAR2EIEENtQZh
Of5B1ZEh2vMfgmlw3cmA8S2CDd3dDVdHZu5EAhaKspe1ddzTDK2V1xQY2Btus/7LUNVhTr56JV0b
xXe5I6tzjvzJcPh/oof/j39Y8T/kOXvV6KD/pnv85/E/dQ2dFer/eP5TU0v9f97//X/kIy2xyScY
ebY9JjhUIiaILmEZIRHtF0QP82G+jTQgOCo6RmL5J0Ek6PHB4NSXHhARRZcICw5EfgYqPFCVBM4l
giWCwyV2aKiqrlTfuUrCP4IkERwgoYC8s0XCSM2fHqcW4xep9uvVvGra6hrqmooSmqyy8NjQ0FXg
9uESvlF0n5BVAcEkCebvZ0uoauqQ/CPC6STQmru7hIxCYER0rERkRHQM8qvMEpHRW0MlaC5rYiRo
/hK/3uxLi5NwWOtl7uTk4OS1foPDOkMNCZqfhNTSj9sp/OPNpr9+22z53aaK+vq+ERGhdNAS6Ng/
q7N+AO1/rS7ysP6/qPm/9u5UKUUJQ0OJGAlPz1XI0ISTJEKCQ0FvN5g72UtIyfhERkqt2oaMHutY
IjFRQp8k8S/5819xx8BAfr2jnTzJeu16c6cNEtZrNzj8ok8BecVthJ+ixHpzO3PTDYBKZQ0V5IcB
fL2AYCj850fgQhX5HUx+qPzis4pD+E55FfkAn1DAR8Vf5SzG/ptChJP/ociZRSLIjInwYt5UAaFO
UVHCwsnB/jeHHZzMzJ0kTFwRDpuZrzeVsLO2t94gobGKBHq9xLLwCORnSSRU1X7xSY4kAfhqKCNJ
AuJIj0cekpdYfue0oYyCn0+MBOvHFfx9aSH0BMXlOn++5+5v9Zi/ksiq+v/0vF/+sPQ/8rKQ/67V
n//6+X9tHa1/rv9oa634H/3/f+Lzf8H6DxyE+t98/h+NrABhYAwKxVoAAqUaGC4sjirpswbP7bg1
u4JHSjpZU8tpafkHXvqdgL83trz8g/71GwBLhVwYrOQaqga3lOY/H/9Xz2aIXQfeRz8EHVKsVjd2
guBqElUAkhAyMUcxIAzhiDEnyjh7jTF0l0AVoEhQhUwxDFzWXciQg9b24uPKxNDhhOziBstt3E1J
1w0+fl5Iw/bfyppHbRc3ndwJG0oeusvOOFw4r3xkkjip/8e3p+Y8O4MxxTvIzsjYM7CTfETGnr+/
GCXAehJZG9Noa67NehxaQncPCnnQt9rWHDJjqJPsCRXaBJMgb1KWsAkGhaQ4zB4I2oiqSM6CYG8I
OiKSwmMFDjfwyKh3QkJr7CHI2MmTKLn3CCcPA8JlGWe1BUMy6kLGRDZcFsoUroayBo4J4zZb0FPZ
9S+fkbkc6qrxwCBD1ePe1eIkhqzkrPa+LPKRybP7CvqpBf3zyhXVmBijqwdB90R34r3MZ0X/SMlV
a3cf0Zr03CmkM6vK6DsSdGFvP2d/8YoXYz2dt+t8OjbFVheEpjW9F7PkV93iZb+6TRB5sDmIwG3e
aGvM7K5UUM0ezG7TIGMrngEJuT2OKgr+eXLJBAgly3jIuc5WwU66liP1Jf2jq0Gab0RmRst5r+sr
71Qd6sygbT2mc9r5+3GHZw2cAxo8trI2EHSOARE3QLBxXLyqnNi23I5bfV2HDdy/dblZCtByjkb0
XhfQK1J/0Vlvt97mQVEW7Ay5G6quFee5ghNpahh9eTlETvcq1WAh6nVe99vBKS4FdG1P/Duv9Dsr
m+NLN3ZXl09oZVUjAkKR5PmLAVdz3oX+ZGob+EOewea8K2RqRVkIVMtun+iTT991O7vGUl51raXU
J/quNxcfrx7P25dFlMoBlTBZ84pSH2N1T/QFG80nZWl9WeSo6v9UekXk0cf4lXUd60lu5T0/1moz
MoNigt9yBHH1MxPBWVGhHUnnviSXm3xZFPpu/hatumdo4JRJFM6TWGWxp5//RXPCnEHz+Mfa0Rzt
282uUVF6/CW0bXHfjy3UAa4H9BfTKrRxYcR8IH9C3IoV2hj1oEoXqtzBINaISNzqZyAPxdsTKl2g
wvY9yM8u3Fgvswe1XYDXCfqCsYKgk2CaRUmlCDIgUr+7om558Gx//j7BkJ7xVxNuVy3cupwurS3f
Ka0tleUGZqNIGiRhjoIw67LaqNNHTK1gScZduIL5gDjzYWTJau3fz4Y7mSLPhh90csrJS1ayqD4v
q4jWkXYKqt7Vr/Vlf+Pgw9VBgjtMH4a85W9kK03puti41vhmZ2mJnmynQDO3Ra91FI5GHThl1oiz
ZyVh1IGqXwlGW249U/bqjbO115ugrEMqC9Vl7NkEqHLqKGOxNpoSl9lf8Lr2SSljSNvBRCHfJg+C
fdsgzIm1cRo0sYJ9HxfCvciHSlboqjsTvpo5v/0JEbheoYbZ19hBJFNT7BECbs+FdW64PU79UP/B
NdBdqgJULaONtgoiGROq92RbQ3cVJUD3qErrZDyOgK5Hpeah8pxyamysMNVHZWWcsiStbWxB12MC
qo/KHSStM/d7K944OrzaWwD0OWKa/xybSErX5eSV6DLQ52bJru1pHjnjI12qlhaqVkGPK5Vs1IPy
009aVSNMOCPlhpZjPv+O1k0JSKf2cw7Q+LpQ1vR6F2r/QW6gYqioCh4rp+1cZi1/wY6tqMhNWiIz
wb3ytk8e3NX51DTnspBv9fFbiLxo0oeTnrpcNyB4y+a22ApOxgb17YpOENBB6LI96pCy8dFK5262
frK3HskbIkSpG3PeFZxMCE8SL7j2/Nn162k6+/Qvl43+cH3F6G8P4msLMXWHz0DdJu5CcJc1kScL
jDrVvBrKjtqr0GysZ97NU2VtzC3bTbTIYTilFolUWWV0DWjJ3t4pZCZtnRMb3+t9FNeAy00r26yx
Tgf3RtBWUH/r/oZJw/2Wbxc5vnSs1Wup/CLKIVDKX1XWVirKTozS1yvlXhfTLHWkqri6t/r1Ca0T
hJcn5LJbrMukPgvc1aqOsDpoLuAklX1eShFOl3LTqTaXQB67V6T2Czba0sC86FI8yMiXrzycgjI3
NzxA5GUTY2QbskFZENl62vQMgZO67vA1rqmEUiM1cXKqh8jXXB3LhJqCGw13oLub22KkNPH6XLYm
KkBh6wnQoLQ2pwFlOvZIiK/I7g/t0Dhneyheki1KisHXzZMeSnIToipC49UybnD1hgrrKEZUuiy3
wt117I7VFTbaeeg8jwob3Y7VOevMkuQGJKlhGWwP63nWnPbTvpk5+VRMrYpfrumWxqLQ2tVVlRpC
vWpV4nc/dtfx1LWOvXG5uv+7l9mPoYzVo/N4cUu/W7a3Qk50qL3NduntEDdr0lHaemusePeZF1JH
Wla+OC5VPX1cs0lJb4vdu7WndivlzEY9KnpUtkluk6wlTUpRlF9uw8E0RS6rh9llUmnBXFYPsnkY
3dkUIcBNjLbpwFHOLxhDYt4X22GqfP3xgiOyk+bUL6gzByJMUIAhEryECBPyHFHBwXuPUn/7X9UQ
an+lg23PXOkjdnHh7FzVVYftvh+1jxv6klB9wmTExF0AGLsLbhshSLKr5WMC983D9r5HD5av35mo
66O/KjrBKMCLP7PjifPc3JvHWgvqmwRtzc7kkXCNUgwSOOB85cczGeLtJHLgiMghKTfA3MYUq2ZU
dbNZt+o6XoW7XJrpPrBTap6iRVaKud/hkSvWK8ef8ny5/bBemUfUpS6VbadooUbcVnqBcNa5F/P6
W33eB5Qm6s+tivSeGxjq8cvxfdmxf/JB5E7R4aa3rXu2G626MTHutp7yJZJ+1eHSeKHbR/mMJ1mb
RM9UvY+/mtt9bsc7oZ/QwPNvfaIGO6LyMwx33dbqKbzfY597/pPO/tp2DsHJJ2plgpulL2esFRbh
zZzcn/budJJFbNrEof28a3jx9BdaTToDHZH0yDgPwUf8VfvGusffduEEZerrXzRrNetHWR+qWhf1
qPChfr11htmG6Oaw2YK+Mb3ExEfb15eImoY0noj94P4u2OnhzioHxTvjn2Z616512Gl3wmGKV4Qn
bUrYTavaMV1K4UF2mYRW0P4qG9lptsliWk7bfqAoqEpKF2z7CTl7vqC2y1RuvvYXKOUU/aF84+Wr
D98M0hK2dr9wuHRok/1PyBK6/6hnvb184+FrEhDqXgvjjS/nwVOXrDfqHrNuEWzJU5JVyD4Yo3kN
7r2hJwk0pzkNgkzdBap9gtwVnNTzxn3L2EhuIgdCjHXq82/Krm0LoZ/JlbXile3S9Eh2ClZI0Wao
cp2ulBSyQU0IPfeSMVlxI22gRjvWe7eI1kzcx7EX3Relww1EFzw8P3+g3+iouvfs2VD7vZFykeHn
Z1XZf0L4io4XF+9anZWjJIpbTtVyJV416874HlhyeUCj7Gyv0Fv6VB+2oOQw3XTnovjZ7cL90QKB
qh5emd2GmYMcFna3/a94dYwtKpfcvP5iIWS9Yqz8rYWC2xP5SR/f1Hr1jeckua6W/fxUPP1F/EZq
TrB46nyq/PuoU2fidpXMN4wrq8k929QR+NKjdNebsMOvbvhsHdLsWTxbcParqmVmLv9A+vN5Q7um
jMTCvuqh3DvdBg9vBbr0LhT+SKsVHLnV9Gbfx6LNWpfGuseeukb67xbJ2ea/my3L8WaUT87a2zl+
ObZ4Pmv1LvkAV72Zrqae/IEMs5iHGp2peFqVsqWFmV/Q6brqwKCH2YeqTIXMnHSqA43pZs7pCgdR
CgX1h1OOSE5vrD9ejAoxUZzMktmw4tx2lLm7wHEVyXU33YgECMrCnyPb7NHvT5k3VhI4nGrDt49s
zAf37tE5ktceCocqMSAZvf4bjeoiabam+Nf5+y5I9l4TNMtDl/FKuQn18+rTgg5V5rc1j0SZFUh4
FK/hDIaCcTlmxW38hMkbaVurjlG/aTjrr5zZ9tFvQqQ0tmrgWV9Xe/2inkbGOz5DsVY8+1V2MbbE
qkcf585/SCj59OJ8LX9SynODIlnZb6u9FxVm+9498r+S1DE252AyN9T50s9zl+Oi6HzE88DM6/vf
Ws8mbruz4+yV1YWfF4p37PAyHzPYZSTPt6HbU7r784+k0bGHDh926m8enhLnnS+w30rbKS758qLh
zNCphjccx8auNl8sKQtr7Zr5VrdT3OG1Vezti1/imz/uFK+On3lJNUqKeVsrritdoqp1/07q5ERP
2pfZIcuVn6L85gb22QVW5Qrus1pV2BTS1/RNs2lVlGXXPms9ga3+u8tVykb8X/bI7t6vUvpN5m2P
vO4Gx478tYnHp7szQo/fsxnvTIuSrlLSaAyXLpFS78woPXBdSkm9OjDgQmBApUbDKp0GfbSSVLpC
byNGUyxd2V9dctLB3JCKyXFU81YaLpw0tjq8j8PYyhAyxC5aQaij03h3ztXoAVlDKgGehGhkY7Ix
5DQgS+P+rCA0vH+V4hyw3UePAAgTAnCMO2q/lAjjQbds6BFFnkZrW2Mn1TiTkehzSjHBMg5jzWhr
7d16Ogzt3VZau11khX295NfyzkQ/0498K3hKtNR/e6ngwMuPmZv+aoyNG9Ll8Oq4lZl088W7HAMv
oauOs4epq3oUPhq6Rq16WDX79K6D6PfSwmOrc+c5Bpv4xERUL82tllwUfl47v8nyrYfgl48TO8VL
E2+N5j8x2t2TqRHiZqT2WVz4LA1omYcNLxcjOhZ7ZRd2cay6U/DpwiY//3dqr/rWPXtzyEs891Zf
6uT8040fS6Pev5hJ/CrNP/D1h2HLLQPD4cUricO9dk2Z7rq0BZGRrTvFTavky+oNSpt6Q7MHDT3m
Mgw+bF+5ya2jrJg9tH7by9wC7arc0x9vHhIZyR4pXhvaefz57QyPzmnkq3+8MyPx+Ovu6AAdvOqG
6Idhsxd6S2sozdUPBud0BOm320uwincyKs4/tN/Fbre/YiLhSka49VXz76/pNj8y2PZl7y1yPV/k
6KvZoKTTsEqh+0BtV4z5LuODktOXJKeJMsfqjXM2d+/gDSWeISDGs31SrI0IQRsYkNvGOvY9fCgb
GRkI4qFBNAi2NctrdHgQJDJtWnYoiQ2CeRqhRpgnOfT97E9oVWbb+Oa1llQ9LZdHJ2qvJ+UefHg6
I2dqxVOvNuiVydJAK1TauKHye8qyLnhMk8vbo8x+kLO004vb84rbhKxPh3ZTvHcnyq+lVJUQB/cH
3XF5/1zsIj5oZuWxU22B60Pno72/Xgkcm0+CWj85fMks+Fg7IW479v50fR95yOhU69Hv7yefe13E
v1mI+HF0UTx1V8bMpnWXVweODV3OVJtcGJyQLTk1eeXrj/TM1X3ei09oqq34I4Gde+MfGkxHqHke
XDAduoIXKdn1tOujx2nPFR923XnzE+J9f/BE7kyf2o34+rtB8+/TZ3vSMrUGat9++lZXOqJRNTju
t/KT9efNYX3K4Rwrcglj42tez/iPjVu/CXk4NZF6u09c5cUd+arO3FT9VVpGTe9U2Tonbmc8mnzR
e0lPNqBDzK9AU/+TSFH6LY+iuOgJ/WiR5vQ1d/JedTVUKfZlPaJnmJbL3ZkR8NdOC+3+EhKwwSXt
dO8dld5urSr9hQKzdVxmhgVmhslq/i15X6yoX5SGn9x0R23es6ICVvPm8MYwICVjiKbEOWnMyEkh
QvBkfCZ3SWfk383ommOHwRhCWBrVaWC1U/KZA3zduxQoK4c1Z7RUXDTuP95CjxvR8/04Hv+O5bgb
N6LcBEzdBPL38X82zWY3ERoxy8PahFUXhBWsd1psLA750NHe5xHubDCTGz+lfSKuaOCl3ohBptG3
BCmp2i38VuwxHtN7ER09UF3UFYWrD8atC4bCcFl03Lk1V+VnYr2LQ87Tjl7N7kg/XHtwRm9laeKw
r1R+wtQlz/OLgqeEthZNfQixzO4IPHr9bNGDEaPSpqu7OzZ1G6XeGH99tFz5xfsJsZ9QWtfMVQfh
+/v9Lp+Sn26tvvITCpSSHfj+ldFb/2Hi2NzqQy348SS/Ao7WrkWu+R0T8tnX975bEC9PHDp8+yd0
rGW8ryGzDrZ9t0Pw09nvtz+VKo57Hx1Kwk9cPf/hfKbshr7277LdRwcN1BznCseBCvnB/ip3MNb/
xcj+z+J9C+9WHQyu6h33W236OfDYez6bE5mZk3OtkjeuxAzm79yfOaKZ0z1zMbjuWZTE2LhFn1du
5uTYePu7qSeTgWfGZ+Qnn41bv47yHhvv7TPdPOSuIhYoGfq898J2g0MNu7Myngh+vum336jX4FWg
xPPbvbd0OvwKtPQagiZv/1jrcXoibcjIOXpc97ZPKJAcC5+sUWn1zjvSypoNtlr1NwJ9ul4EXs9Q
U1Uq6ryc/+Cm3WhngpiXWuZ+9sSMKsxn8py5iHbcTPNC4mFucfb4rXq+JQn5k8+r9Pu5gZC5SybL
5M1aUeXrcgDEJsRIyE6LMcQYWdB2UhaEVeJ840siAoOexbsiqrg42PnuDhlUTv9NfQErXKNkp+Jf
w5DL64+lTyzRRSJnad81LYrKlXWRQMVEbezou/KZ221a7DEaVtdK05zUN9IooUX9D64pVFo0Ymm8
Ml1O2LWpblI2WdplBXJRHsnVxe1pxVbCa043CATktD0RHEiZnNgXkVJ08u2Lgac3rxYb3NYB6Gzy
WW/slZBHY+NDXW/npi99Mwrcn+slX9t2Z8hLvqzVy7MswaivfeawQc7gQnndrvztqV9ea9z/CTV8
iBAtP3vV4fRs66GzuglHPWP6Cr+piYzuzXTou/yt9k0SsTfDQSzYKQl/ZJf1fPTr5itb+XMXy4/F
94YbWci8zJ2eE3cop+mNbH7ZkqvwVm7Caaoyd5r9VPaLhFqu1FyOH8fnODZsd2yNNUuq+rwvV6/Z
wy4h8JjC26DPgScXV34a0kxalVCOLqesnl/9IfH9qt35wu9cF8UnWlbs1k+a9Rr7FkGbPHBhsQlA
+1kjr8JbSVMDIxOtmW3f4mnbHjX0Tvi0/oRUFms7t+NKdvoBy1VSMDs/+q3jR2aEw+3gxbP5u+ye
ps6s/Ca+09bgR6DYhNGg5VswM8x9nz+LjbrK0WcYdvPFR0+7zx+2X/XKuR7ncfPe6Ksmh4ttUbsE
28vKfpgUvDNqzb3T+8P1fUhLTFR0YKCuc9jhq2s9bk9b8voVFfoHFLnus4gyC8xGDgXT6ysVi0ZV
R8oarHpvT18KiME48mzkMraVnYww66fOylcM6BzhAjABVYEeNoSltgscx3AYK/UTmEjekAEwhPR2
Tgn8Ee5+heyUUP896GzUMEB/1U79pBj1/asEgXdbc0HTBu7scleQyhovGrD1dhp+0KVAcqeF7q3M
4pftKh6JwuUEq3S7Vp/T2Reics31tLpufljKQunMHcmcjNuhr9sDcfpz+hqb7G6m23yOH9EHKuVO
be719sBtwmpeuWca2Ju3ds1eEbP0TDw8hD406NAw3lQ0/2b8c3xiWeLhzYuGcedfLnIMikXL86uc
D4vZ1Tzp5WZbmFa0emTh7bWJ80Nd7+Mz1XKxx3SHfvSVfk0MXxU4NxuzXVXtTQTllXrU1pozSblD
HcW0uBPidzYXfT7rIXbfVbxj5OsP/FDTa6crrdPf1Bxuhg3tqro3NNUh/8a6dpwjbWx7R3rOpgT+
b4YCn1fznv0JRSV1vZp4ObJa5FOAWmUw19b0t9Kv6uerUrWevnP4ZtAq+2atruJOutd4U0LcxK5K
z8KOB1F+6ZqPdziUfebIG9uqsf7dLq4PT6oXTVMOOhYslhfPX37w7Ztq3kTS6sCG53M7RzXLh+Ze
h39+lja/0/K12ulz/y/2vgU8iupseANCFcUbWu+aXTDshMnmwn2WyQIBDORqEm6GmGx2Z5MhszNx
Z5YQky1B/bEqIqIgeMNbadHWolC8FrCKCgiI/LVQUavgrVKr2KJ+tPi977nMzCbB2v/52v95/r/4
mJlzf8973us575ld+/TWki8f/mJBTXvLh01rPn3vifbVl991h/XHtw5//k17h3Ho2O4ln4cfvmD3
X9+/dvSBT+9ZntrY2vTwjybfO/vnX7UuWTR9ydxvxq6/cs3csU/u2bdEWrz4xcG5l5//1ugLpkyJ
aM/FanZOKhseVGqHr7lyxGufLC+9uaHsgjdvfujqLXdfflhb0acja1FJxowbpEGvn519/mMN3hkv
l+yb1a9o0D6vp+/rk8BYqfG++dLJ/YrOHVBV6192EzgTv5rb9cOuIWOBVvpcd/vg+/p+vv2qIYkz
tw8xH8ieVzCtz41S1rTaPo+s9Z6zsd+uW0p3/rDrjZIVivhMQ1x844LFT36w8Pn1U2Nn77x84Z4l
z8a+mPS1XhioL8yL7R7T+FTykcJJuy6d/v7iW4bstNb+qPS31nvrHzu9aNfNo7cuPbh95LDfHYx9
euTai/UpmypOPb1+/WP99c1D6+VU4uAdn4x5/pfr9xxM/PVI56bTp2wqf+3i+zcPvSK25Jkv9r/y
5jXP7Lr2j7dV3PRhwcFPH1tw6OvXLt68/rHzhh/+WDtS8vVHr7T8ecz9aw4dfHPm8fKP/3pj9sz6
Z7/1bPvmkFm4/VvPqqPJgq//lnvs4r17FvzXscPH131Q1fLVZd+M27RgbfvY4LceqLLtyPIdX+9f
Ul6/f9svX7hh85X3PvXWf/31m3eqA1cfe+p4xbC7tiXftRKxQ3+/d9U3lzU9+Nik1YeSR/a/+fy9
7zb9YHDu/rFf/v3e9iN/v+/wyC9+t8O7emhTVselc24cVRuc//77G57cs3vZjcsWJ67cMfiUZws2
Bh/Oji1du2pv9qr7hhffE7O2r2kqPWXN5HNxSQuuvnHSrxfmTnpz0dGh6wbtGfzQ1V2lNQVXb0H9
0b/44wkTkO/PPa2i4QaPZ22HJ+Pkk44WTJ2GeuTHDZ4ZS6ZM2z+xYMCkJRP3Xriv66zxGz1nFdWe
/XpG0VVnv56zsEQ5e+QDOQOb7xy5LuecW/82+tShS4+ctfWVa85dcE/KN3Zly607nj9n7/xP1+z9
U97Zyo6C0g1b3pydeO0nd4kD4f+XZye2vDPbnFKwY8WEvUt2PrRkbOyJBdvG/HrewW179tySu/+j
rRduXfn0r4bt3XrP4Y+3rj58JCJsUI6N+Wxg6f27Civ2byqcuf/9Kcb62buPtr5d9to7B448+7fl
33qEbz1Dbxn7bu2w40XHF+x/xXp581OPf1MfrR+2edsHmzBr5OqDyt3hv//6tHtvW3/aM8d3STuP
Ku2bdpUmn0hYH+zcv/sO4dYPjuU/f+OoMfktpc+cFtj2XMGzY4fEflt3/tvzhm167Y+3Fl/3s10r
q32rGgfErFdKd62auGZy/l7fygGrBi5Ztf/guNjVbYNuX31pqTmu/auqRz/Z/PHp/V+9Nntjkefa
IdrdGacc1pb+4KErJmZUdp1/yuHxGWrlwi7/EGPiSX1+cdr0Jyq7PCMuvemSk5cvPdkz/VHPVX1+
Jpw99pTSH27xoAuXKJix/dSy05YtLbp9WVXGLwZqd1aeU+UdmLFGWvv4Bxt+98EZG9+NH93fLzOn
4CdLyZcNSoaXPkIwfkf2rItKRqwIA68Z4tqHL1DW9P+y7sLJ926/uabp+seNw8+sv/1KU7v36mc/
GrrfvPPg7AGzzztSnlv32Oh933o6Dh+ceRRsvA0Vhz5d/9Wml75M3Xs/pE4//sqR5J7ZP9r288Uf
tZ93ZOjS56U3f37z+uwns2956dOr1mc/vs0qeuiLc2sm54+afGURoAgwBo+8NUUNA5fuG1XSkPVC
XemvRrzxi78czdqmnbRf1FZ4tl00KCM/b1DGgEUlffd8/nVnrPy87Gee+fOls5d8vrb+nN2jFhVX
Dn3wpsNndnm88o89iDavx1Pw6NVbPIu3ePr8YuwF/gdPztA8j9WAxVycGP7YK/N3NY2+9Z7QZYOe
Prj7ucHHz9o+oP+GzNo+i27wVL6+9CT4P6P4oSkrz1k1dWlVamHxI6+Wqs5nIcjjUaWkAHD4eyDT
U1asvChbuPLmh5ZnPPnQ8vMfvfCBUTUjp2Tf+NnQ/u+8d+y11AufXXxRx9bPht//xzt/ueLd4o+P
zCms6CsePHTwmunZy4zPt2x7/b4Lji18/Q9PTXrW+/p9pw+wSh6qO/vjh+47q2bGabPND2at21r3
5rJ6cXfBz+e9v/fuu/aW9lk18KYnazM2lsTeCd20+r4d94++UP4mt3jH8luyTvvqxuyjBwrvPu7Z
+cS0tmlVf3rqjYla3YZjFY93fXLk+dNn3rZzzDfzD0zf/simVS+/GzuwqfxHZY/uXvHkiGfLVy/o
P7BrVEkk2nX2y/u6Lsh8oetn4z3ZZ3oq/1L8zkue7AvEMz19+w19wtMno3Jbx+V+EAcez6NvLVyR
Z+Z/uO3W6MpHDsjDF4zd8eKuI7PHnj/my1duWXD+R8Xv93uy4AHPsClgH0xSnrps+asvLPnivR1X
jj1vxh2/L7g9Y/r4k/tceIH/gQ1ZVw4u7X/zEPWGqsgQdeHUxbev6ffgmon+AaU25lfu7TuJfb5i
eyl+sKRmew1+l+NRjvHQNbc9/aM/jPzqjAPKZ2e07bvw0U+Obrx17Lh7D9wy/Z7La0se+eSrz82O
TS8e6H//e9Lwr0490H/JTVbRg1Kft8/en7Ns3yWFoXtWX7/j/ooLDxy6dXhgRueqL9/RfvXZc6mN
0f055BsLK7bsvW117mUFOxYdmPPJT49MmbN82duHfjq9YuO7h1Zsw+9aDFy2r29jn1pPoxb/SzHe
9iff7zhlnTZhfN7l13k8GcDQnp9pS7s8fSf9xfvrHy/u8gwbj8fXy4dd+/6RoTeNu/vFknML1/z+
69gVM+qF13a8/8XXn25/97JzO9YsWJT48fhTG/pldxU3LFq57cKGNSNe8tyMX3UYP83ff+U2IQ+/
YLBQvQ7+NKtLR2zZMOJVoM0NL6865da8nII7hiMOI6W7n1jTf+11sdStoXUjvjpjfeGL8PjBc8cG
b17358OnfrUg/NnxV/98OHisz7Hznl7y4jphnbbo+NZ95+y7Z1B0Y79RwIr8WxNvXX795esuauz/
X5d3jd6Xpy3NGDVq120DX9h2qPOGa/IPTL76vk1LL35Ie+u+RU8///OVOY/O/2RH4ljpFo9nxRZP
xqauMuDPQZEoIKThkZfUrS/ecfuri8//6dvtl1VtXqF+MGbObZe9tik3W14Vab7BvP71U1bc2eUB
lA144IyS174+PvqM/7V154333CY3LflsaOu3nut34n5I34l9kMomnFO81zfzJ+/9bcFFd/3mg9jO
nYvPvU7ec+5zC34z7k95fW4fP+TlM8+56aTz/l5VtmnZn9brMy8L/fB/N22d9XbgjZ/8rnm7sDP7
rr0VG6xv6gfvODL2p7m5g5+9qWr1Gyd/BHgW8jhVZhVMyMvJX7YwQ118w8v91gCeG+ojpYCuEYeD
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
Ph8+Hz4fPv9/Pv8HOgkW5ACoAgA=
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
  sed -i "s|<head>|<head><meta name='guardian-version' content='$GUARDIAN_VERSION'>|" "$APP_DIR/runtime/dist/index.html"
  echo "${GUARDIAN_VERSION/./}" > "$APP_DIR/.installer-version"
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
  echo "Guardian v$GUARDIAN_VERSION"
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
  if [[ "$installed_sha" == "$RELEASE_SHA256" && "$(cat "$APP_DIR/.installer-version" 2>/dev/null || true)" == "${GUARDIAN_VERSION/./}" ]] && (( ! FORCE )); then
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
