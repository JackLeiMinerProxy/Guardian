# Guardian 2.0

Emby 防护网关 · Linux AMD64 上机候选版。单镜像单容器：PostgreSQL 17 + OpenResty + Go + 已构建的简体中文后台，无需外置数据库或 Redis。

本仓库公开提供**发行版安装包与文档**，方便任意设备拉取安装；**源码闭源，不随仓库分发**。发行包只含离线镜像、已构建程序、安装/编排脚本与运维文档，不含任何源码、构建脚本与测试代码（含源码的完整交付包由作者另行私有保管）。

## 下载与测试

[下载 v2.0.0-beta.1](https://github.com/JackLeiMinerProxy/Guardian/releases/tag/v2.0.0-beta.1) · [发行校验记录](https://github.com/JackLeiMinerProxy/Guardian/actions/runs/53108091123) · [Docker 测试记录](https://github.com/JackLeiMinerProxy/Guardian/actions/runs/53108161300)

离线部署请选择 Guardian-2.0-release.zip、对应的 .sha256 文件和 install.sh。请在同一目录执行 `sha256sum -c Guardian-2.0-release.zip.sha256`，并预装 Docker、Compose 及脚本依赖。

2027-01-01 补充验收：GitHub 托管 Linux 环境完成五分卷合并、校验、空卷安装、管理接口数据库查询和容器重启，引导码保持一致。此前 MD/TASKS.md 记录的是打包时的状态。真实 Emby 播放、生产库恢复及千路持续压测仍待现场验证。

## 一键安装（推荐，Linux + Docker）

在 Ubuntu/Debian x86_64 服务器上执行（两条命令分开运行，或用 `&&` 连成一行）：

```bash
curl -fsSL -o install.sh https://raw.githubusercontent.com/JackLeiMinerProxy/Guardian/main/install.sh
sudo bash install.sh
```

脚本自动完成：安装 Docker/Compose（如缺）→ 下载发行包分卷并合并校验（SHA256 内置）→ 询问 Emby 地址 → 写入 `/opt/guardian` → 离线加载镜像启动 → 健康检查 → 打印首次引导码与 SSH 隧道访问方法。国内服务器可加 `--aliyun` 用阿里云镜像安装 Docker。

- 已安装时再次运行会询问是否升级：停止服务并校验快照，启动失败时尝试恢复快照及旧镜像；也可直接 `sudo bash install.sh --upgrade`。
- 非交互安装：`sudo bash install.sh --yes --emby-url http://host.docker.internal:8096`。
- 离线安装：把发行包放到服务器后 `sudo bash install.sh --zip /路径/Guardian-2.0-release.zip`。
- `sudo bash install.sh --help` 查看全部参数。

## 升级与失败恢复

旧安装器用户请先重新下载仓库首页的 install.sh，然后执行 `sudo bash install.sh --upgrade`。自定义目录需要继续传入相同的 `--dir`。在线升级读取 release.txt，按顺序记录版本、字节数、SHA256、PostgreSQL 主版本、数据库兼容代号。当前仅接受 17 和代号 1，继续使用五分卷及 guardian:2.0-local。清单和分卷来自同一仓库，校验不能替代独立签名。离线升级需使用对应版本的脚本并加 `--zip`，请勿用旧包降级。

首次安装中断可重新运行原命令，已有 .env 会保留。升级前请暂停外部流量，另存完整备份，确认磁盘空间充足。升级期间会停机。失败恢复会把新版本写入的数据移至快照目录 failed-data，恢复升级前的数据。请在验证通过后再开放流量。

若断电或恢复失败，检查安装根目录 .upgrade-pending 中记录的快照目录。先隔离流量，停止服务，保留当前数据副本。在空目录分别解开 app.tar 和 data.tar，核对 .env、挂载与权限，加载旧镜像后在隔离环境验证数据库和登录。确认原服务恢复后再移除标记。请勿将这两个归档直接交给 manage.sh restore。

[更新记录](CHANGELOG.md) · [使用许可](LICENSE) · [安全反馈](SECURITY.md) · [第三方组件](THIRD_PARTY.md)

## 目录结构

| 目录 | 内容 |
|---|---|
| 程序/ | 公开发行包 `Guardian-2.0-release.zip`（离线镜像 + 已构建程序 + 文档）。因超过 GitHub 单文件 100MB 限制，拆分为 5 个分卷 `*.part-aa` ~ `*.part-ae` |
| MD/ | `README.md`（安装与运维）、`操作说明.md`（管理员操作）、`TASKS.md`（需求追踪与测试报告） |

## 还原发行安装包

克隆仓库后，进入 `程序/` 目录合并分卷并校验：

Linux / macOS：

```bash
bash merge-release.sh    # 自动按字母序合并分卷并做 SHA256 校验
```

Windows（cmd，在 程序/ 目录内）：

```bat
copy /b Guardian-2.0-release.zip.part-* Guardian-2.0-release.zip
certutil -hashfile Guardian-2.0-release.zip SHA256
```

发行包 SHA256：

```
9a8b65a1d3024581ed3701f042396763e85ee42eb88d5c52a1405ac6a3bc2e7f```

`SHA256SUMS`（仓库根目录）列出全部入库交付文件的指纹，可用 `sha256sum -c SHA256SUMS` 核对（发行包一行需先合并）。

## 手动安装（可选）

- 解压发行包 → 进入 guardian 目录 → `sha256sum -c SHA256SUMS` → `sudo bash manage.sh install <容器可达的 Emby 地址>`，详见包内 README 与 `MD/README.md`。
- 安装走 `docker load` 离线镜像并以 `--no-build` 启动，全程无需源码与联网构建。
- 管理端口 40001 仅回环监听，正式使用请走 HTTPS 反代；媒体入口 40000 由外层 Nginx 转发。

## 备注

- 分卷按字母序拼接（part-aa → part-ae）；合并产物 `Guardian-2.0-release.zip` 已被 `.gitignore` 排除，不会误提交。
- 版本基线：2026-12-31 交付包（代码 V2.4，上机候选版，未上线生产；剩余验收项见 `MD/TASKS.md`）。
