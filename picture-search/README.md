# 照片视频上传（PhotoUploader）

仅供自己使用的照片/视频上传工具：从手机相册选照片和视频，通过局域网 HTTP 上传到你自己电脑上的接收端。支持分片上传、断点续传、后台继续上传。

**四条路线，任选其一（可以先用不需要 GitHub、不需要构建的路线）：**

1. **网页上传**（零账号、零构建，最省事）：手机 Safari 打开 `http://电脑IP:8000/` 直接选照片/视频上传，可“添加到主屏幕”当 App 用。
2. **iOS 快捷指令**（零构建）：在「照片」App 里选中照片/视频 → 分享 → 上传到电脑，适合随手传。
3. **微信小程序**（`miniprogram/` 目录）：用微信开发者工具导入，可预览/体验版使用；同样连电脑上的这个服务端，无需苹果签名、不受 7 天过期限制。注意局域网 HTTP 需要在开发版/体验版里打开「调试」才能访问（详见下文方式 3）。
4. **原生 iOS App**（需要构建未签名 ipa + Sideloadly 安装）：功能最全（后台续传、队列管理）。构建可以用 GitHub Actions，也可以用 **Codemagic**（不用登录 GitHub，见下文方式 B）。

- **App**：SwiftUI，iOS 17.0+，iPhone 专用，Bundle ID `com.personal.PhotoUploader`，显示名称“照片视频上传”。
- **服务端**：`server/server.py`，仅用 Python 标准库，无需安装依赖；同时提供分片上传接口、网页上传页面、快捷指令直传和微信小程序上传（`multipart/form-data`）。
- **安装**：免费 Apple ID 签名 7 天过期，到期重新签名即可。

## 目录结构

```
App/                      iOS 源码（SwiftUI）
  Models.swift            数据模型与设置
  ServerAPI.swift         服务器接口封装
  MediaImporter.swift     从相册读取照片/视频并转存
  BackgroundSessionDelegate.swift  后台 URLSession 回调
  UploadManager.swift     队列、分片、续传、重试
  AppDelegate.swift       后台会话事件
  PhotoUploaderApp.swift  App 入口
  Views/                  界面
  Assets.xcassets/        图标
server/server.py          接收端（分片协议 + 网页页面 + 快捷指令/小程序直传）
web/                      网页上传页面（index.html / manifest / icon）
miniprogram/              微信小程序（微信开发者工具导入这个目录）
scripts/smoke_test_server.py  服务端冒烟测试
scripts/make_icon.py      生成 App 图标
project.yml               XcodeGen 工程描述
codemagic.yaml            Codemagic 构建配置（不用 GitHub 时用）
.github/workflows/build-ipa.yml  GitHub Actions 自动构建未签名 ipa
start-server.bat          Windows 一键启动服务端
```

## 一、在电脑上启动接收端

1. 安装 Python 3.8+（`python.org` 下载，安装时勾选 *Add python.exe to PATH*）。
2. 双击 `start-server.bat`。会显示可用的局域网地址，例如：

   ```
   App 设置中的服务器地址：
     http://192.168.1.10:8000（首选）
   ```

   也可以在终端里手动运行：

   ```powershell
   python server\server.py --port 8000 --dir uploads --token 我的令牌
   ```

   - `--token` 可选。启用后，App 设置里必须填写同样的令牌。
   - 上传好的文件保存在 `uploads\` 目录，文件名与 App 中显示的一致；重名时自动加 `_1`、`_2`。
3. 允许 Windows 防火墙入站（管理员 PowerShell 运行一次）：

   ```powershell
   New-NetFirewallRule -DisplayName "PhotoUploader Server" -Direction Inbound -Protocol TCP -LocalPort 8000 -Action Allow -Profile Private
   ```

   网络配置为“专用网络”时才会生效。
4. 查看电脑的局域网 IP：`ipconfig`，找“无线局域网适配器 WLAN”的 IPv4 地址。手机和电脑要连同一个 Wi-Fi。
5. 在电脑浏览器打开 `http://电脑IP:8000/api/health`，看到 `{"ok": true}` 说明服务端正常。

> 手机连不上时，先确认路由器没有开启“AP 隔离/访客网络”，并确认电脑防火墙放行了 8000 端口。

服务端启动后会在窗口里打印可用的地址。保持服务端窗口开着，手机和电脑连同一个 Wi-Fi，然后任选下面的方式：

## 二、不构建 App 也能上传（推荐先用这个）

### 方式 1：网页上传（最快，零账号、零构建）

