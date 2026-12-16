# 多设备用量同步与 iOS 版

三个部分配合工作：

- **用量服务端**（`server/`）：部署在你自己的机器上，保存各台 Mac 上传的用量。
- **Mac 版 Lockgate**：开启同步后，把本机按天汇总的用量上传到服务端。
- **iOS 版 Lockgate**（`iOS/`）：从服务端读取，把各台 Mac 的用量合并显示；另外自带出口检测。

Mac 只上传，不读取别的机器的用量；合并查看在 iOS 上进行。不开启同步时，Mac 版的行为与以前完全一样，用量不离开本机。

## 部署服务端

服务端是一个只用 Go 标准库的程序，数据存成数据目录下的 JSON 文件（每台机器一个），没有数据库。需要 Go 1.22 或更高版本来编译。

```sh
cd server
go build -o lockgate-usage-server .

# 生成一个访问令牌，三端都填这一个
./lockgate-usage-server -generate-token

LOCKGATE_USAGE_TOKEN=<上面生成的令牌> ./lockgate-usage-server -addr :8787 -data ./data
```

给 Linux 服务器编译：`GOOS=linux GOARCH=amd64 go build -o lockgate-usage-server .`，把生成的文件拷过去运行即可，不需要安装其他东西。

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `-addr` | `:8787` | 监听地址 |
| `-data` | `data` | 数据目录；由服务端新建时权限为 0700，文件 0600。同一个目录只能由一个服务端进程使用 |
| `-token-file` | 无 | 从文件读取令牌；不指定时读取环境变量 `LOCKGATE_USAGE_TOKEN` |
| `-tls-cert`、`-tls-key` | 无 | 同时指定时直接提供 HTTPS |
| `-generate-token` | | 生成一个随机令牌后退出 |

令牌至少 16 个字符，只含英文字母、数字和符号。没有令牌时服务端拒绝启动。

### 地址要求

Mac 和 iPhone 都要能访问到服务端。两端对地址的要求相同：

- **公网域名必须用 `https://`**。可以用 `-tls-cert` / `-tls-key` 让服务端自己提供 HTTPS，也可以放在 Caddy、nginx 等反向代理后面。
- **`http://` 只接受 IP 地址、`localhost`、`.local` 和不带点的主机名**，用于局域网或 Tailscale 这类内网穿透地址（例如 `http://100.101.102.103:8787`）。这种情况下令牌和用量在这段网络里是明文传输的，请只在你信任的网络里这样用。

反向代理示例（Caddy，自动申请证书）。放在反向代理后面时，让服务端只监听本机（`-addr 127.0.0.1:8787`），否则未加密的 8787 端口也能从外面直接访问：

```text
usage.example.com {
    reverse_proxy 127.0.0.1:8787
}
```

### 备份与清理

备份数据目录即可。服务端启动时如果发现某台机器的文件读不出来（例如断电时写坏了），会把它改名为 `<标识>.json.unreadable` 并继续启动；那台 Mac 下次同步时会把本机还有的日期重新上传。要删除某台机器的记录，在 iOS 版「设置 → 已同步的 Mac」里向左滑动；也可以停掉服务端后删除数据目录里对应的文件。

## 在 Mac 上开启同步

「Token 用量」页底部的「多设备同步」：

1. 打开「把本机用量同步到我的服务端」。
2. 填服务器地址和访问令牌。
3. 「本机名称」是这台机器在 iOS 上显示的名字，会上传到服务端。默认取电脑名称（系统设置里的那个，常常带着你的姓名），可以改。
4. 需要在 iOS 上按项目查看时，勾选「同时上传项目目录名」。
5. 点「保存并同步」。

之后约每 5 分钟同步一次，主窗口关着时也继续（应用需要在运行）。每次同步先向服务端查询它已有的各天哈希，再上传缺少或不一致的日期：没有变化时只有这一次查询；服务端连不上或令牌失效会立刻显示出来；服务端上这台机器的记录被删除后，下一次同步会把本机还有的日期全部补传。「立即同步」就是马上做一次。设置保存在 `~/Library/Application Support/Lockgate/usage-sync.json`（含令牌，权限 0600）。

### 上传了什么

每台机器每天一组行，每行是同一 agent、模型、子代理类型（以及可选的项目目录名）的合计：

- 日期（按这台 Mac 的本地时区划分，一律按公历书写）、agent、模型名、子代理类型（用了自定义子代理时就是它的名字）；
- 输入、输出、缓存读取、缓存写入四类 token 数；
- 按这台 Mac 当前价格表估算的费用；
- 勾选后才有：项目目录名，只含最后一级目录名；直接在用户目录里运行的会话记为 `~`。

**不上传**：对话内容、会话标识、完整路径、出口 IP 和任何保护状态。用户名本身不上传，但默认的本机名称和项目目录名里可能带有你的名字，介意的话改掉本机名称、不勾选项目目录名。

机器标识由硬件标识和用户名的哈希得出（上传的是哈希）：同一台 Mac 重装应用后仍是同一台机器，不会在服务端多出一份。

### 与本机统计的关系

服务端保存的是每台 Mac 上传时的结果，同一天再次上传会整天替换：

- 在 Mac 上更新价格表后，费用变了的日期会重新上传。
- 取消勾选「同时上传项目目录名」后，本机还有记录的日期会重新上传成不带目录名的；本机已经没有记录的旧日期，服务端上仍是带目录名的那一份，要去掉只能在 iOS 上删除这台机器再让它重新上传。
- 在 Mac 上「清空用量缓存」后，本机不再有的旧日期在服务端仍然保留；本机仍有、但数值变小的日期会被新的数值替换。
- 改了时区，日期的划分随之改变，相关日期会重新上传；按旧划分上传、现在已不存在的日期不会自动删除。

