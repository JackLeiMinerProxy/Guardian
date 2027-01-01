# Guardian 2.0 · Emby 防护网关

Linux AMD64，单容器运行 PostgreSQL 17、OpenResty、Go 网关和简体中文管理后台。此仓库仅发布安装器、运行组件和文档。当前为测试版。

## 一键安装与管理

在 Ubuntu 或 Debian 服务器上运行。旧版用户也请先下载新脚本。

```bash
curl -fsSL -o install.sh https://raw.githubusercontent.com/JackLeiMinerProxy/Guardian/main/install.sh && sudo bash install.sh
```

| 选项 | 操作 |
|---|---|
| 1 安装 | 回车使用默认目录，安装时无需 Emby 地址 |
| 2 升级 | 保留原有监听范围、上游和缓存，停机做快照 |
| 3 卸载 | 移除服务容器和网络，保留程序、数据库、备份和缓存 |
| 4 回滚 | 恢复最近一次成功升级前的程序和数据，当前数据保存在快照的 failed-data |
| 5 状态 | 查看容器和入口 |
| 6 开放双 HTTP 入口 | 更换首次引导码，重建容器并对外监听 |
| 7 恢复服务 | 从保留的目录重新启动 |

**旧版切换**：先选 2，成功后重新运行菜单选 6。已建立的管理员密码不变。请使用当前脚本管理服务，旧包的 manage.sh 不提供新版迁移流程。

## 目录与挂载

- 默认程序目录为 /opt/guardian/guardian，缓存为其下的 cache。输入 /mnt/disk13/ 后程序放在 /mnt/disk13/guardian，管理脚本为 /mnt/disk13/install.sh。
- 指定 /mnt/disk13/1/ 后，自动创建 guardian-cache 子目录并绑定到容器 /cache/a。容器启动会调整专用子目录属主。请先确认宿主机磁盘已挂载，脚本不格式化磁盘，不修改 fstab。
- 同机单实例。安装根目录记录于 /etc/guardian/install-root，可用 --dir 覆盖。目录需使用受信任的绝对路径，支持英文字母、数字、点、横杠和下划线。

## 首次访问

新安装默认绑定所有 IPv4 网卡。HTTP 40001 为管理端，40000 为媒体端。请在防火墙或云安全组限制管理端来源，使用 HTTPS 反代保护密码和令牌。切勿公开首次引导码。脚本不会修改防火墙。若只需本机访问，在程序目录 .env 中设 BIND_IP=127.0.0.1 并执行 docker compose up -d --force-recreate。

首次引导码在程序目录 data/bootstrap。创建管理员后，进入“运行总览 → Emby 服务器”。填入容器可达的 HTTP 或 HTTPS 地址并保存，留空时媒体请求返回 503。仅新请求生效，不主动断开已有播放。请勿指向 Guardian 自身。一个实例只用于同一 Emby，换库请另行隔离缓存、身份及统计数据。

## 离线安装与恢复

[基础离线包](https://github.com/JackLeiMinerProxy/Guardian/releases/tag/v2.0.0-beta.2) 使用 Guardian-2.0-release.zip，须配合 [当前安装器](https://github.com/JackLeiMinerProxy/Guardian/raw/refs/heads/main/install.sh)。预装 Docker Compose、curl、tar、unzip 和 coreutils，执行 sudo bash install.sh --install --zip /绝对路径/Guardian-2.0-release.zip。也可克隆后运行 bash 程序/merge-release.sh 并在根目录运行 sha256sum -c SHA256SUMS。

升级前暂停流量并另存异机备份。回滚不合并新数据。异常断电后请检查安装根目录 .upgrade-pending 指向的快照，保留当前目录副本，在隔离环境验证 app.tar 和 data.tar 后再恢复。程序目录 backups 下的文件包含秘密信息，切勿公开。

[更新记录](CHANGELOG.md) · [使用许可](LICENSE) · [安全反馈](SECURITY.md) · [第三方组件](THIRD_PARTY.md) · [自动测试](https://github.com/JackLeiMinerProxy/Guardian/actions)