1. 在 iPhone 的 **Safari** 里打开 `http://电脑IP:8000/`（电脑 IP 看服务端窗口打印的地址）。
2. 如果启动服务端时加了 `--token`，在页面顶部填上同样的令牌；没加就留空。
3. 点 **选择照片 / 视频**，从相册里选（可多选），然后点 **开始上传**。
4. 上传时保持页面在前台；中断后重新选同一批文件、再点开始，会从服务器已收到的位置续传。
5. 可点 Safari 的分享按钮 → **添加到主屏幕**，以后像 App 一样点开（本质仍是网页，仍需电脑上的服务端开着）。

适合临时用、不想折腾签名。限制：页面在后台时上传可能被系统暂停。

### 方式 2：iOS 快捷指令（从“照片”App 分享直接传）

1. 打开手机上的「快捷指令」App，点右上角 **+** 新建快捷指令，改名为“上传到电脑”。
2. 点 **添加操作**，搜索并添加 **选择照片**，打开“选择多张”选项。
3. 添加 **重复每个项目** 操作（循环处理选中的每个文件）。
4. 在循环里添加 **获取 URL 内容**，设置：
   - URL：`http://电脑IP:8000/api/shortcut-upload`
   - 方法：`POST`
   - 请求体：`文件`，文件选 `重复项目`
   - 如果服务端启用了令牌：展开“头部”，新增一项，键填 `X-Upload-Token`，值填你的令牌。
5. （可选）在快捷指令详情里打开 **在共享表单中显示**，输入类型选图像、媒体、文件。之后在「照片」App 里选中照片/视频 → 分享 → 运行“上传到电脑”，甚至不用先打开快捷指令。

服务端会根据文件内容自动识别类型并命名（如 `IMG_20261220_101500_a1b2.jpg`、`VID_....mov`），文件保存在服务端的 `uploads/` 目录。限制：大视频一次性上传，弱网不能断点续传，适合小批量。

### 方式 3：微信小程序（不用苹果签名，7 天过期限制不存在）

源码在 `miniprogram/` 目录，使用服务端的 `POST /api/shortcut-upload`（multipart 表单）上传，功能：连接状态检测、一次最多选 20 个照片/视频、逐个上传并显示进度、失败重试、压缩图片开关、保存服务器地址/令牌设置。