## iOS 版

需要 Xcode 16 或更高版本、iOS 17 或更高版本。

```sh
open iOS/LockgateMobile.xcodeproj
```

在 Xcode 里选中 LockgateMobile target，在 Signing & Capabilities 里选择你自己的开发团队（需要的话把 Bundle Identifier 改成你自己的），然后运行到手机上。工程由 `iOS/project.yml` 用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 生成并提交在仓库里，平时不需要重新生成；`iOS/LockgateMobile/` 是同步文件夹，在里面增删源文件不用改工程。改了 `project.yml` 后在 `iOS/` 目录运行 `xcodegen`。

iOS 版与 Mac 版共用 `Sources/LockgateCore` 里的出口探针、同步数据格式和数字显示写法；其中只在 macOS 上可用的部分（进程识别、系统代理与路由检测、状态持久化）用 `#if os(macOS)` 隔开。

三个页面：

- **出口检测**：按手机当前的网络（含 VPN 的分流规则）访问一批域名的 `/cdn-cgi/trace`，显示当前出口，以及访问每个域名时的出口 IP、地区和延迟，并标出是否与当前出口一致。域名列表可以添加、批量粘贴、删除和排序，默认是与 Mac 版相同的推荐清单。打开应用和回到前台时自动检测，也可以下拉或点按钮重新检测。
- **Token 用量**：合并显示各台 Mac 的用量，版式与 Mac 版的用量页一致：总览、按 Agent 的趋势图（按住拖动看某一天）、最近五周的日历（轻点某天看当日的 Agent、模型、项目和各设备）、各设备、各 Agent，以及按模型 / 项目目录 / 子代理 / 天的明细。可按估算费用 / token、时间范围和设备筛选。会话数没有上传，所以这里不显示。
- **设置**：服务端地址和令牌（令牌存在钥匙串）、已同步的 Mac 列表、可选的目标地区（填了之后，地区不符的出口标红）。

iOS 版没有启动门禁、持续监控和急停；出口检测只做展示。iOS 不允许应用读取系统代理配置或其他应用的状态，所以这里不判断「网络路径是否已确认」，只报告请求实际看到的出口。

## 接口

所有请求都要带 `Authorization: Bearer <令牌>`；令牌不对时返回 401。请求体和回应都是 JSON，接口自己报告的错误为 `{"error": "原因"}`（不存在的路径或方法由 Go 的路由直接回应 404 / 405 纯文本）。

| 请求 | 作用 |
| --- | --- |
| `GET /v1/ping` | 确认地址和令牌，返回 `{"service":"lockgate-usage","version":1}` |
| `GET /v1/devices/{id}` | 这台机器的名称和各天的内容哈希：`{"name":"…","days":{"2026-12-16":"<哈希>"}}`；没见过的机器返回空的 `days` |
| `PUT /v1/devices/{id}` | 上传并整天替换这些日期，其他日期不动；返回 `{"stored": 这台机器现有的天数}` |
| `DELETE /v1/devices/{id}` | 删除这台机器的全部记录 |
| `GET /v1/usage?since=2026-12-01` | 全部机器的用量；`since` 可省略，包含 `since` 当天 |

`PUT` 的请求体：

```json
{
  "name": "书房的 Mac",
  "days": {
    "2026-12-16": {
      "hash": "0f3a…",
      "rows": [
        {"agent": "claudeCode", "model": "claude-opus-5-5", "project": "",
         "input": 1200, "output": 3400, "cacheRead": 560000, "cacheWrite": 78000, "cacheWriteLong": 0, "cost": 0.62}
      ]
    }
  }
}
```

`GET /v1/usage` 的回应：

```json
{"devices": [{"id": "…", "name": "书房的 Mac", "updated": 1797386400,
              "days": {"2026-12-16": [ {"agent": "claudeCode", "model": "…", "input": 1200, "…": "…"} ]}}]}
```

`updated` 是服务端最近一次收到这台机器上传的时间（Unix 秒）。`hash` 由客户端计算，服务端只原样保存，用来让客户端判断哪些日期需要重新上传。服务端只检查行里已知字段的类型（`agent`、`model` 必填且不为空，数量和费用不为负，键名大小写必须一致），不认识的字段原样保留，将来客户端增加字段不需要升级服务端。

限制：机器标识为 8–64 位小写字母、数字或连字符；名称 1–80 个字符；`hash` 必填且不超过 64 字节；最多 50 台机器；每台最多 5000 天、全部记录不超过 64 MB；每次请求最多 400 天、16 MB；每天最多 5000 行。超出请求限制返回 400（请求体过大为 413），超出机器数、天数或总大小返回 409。

## 验证

```sh
# 服务端
cd server && go test ./...

# 同步的数据格式与请求逻辑（假服务端）
swift test --disable-sandbox --filter UsageSyncTests

# 对着真正运行的服务端走一遍上传、读取和删除
LOCKGATE_USAGE_TEST_SERVER=http://127.0.0.1:8787 LOCKGATE_USAGE_TEST_TOKEN=<令牌> \
  swift test --disable-sandbox --filter UsageSyncTests/testAgainstARunningServer

# iOS 版编译（模拟器）
xcodebuild -project iOS/LockgateMobile.xcodeproj -scheme LockgateMobile \
  -destination 'generic/platform=iOS Simulator' build
```

调试构建的 iOS 版可以用启动参数免去手动输入，便于在模拟器里查看：`-debugServerAddress <地址> -debugUsageToken <令牌>` 直接保存服务端，`-debugInitialTab usage|settings` 指定打开的页面。正式构建不读取这些参数。
