# Guardian 2.0 · Linux AMD64 上机候选版

## 首次安装
在安装了 Docker Engine 与 Compose v2 的测试服务器解压完整包，进入 guardian 目录。管理脚本使用 Bash。软件采用单镜像单容器，包含 PostgreSQL 17、OpenResty、Go 和已构建的简体中文后台。无需外置数据库或 Redis。不要把此版本直接接入全部生产流量。

1. 选择专用空目录。保持 data、ssd-a、ssd-b 在本地持久盘上。脚本会为容器内服务修改这些目录的属主，勿指向原有媒体库或其他项目。实际 NVMe 挂载请先在宿主机用 findmnt 核对。容器能够确认绑定挂载，不能判断宿主机背后是否确实为 NVMe。
2. 完整包先运行 sha256sum -c SHA256SUMS。源码包没有镜像，需联网构建。两种包都可用下列安装命令。把示例上游替换为容器可达的测试 Emby 地址，不能指向 Guardian 自身。只监听宿主机 127.0.0.1 的 Emby 无法直接通过 host-gateway 访问。
3. 执行以下命令。

    sudo bash manage.sh install http://host.docker.internal:8096
    sudo docker compose ps
    sudo docker compose logs --tail=100 guardian
    sudo cat data/bootstrap

4. 查看引导码，首次创建管理员并设至少 12 位密码。建议通过受信 HTTPS 管理域名反代到 127.0.0.1:40001。若仅用于本机测试，可用 SSH 将服务器的 40001 转发到本机同端口，在 .env 另起一行写 SECURE_COOKIE=0，执行 sudo docker compose up -d --no-build 后从 http://127.0.0.1:40001 登录。正式管理使用 HTTPS 并恢复 SECURE_COOKIE=1。不要把管理端口对公网开放。
5. 现有 Nginx 媒体站转发至 127.0.0.1:40000。参考 deploy/entry.conf，保留证书与续期。先在独立测试域名验证，原配置另存备份。手动迁移旧限流，避免重复拦截。容器不发布 5432。应用只转发客户端发起的请求，不主动轮询 Emby。

## 数据与运维
首次安装生成 .env。后续修改上游请编辑它再执行 sudo docker compose up -d --no-build。只连接同一台 Emby 的不同入口。改成完全不同的后端应新建数据目录和缓存卷，避免旧身份、缓存串用。
固定目录 data/pg 保存 PostgreSQL，data/state 保存待提交批次和迁移标记。其他 data 文件包含秘密，请妥善保管。两个专用缓存目录可在 .env 设置 CACHE_A、CACHE_B 为绝对路径。物理盘变更前先确认挂载。先备份再操作。

    sudo bash manage.sh backup
    sudo bash manage.sh upgrade
    sudo bash manage.sh restore backups/实际文件名.tgz

备份会短暂停机并重启，保存数据和环境文件，不含可再生成的图片。只恢复自己生成且验证过的备份。恢复前另备份当前 .env，原 data 留在 data.old-时间戳。跨 PostgreSQL 主版本升级需单独迁移。勿将旧数据目录覆盖到新版本。出现故障先把外层 Nginx 切回原上游，再检查容器日志。
仅下载源码时用 PostgreSQL 17 基础镜像构建。完整包优先使用离线镜像。镜像基础清单为 linux/amd64 postgres:17-bookworm，摘要 sha256:c971265bf9c7e0a53d124a8d1d08ec8ced4d51476eba8ae119301a925f8b83f5。离线镜像按 docker save 归档格式在本地组装，未运行 Docker 守护进程验证。若加载失败，可将 guardian-amd64.tar.gz 移出工程，再在线构建。

## 开发与验证
Go 1.24.4、CGO、GCC、Node.js 22 以上、PostgreSQL 17、OpenResty 1.27.1.2。源码内含 web/dist 和 Linux AMD64 二进制的包可跳过编译。复测请在隔离的测试机上执行。不要在已有服务占用测试端口时运行。

    (cd web && npm ci && npm run build)
    mkdir -p bin
    go build -buildvcs=false -o bin/guardian .
    go build -buildvcs=false -o bin/bench ./cmd/bench
    go vet ./...
    go test -race ./...
    bash tests/local.sh
    bash tests/local.sh bench 3 8

集成脚本需普通用户、Python 3、httpx、Playwright 和 Chromium，可用 CHROME 指定浏览器路径。PG 工具和 openresty 加入 PATH。测试用临时目录、仅回环的信任认证和虚构令牌，测试机禁止多用户共享。端口 40000、40001、40100、55432、58096。严禁直接对生产环境执行压测。