准备：
1. 在 [微信公众平台](https://mp.weixin.qq.com/) 注册一个**个人主体**小程序（免费；需要邮箱和微信实名）。登录后台，在「开发管理 → 开发设置」里拿到 **AppID**。
2. 下载并安装 [微信开发者工具](https://developers.weixin.qq.com/miniprogram/dev/devtools/download.html)（Windows 稳定版）。
3. 打开开发者工具 →「导入项目」：目录选本项目的 `miniprogram`，AppID 填你的 AppID（只想先试试也可以不改 `project.config.json` 里的 `touristappid`，用测试号体验，但测试号不能上传代码）。导入后在右上角「详情 → 本地设置」里勾选 **不校验合法域名、web-view（业务域名）、TLS 版本以及 HTTPS 证书**，然后点「编译」即可在模拟器/真机预览。

在手机上使用（推荐体验版，不用提交审核）：
1. 开发者工具里点「预览」生成二维码，用微信扫码打开开发版；或点「上传」填版本号后，到微信公众平台「管理 → 版本管理」把刚上传的版本设为**体验版**，并在「成员管理」里把自己的微信号加为体验成员。
2. 在手机上打开小程序后，点右上角「…」→ **打开调试**（出现 vConsole 浮窗即成功），然后重新进入小程序。这样局域网 `http://` 地址才被允许访问（开发版/体验版可以通过「调试」绕过域名校验；正式版要求 HTTPS + 备案域名，个人局域网使用没必要走正式发布）。
3. 小程序里点右上角「设置」：服务器地址填 `http://电脑IP:8000`（和 App/网页用的是同一个地址），令牌按需填写 →「测试连接」→「保存」。
4. 回到首页点「＋ 选择照片 / 视频」从相册选择（最多 20 个）→ 点底部「开始上传」。上传时保持小程序在前台，锁屏/切到其他 App 可能导致上传暂停；大视频建议保持亮屏。
5. 文件由服务端自动命名（`IMG_...` / `VID_...`）保存到 `uploads/`，同名会自动加后缀。小程序走一次性整文件上传，失败可点条目上的「重试」。

> 补充：如果之后想给小程序配正式版（HTTPS 域名），服务端已经支持 HTTPS 反向代理，但需要自行准备域名和证书，本说明不展开。

## 三、构建未签名 ipa（三种方式）

### 方式 A：GitHub Actions（原方案）

1. 在 GitHub 新建一个**私有**仓库（例如 `photo-uploader`）。
2. 把本项目整个文件夹推上去（`git` 命令或 GitHub Desktop 均可）。注意 `.github/workflows/build-ipa.yml` 要一起上传，且 `App/Assets.xcassets` 等目录结构保持不变。
3. 打开仓库的 **Actions** 页面，工作流 `Build unsigned IPA` 会在推送时自动运行；也可以在 **Run workflow** 里手动触发。
4. 构建完成后进入该次运行，在页面底部 **Artifacts** 下载 `PhotoUploader-unsigned-ipa`，解压得到 `PhotoUploader-unsigned.ipa`。

说明：
- macOS runner 计费约为 Linux 的 10 倍，私有仓库每月免费额度 2000 分钟，大约能构建 10 次左右；仓库设为公开则免费。修改代码后按需触发即可。
- 工作流里 `CODE_SIGNING_ALLOWED=NO` 表示不签名，所以产物是未签名 ipa，需要本机签名后才能安装。

### 方式 B：Codemagic（不用 GitHub）

Codemagic 的免费个人计划每月有 250 分钟 macOS M2 构建时间（一次构建约 3～5 分钟，足够用很多次），且支持用 **任意 Git 仓库的 HTTPS/SSH 地址** 克隆代码（Gitee、GitLab、Bitbucket 等都可以）。

1. 在 [codemagic.io](https://codemagic.io/signup) 用邮箱注册（免费计划）。
2. 把本项目放到任意可克隆的 Git 仓库，例如 [Gitee](https://gitee.com/) 私有仓库；确认 `codemagic.yaml` 在仓库根目录（本项目已自带）。
3. 在 Codemagic 点 **Add application** → 选 **HTTPS/SSH** → 填仓库克隆地址；私有仓库填用户名 + 密码（或私人令牌）。
4. 添加后打开该应用，点 **Start new build**，workflow 选 `ios-unsigned`（Codemagic 会自动读取 `codemagic.yaml`）。
5. 构建完成后在 **Artifacts** 下载 `PhotoUploader-unsigned.ipa`，后续安装步骤同方式 A。

### 方式 C：借一台 Mac（最直接）

如果身边有 Mac（朋友/公司），在 Mac 上装 Xcode 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`），在项目目录运行 `xcodegen generate`，打开 `PhotoUploader.xcodeproj`，在 Signing & Capabilities 里选自己的个人 Team（免费 Apple ID 也可以），连上 iPhone 直接 Run，App 就装到手机上了。免费账号同样 7 天过期。

## 四、安装到 iPhone（Windows + 免费 Apple ID）

1. 在 Windows 上安装 [Sideloadly](https://sideloadly.io/)（或 AltStore）。
2. 安装苹果驱动：Microsoft Store 搜索 **Apple Devices**，或安装 iTunes。如果 Sideloadly 提示缺少驱动，就是这一步没装。
3. 用数据线连接 iPhone 和电脑，解锁手机并在弹窗中选“信任此电脑”。
4. 打开 Sideloadly：
   - **IPA**：选择 `PhotoUploader-unsigned.ipa`；
   - **Apple ID**：你的 Apple ID（免费账号即可）；
   - 点击 **Start**，按提示输入 Apple ID 密码。密码仅用于向 Apple 申请签名证书，不会保存到你的代码仓库。
5. 安装完成后，在手机上：**设置 → 通用 → VPN 与设备管理**，找到你的 Apple ID 下的开发者证书，点“信任”。
6. iOS 16 及以上需要在 **设置 → 隐私与安全性 → 开发者模式** 中打开开关并重启手机（如果暂时没有这个入口，先完成第 5 步再回来看）。
7. 免费 Apple ID 的限制：
   - 签名 **7 天后过期**，App 会无法打开；重新用 Sideloadly 安装同一个 ipa 即可（覆盖安装会保留 App 内的上传队列和缓存）。
   - 一个免费账号最多同时签名 3 个 App。
   - 到期前 App 仍可正常使用；过期后用 Sideloadly 重新签名即可。

> 不想要 Mac 的前提下，这是最省事的路线。如果以后有 Mac，也可以直接用 Xcode 免费个人团队签名运行。

## 五、App 使用

1. 首次打开，点右上角齿轮进入**设置**：
   - 服务器地址填 `http://电脑局域网IP:8000`（必须带 `http://`）；
   - 启用令牌的话填同样的令牌；
   - 点“测试连接”，显示“连接成功”即可保存。
2. 回到主界面，点底部 **选择照片或视频**，可一次选多个（最多 50 个）。照片和视频都支持；Live Photo 只上传静态图部分，视频不转码，原样上传（iPhone 通常为 `.mov` 或 `.mp4`）。
3. 队列行为：
   - “选择后自动开始上传”默认开启，选择后即刻开始；
   - 每个条目右侧按钮可暂停/继续/重试，左滑可删除；
   - 右上角菜单可“全部开始 / 全部暂停 / 清除已完成记录”；
   - 上传中切到后台或锁屏，后台 URLSession 会继续传；App 被系统挂起后再次打开会自动从服务器确认的偏移续传；
   - 弱网失败会指数退避自动重试（最长间隔 30 秒），也可手动点重试。
4. 首次选择照片时会弹出“本地网络”权限提示，必须允许，否则连不上电脑。
5. 默认“上传完成后删除本地缓存”开启。只删除 App 的内部缓存，不会删除相册原图。若你希望保留一份 App 内副本，可在设置里关闭它。

## 六、协议与实现要点

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/` | 网页上传页面（`web/index.html`，无需令牌） |
| GET | `/api/health` | 健康检查，返回 `{"ok": true}` |
| POST | `/api/uploads` | 创建或恢复会话，请求 `{id,fileName,mimeType,size,chunkSize}`，返回 `{id,fileName,size,received,completed}` |
| GET | `/api/uploads/<id>` | 查询状态 |
| PUT | `/api/uploads/<id>/chunks?offset=N` | 写入分片，请求体为原始字节；offset 与服务器不一致时返回 409 `{received}` |
| POST | `/api/uploads/<id>/complete` | 合并为最终文件，返回 `{fileName,size}`；未收齐返回 409 `{received}` |
| DELETE | `/api/uploads/<id>` | 删除会话及文件 |
| POST | `/api/shortcut-upload?name=可选` | 快捷指令/微信小程序直传；支持原始文件字节（快捷指令）和 `multipart/form-data` 文件字段（`wx.uploadFile`）；不传 name 时按 multipart 字段/文件名或文件头自动命名 |

- 除 `/api/health` 与网页静态文件外，启用 `--token` 时所有请求都需要 `X-Upload-Token` 请求头。
- 服务器在 `<dir>/.state/<id>.json` 记录已接收字节数，`<id>.part` 保存未完成的文件；启动时清理 7 天前已完成的上传记录（`--cleanup-days` 可调）。
- App 端分片默认 4 MB（设置中可选 1/2/4/8 MB）。切换分片大小只影响后续新的分片与新的上传。

## 七、常见问题

- **App 中显示“请先填写服务器地址”**：到设置里填地址并保存。
- **连接失败 / 401**：检查手机与电脑是否同 Wi-Fi、IP 是否变了（`ipconfig` 重新看一下）、防火墙、以及令牌是否一致。
- **“本地文件不存在”**：缓存被清理了（例如重新签名时卸载了 App）。该条记录无法续传，删除后重新选择即可。
- **App 过期打不开**：免费签名 7 天有效期到了，重新用 Sideloadly 安装。
- **网页打不开**：确认手机和电脑同一 Wi-Fi、服务端窗口还开着、地址是 `http://电脑IP:8000/`（注意是 http 不是 https）。快捷指令里 URL 同样必须是 http 开头。
- **网页里显示 401 / 访问令牌错误**：服务端启动时加了 `--token`，请在网页顶部填同样的令牌。
- **小程序“测试连接”失败 / 上传失败**：常见原因是没打开调试模式导致 `http://` 被拦截（见方式 3 第 2 步）；其次检查手机和电脑是否同一 Wi-Fi、服务器地址填的是电脑 IP（不是 `127.0.0.1`）、防火墙已放行 8000 端口。真机预览时如果请求报 `url not in domain list`，就是「不校验合法域名」/调试没开。
- **小程序上传到一半失败**：小程序上传是整文件一次性发送，网络波动会导致整条失败，点「重试」即可；大视频建议改用网页上传（支持续传）或原生 App。
- **中文文件名乱码**：只影响 Windows 命令行窗口的显示，实际文件名和 JSON 均为 UTF-8，正常。

## 八、本地测试服务端

需要 Python 3.8+，在项目根目录运行：

```powershell
python scripts\smoke_test_server.py
```

会用随机端口启动 `server/server.py`，验证健康检查、令牌校验、分片上传、409 冲突、断点续传、完成校验（sha256）、同名重命名、删除、网页页面、快捷指令直传以及微信小程序使用的 multipart/form-data 上传。

## 九、修改配置

- 改 App 名称、权限说明、Bundle ID：编辑 `project.yml` 的 `info.properties` 与 `settings.base.PRODUCT_BUNDLE_IDENTIFIER`，然后重新推送触发构建。
- 默认端口或目录：`start-server.bat` 中的 `--port 8000 --dir uploads`。
- 图标：重跑 `scripts/make_icon.py`（需要 Pillow）会重新生成 `App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`。
