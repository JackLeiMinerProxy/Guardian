# 需求追踪与测试报告
版本为上机候选。没有上线生产。代码对应 V2.4，未达到全部 42 页验收要求。所有开关路径为 Config.Rules 下同名对象的 On 字段，管理页面在 web/App.vue，名称与参数在 web/data.ts。默认启用普通和 Infuse 心跳、图片冷却及合并、流量和未知 UA 采集。上线前检查配置。

|规格|代码、页面和配置|验证与剩余项|
|---|---|---|
|01–02 入口|deploy/nginx.conf，proxy.go|双工作进程联调，未知请求、206 通过。完整 WebSocket 与所有播放器待验。Lua 只负责入口，策略和限速在单 Go 实例，不能横向多实例分摊额度。|
|03 身份|policy.go，proxy.go，identity_map|TestProxy 与重启通过。只从登录响应的 User.Id、SessionInfo.DeviceId 和 AccessToken 建立 7 天关联，缺字段、老令牌会未关联。设备标识并非硬件证明，冲突处理和退出撤销尚不完整。|
|04–05 心跳|heartbeat、infuse、queue|TestBeat、TestGate。基于原配置两个路径的分钟桶，默认容量 1、每分钟 1、返回 204。只有带播放会话和媒体及位置的自然事件参与。队列当前覆盖识别的播放控制。|
|06 播放下载|start、seek、download|模拟 Range 及 403 通过。匹配 Items 下载路径、部分明确参数与 Infuse 下载标志。没有承诺识别拟真播放。|
|07 图片|images、merge、cool、cache、private、negative，images.go，disk.go|TestFlight、TestImage、TestCooldown 和重启通过。真实 NVMe 满盘、迁移、断电和超大目录待验。迁移失败可重试，未提供精细进度百分比。缓存保守绕过显式上游有效期响应。内存只用于处理和并发响应共享。|
|08–09 客户端|ua、web、devices、unknown|种子数量通过。所有旧状态初始禁用。客户端声明和 UA 可选精确或包含，精确仍允许斜杠版本后缀。未知记录当前主要保留 UA，不完整保存客户端声明。列表和反查有数量上限。|
|10–11 带宽流量|bandwidth、traffic、daily、monthly|TestBandwidth 及 e2e 通过。按网关下行写入字节汇总，未扣除前置代理丢弃字节。时区固定 UTC+8。图中未采集和零值尚未充分区分。异常名单支持备注，缺少首次越线时间与历史重算。|
|12–13 线路|lines，proxy.go|实现候选 /emby/System/Ext/ServerDomains，返回 ok 和 data 数组，内容为公开地址。未实测 EPlayerX、SenPlayer。|
|14 高危|policy.go risky 路由表|五类正反示例通过，其余固定方法和路径需按 Emby 版本复核，不能当作唯一访问控制。|
|15–17 运维|admin.go，storage.go，db/init.sql，deploy/start.sh，manage.sh|登录、版本发布、持久化通过。数据库备份恢复、单容器启动及升级待实机测试。登录为单管理员，未实现后台密码修改、精细审计差异及主动会话管理。|
|18–21 页面|web，stats，extra_stats.go|浏览器导航测试与 390 像素宽度抽查通过。缺少部分细分指标与异常详情。单条规则的零计数不证明无风险。取消和观察状态仍需完善，长时间刷新与多管理员冲突待测。|
|22–24 交付|tests、cmd/bench、docs|仅短时本机模拟。没有全开关双向验收、真实 2 小时稳态压力、长时间内存数据和实际硬件测试。|

## 测试证据
Go 七组测试与竞态检查、go vet、Vue 类型及构建、OpenResty 配置检查、本地 PostgreSQL 17.12、Chromium 138 和模拟 HTTP 上游均运行过。原始输出在 docs。镜像已校验各层和配置摘要，尚未通过 docker load、compose up 和全新卷安装。不要直接替换生产入口。

## 数据库与接口
db/init.sql 定义 admin、versions、audit、identity_map、traffic、cooldown、batches、notes。网关内存聚合约五秒，临时批次磁盘暂存，数据库事务通过批次标识去重。异常退出可能丢失最后一个未刷新的窗口。数据库长时间离线和磁盘满存在丢数风险。一个实例对应一个 Emby，不跨实例共用目录。
管理接口统一 /api/，每次带 X-Guardian: 1 和同源会话。GET status 返回是否初始化。POST login 接收 Name、Password 和首次 Boot。POST logout 注销。GET config 读配置，带 id 取历史。POST config 提交完整草稿和当前 Version，冲突返回 409。GET history、audit、stats、volumes 分别读取版本、审计、实时统计、可写挂载。POST clear 清空，POST retry 重试迁移。GET unknown 读取最近未知 UA。GET traffic 返回用户汇总，加 uid 和 date 查询明细。POST note 接收 UID、Period、Note。

## 上机验收顺序
独立域名、独立数据目录和专用空盘。先核验启动及重启，创建测试账号，检查路径和登录关联，再逐项启用规则。真实客户端完成首页、海报、进度拖动、暂停、切换音轨、字幕及播放结束回归。检查受保护图片不会跨账号命中。对两块空的已挂载盘测试迁移与恢复。复制备份到隔离主机试恢复。逐级 100、300、500、1000 路各 30 分钟，再做 2 小时持续播放。分别采集 CPU、RSS、磁盘延迟、网卡重传、首帧时间、数据库等待与误拦截。异常时先回退外层入口。不要用本包的三秒数据替代现场验收。
