# 诗歌本 · Music

在 Mac、Windows、Android 和 iPhone 上找诗歌、听电台、读歌谱。可分别选择同名歌曲的谱和演唱，保存为常用搭配。

## 下载与安装

桌面安装包内置 342 本歌本的目录，共 145,139 条记录。打开后点「随便听听」就能开始选歌，音频和歌谱按需联网获取。[全部版本](https://github.com/subway-jack/HymnalMusic/releases)

- **macOS 0.12.3** 适用于 Apple Silicon 和 macOS 14 及以上版本。打开磁盘映像，将「诗歌本 Music」拖到「应用程序」。已有导入曲库的用户会优先使用本地数据。应用采用临时签名，尚未经过 Apple 公证。[下载 DMG](https://github.com/subway-jack/HymnalMusic/releases/latest/download/HymnalMusic-macOS-arm64.dmg)
- **Windows 0.1.2** 适用于 Windows 10 22H2 和 Windows 11 x64。双击安装，完成后可从桌面或开始菜单打开。安装程序会按需联网安装 Microsoft Edge WebView2 运行时。安装包尚未签名。[下载 EXE](https://github.com/subway-jack/HymnalMusic/releases/latest/download/HymnalMusic-Windows-x64-Setup.exe)
- **Android 0.3.2** 适用于 Android 8 及以上版本，需使用支持原生 dialog 元素的系统 WebView。[下载 APK 测试包](https://github.com/subway-jack/HymnalMusic/releases/latest/download/HymnalMusic-Android.apk)
- **iOS 0.3.2** 解压后打开 `Mobile/iOS/HymnalMusic.xcodeproj`，在 Signing & Capabilities 选择自己的 Team 和设备，运行到 iOS 16 及以上版本的设备。[下载 Xcode 工程](https://github.com/subway-jack/HymnalMusic/releases/latest/download/HymnalMusic-iOS.zip)

应用标志「展卷成歌」结合展开的歌本、旋律线与留白音符。可编辑母版、透明标志和 macOS 图标位于 [Assets/Brand](Assets/Brand/README.md)；`build.sh` 自动从 SVG 生成各尺寸并打包。单独更新图标可运行 `swift Scripts/build_brand.swift "$PWD"`。

## 自动更新

首次使用请安装上面的版本。下载链接随 GitHub 最新正式版更新。

- Mac 通过 Sparkle 每天检查一次，默认在后台下载并于退出时安装。可在「设置」底部调整，也可从应用菜单选「检查更新」。
- Windows 通过 WinSparkle 每天检查一次，发现新版后提示安装。点右上角「•••」可以手动检查、切换自动检查或打开 GitHub。
- 手机上每天首次打开时检查，发现新版时在「•••」显示红点。点开可下载安卓 APK 或 iOS 工程。安卓由系统确认安装，iOS 需重新在 Xcode 中签名运行。

## 从源码运行

源码构建需要本地曲库。请先在 Mac 的原版「诗歌本」下载数据，再运行 `python3 Scripts/import_local.py` 导入独立副本。Mac 安装包内置的只读目录与导入副本共用同一个曲目 ID 体系。离线歌词来自导入副本。

Mac 构建需要 Apple Silicon、macOS 14+ 和 Xcode Command Line Tools。默认可用系统网络和音频框架下载并校验原音频。渐进播放可选装 Python 下载桥，AAC 转码需在 `/opt/homebrew/bin` 安装 `ffmpeg` 和 `ffprobe`。

```sh
python3 -m venv "$HOME/Library/Application Support/HymnalMusic/engines/network"
"$HOME/Library/Application Support/HymnalMusic/engines/network/bin/python" -m pip install curl_cffi
python3 Scripts/import_local.py
zsh build.sh
```

`build.sh` 输出构建路径，应用可在 Finder 中从该位置打开；构建不会自动安装或覆盖已有应用。`zsh test.sh` 验证依赖已导入的本地曲库，需要先完成上述数据准备。

### 制作桌面安装包

在已导入曲库的 Mac 上准备 ImageMagick 和 ICU 的 `uconv`。安装包输出到 `dist/`。

- 执行 `zsh Scripts/package_mac.sh` 导出原生曲目索引、打包应用并校验 DMG。
- 安装 Mono 和 NSIS 3 后，依次执行 `python3 Mobile/prepare.py`、`python3 Windows/build.py` 生成 Windows 安装程序。构建时会下载并校验 WebView2 SDK 和微软的运行时引导程序。Windows 版按录音 ID 复用缓存，自动回收上限为 100 MB，用户资料保存在 `%LOCALAPPDATA%\HymnalMusic`。

### 发布更新

在同一份源码下生成两个桌面安装包、手机资源和 Debug APK。目录 `dist/` 顶层只放当前版本的 DMG 与 EXE。增加 Mac 构建号和各平台版本号后，用 OpenSSL 3 和 `/usr/bin/python3 Scripts/prepare_release.py` 生成 `dist/v<Mac 版本>/`，将其中所有文件一起上传至同名 GitHub Release，再设为 Latest。

桌面更新使用 Ed25519 验签。`Config/updates-public-key.txt` 是随应用分发的公钥。发布时使用本机匹配的签名私钥，可通过 `--key` 指定文件。`macOS.xml`、`Windows.xml` 与 `mobile.json` 是客户端读取的固定入口，桌面包的下载地址绑定到对应发布标签。

## 自动批处理

统一入口会扫描歌本、建立版本候选、解析公开官网目录、批量校验和获取音频/PDF、提取元数据和封面，并写入独立缓存与版本化索引。

```sh
# 在源码目录运行
./automate.sh
```

默认处理小羊诗歌、赞美之泉、灵栖清泉的全部 3,048 条记录。小羊通过官网唯一标题匹配；其他歌本有原库录音 ID 时直接使用诗歌本原服务。赞美之泉和灵栖的旧目录共有 1,995 条带原唱 ID（363 + 1,632）；灵栖另 950 条用 `recordings` 查询原版关联录音后补充。这些是目录记录数量，不代表逐首播放验收。同名不确定项进入报告。已有歌词只计算文本指纹辅助辨别版本，没有识别和时间轴对齐。

- 已完成任务持久化到 SQLite；重复运行自动复用已有文件，失败任务保存原因、重试次数和退避时间。恢复粒度为完整文件；中断的那份文件重新下载。
- 音频按确切来源 URL 和内容哈希复用，歌谱与录音分别处理。新增版本关联到既有音源时，无须再次下载同一录音。
- 默认并发 2、官网请求间隔至少 0.6 秒；每次音频下载预算 512 MB，歌谱 64 MB，网页 64 MB。音频缓存总容量沿用应用设置，未设置时 1 GB；磁盘至少保留 2 GB 空闲。
- 音频任务优先；连接最多等待 8 秒，单次请求最多约 53 秒，网络失败自动重试一次，仍失败则记录为错误并按退避时间留待后续运行。报告自动记录传输与校验耗时，这些数值不是播放器起播延迟。
- 批量预取达到预算或容量时保存延期状态，保留已有缓存。高码率音频按应用的「新下载音质」设置处理，可用 `--aac-kbps 96`、`--aac-kbps 128` 或 `--no-compress` 指定本次音质。用 `./automate.sh plan` 查看生效的码率与缓存上限。
- 自动化写入前检测诗歌本 Music 的运行状态。应用运行时保存报告并延期发布，退出应用后重跑。脚本不操作应用窗口。
- 原版容器和导入数据库保持只读；原图、手动导入和离线保留内容受保护。官网 PDF 作为可选谱保存，PDF 本身不保证内容清晰度或原简谱排版一致。
- `Config/pipeline.json` 控制默认阶段及封面预算。音频、歌谱、封面使用同一任务队列；不同类型注册各自的校验和发布函数。元数据来源以 collector 注册，共用字段校验、来源记录和人工覆盖规则。

其他命令：

```sh
./automate.sh status                      # 运行中也可查任务进度
./automate.sh plan                        # 展示阶段和配置，不执行
./automate.sh sources                     # 自动发现线路、检测两个歌本的真实 MP3 响应
./automate.sh recordings --book 灵栖清泉    # 补查缺失 ID 的原版关联录音，并检查 MP3 响应
./automate.sh recordings --offline         # 复用缓存，发布或核对关联映射
./automate.sh recordings --refresh-recordings # 刷新目录、关联关系和音频探测
./automate.sh metadata                    # 只处理元数据和封面
./automate.sh metadata --offline          # 使用已有网页缓存和本地导入
./automate.sh run --stages audio,scores   # 只处理指定阶段
./automate.sh scan                        # 只扫描本地
./automate.sh scan --all-books            # 扫描数据库中全部歌本
./automate.sh run --download-budget-mb 128
./automate.sh run --include-backing       # 同时获取伴奏
./automate.sh run --retry-errors          # 立即重试错误任务
./automate.sh run --stages audio --song-id 29378 --song-id 86516
./automate.sh scan --enhance-images       # 批量生成轻度增强副本，原谱保留
```

结果位于 `~/Library/Application Support/HymnalMusic/Automation/`：`REPORT.md` 总览、`latest.json` 任务明细、`catalog.json` 资源映射、`versions.json` 版本候选、`score-quality.json` 图片/PDF 检查、`missing.csv` 缺失清单。`storage.json` 分别统计缓存、原资源、手动导入、引擎和历史实验的占用；APFS 克隆共享会使分配块统计与真实新增磁盘占用不同。显示增强副本单独放在 `enhanced/`，可人工对照；它们不恢复缺失的音符细节。

执行需要本机已有的下载桥 Python/curl_cffi、Swift 编译工具、ffmpeg/ffprobe。主自动化流程不下载或调用识谱、图像生成模型。退出码 0 表示本轮处理正常，2 表示有错误、预算延期或运行状态限制；缺失与不支持资源在报告中单独列明。

### 封面、标签和其他 metadata

自动生成的数据放在 `LibraryData/Metadata/`。`manifest.json` 按歌曲版本和明确专辑身份保存字段、来源、输入哈希及冲突；`tags.json` 是主题标签索引，`review.json` 汇总缺失字段，`Covers/` 按内容哈希复用封面原件和预览。

当前支持原库基础字段与小羊官网的专辑、主题标签、词曲作者、主唱、编曲、CCLI、ISRC 等。只使用歌曲明确关联的专辑封面，不拿通用网站分享图充数。官网现有原件 240×240，保存真实尺寸并标注低分辨率；没有用放大替代高清来源。

人工修订通过 `Automation/overrides.json` 或 `--overrides` 输入，优先级高于自动来源。参考 `Config/metadata.overrides.example.json`；示例不会自动导入。新的业务字段可使用 `custom.<name>`，新来源通过 collector 注册，无需另建下载/重试脚本。这里的 tag 是主题分类；原音频文件的嵌入标签暂不改写。

从侧栏「专辑与主题」浏览已有封面和主题，点入后可读谱或连续播放。搜索支持简繁体专辑名、主题和演唱者，优先列出这些匹配项，再合并歌名、歌本、编号和拼音首字母结果，按歌曲 ID 去重。没有可用封面时沿用歌本图。详细字段和人工编辑规则见 [自动化接口](docs/automation.md)。

## 使用

- 点击歌名打开歌谱，缺少本地歌谱时自动下载当前歌曲的原版图片，完成后直接显示并缓存。音频在播放和下一首预加载时按需获取。
- 搜索可输入拼音首字母，如 `ylmz`。点列表的版本数、更多菜单中的「选歌谱与演唱版本…」或阅读页的「同名版本」，按歌本、编号、调号或演唱者筛选。列表中的数字统计当前结果，版本面板会从全目录查找。
- 歌名末尾明确标注的「（D调）」「（F原调）」等会作为候选展示。切谱时音乐继续播放，切换演唱或伴奏时保留所选谱，新录音从头开始。合并显示时，按列表播放也只排入显示的版本。
- 同名只是候选关系，不证明歌词、旋律、调性或编排相同。不同录音的原唱/伴奏不会套用同一播放位置。
- 歌谱来源可以导入高清图片或 PDF；小羊诗歌可获取官网 PDF。官网谱可能采用不同记谱法，请和原始谱对照。
- 通过「导入当前版本音频」关联本地 MP3/M4A/WAV 等音频。导入过程保留音频原始字节。
- 设置中选择缓存容量（默认 1 GB），当前官网录音可标为「保留离线」。

## 手机测试版 0.3.2

在已导入曲库的仓库根目录运行 `python3 Mobile/prepare.py`，需 ImageMagick 和 ICU 的 `uconv`。该命令生成 `output/Mobile/Web`、图标、歌本覆盖表 `coverage.csv` 和统计 `coverage.json`。包内包含目录、已有的专题、封面、明确关联的音源和可选的推荐索引。音频和歌谱按需获取，收听记录和喜爱按设备保存。覆盖表中的歌词数量统计 Mac 源库按曲目 ID 匹配的歌词。

- Android 使用 SDK 34、JDK 17 和 Gradle 8.9。运行 `gradle -p Mobile/Android clean assembleDebug`，测试包位于 `Mobile/Android/build/outputs/apk/debug/HymnalMusic-debug.apk`。Android 8 以上需要支持原生 dialog 元素的新版系统 WebView。
- iOS 16 及以上用 Xcode 打开 `Mobile/iOS/HymnalMusic.xcodeproj`，在 Signing & Capabilities 选择自己的 Team 和设备。个人测试包可保留 Debug 配置。Release 图标编译需要 Xcode 对应的模拟器运行时。iOS 直接播放官网 MP3，原服务音频下载到按录音 ID 复用的缓存，上限 100 MB。
- 手机点击「随便听听」开始连播，在「歌本」浏览专辑、主题和歌本。点曲目旁的版本数可选谱或试听。看谱时点「返回」再选演唱或伴奏，会回到刚才的谱。歌谱和当前演唱的歌本与编号分行显示。

## 推荐与待播列表

- Mac 和手机均可在「现在聆听」点「私人电台」，或选「晨更祷告」「安静敬拜」「疲惫时」「感恩赞美」「睡前安静」。场景按歌名和已有主题匹配，词表在 `Config/listening-scenes.json`。首次推荐会从有候选的常用歌本中随机选一本开场，联网模式下每批尽量留两个位置给其他歌本。
- 「为你推荐」滑到底部会自动加载下一批，也可以点「换一批」重新浏览。选歌优先避开已推荐和近期听过的歌，识别同名版本和跨歌本共用的录音。推荐记录保存在本机，重启后继续生效。候选轮完后，优先补入较早推荐过的歌曲。
- 「随便听听」「为你推荐」和电台在待播剩 4 首时开始补歌。选歌会参考喜爱、听完和近期收听记录，暂时避开开头就跳过的曲目。「结束电台」会保留已有队列。
- 手机会为系统播放器准备最多 240 首备用曲目的信息，音频按需获取。界面被系统挂起且待播耗尽时，播放器从备用曲目中续播，轮完后重新打乱顺序。界面恢复后继续按收听反馈推荐。
- 选好谱和演唱或伴奏，在看谱页点「记住搭配」。下次从首页「我的常用版本」直接打开，或从搜索结果进入。试听其他录音后可重新保存。在看谱页点「取消常用」或从首页移除。搭配只关联手选的两个条目，按本机保存。
- 播放进入最后三分之一且剩余时间在 25 秒内时，准备下一首。Mac 在「设置」中可关闭预加载，单曲循环和本地队列会跳过预加载。Android 在非计费网络上预备播放器。iOS 预取原服务音频或读取官网 MP3 时长，遇到系统标记的高费用网络或低数据模式会跳过预加载。

### Mac 播放操作

- 在「现在聆听」页点「随便听听」，或在应用内按 ⌘ + 回车。先从这批推荐里随机选一首，优先用本地录音，接着按待播列表连播。有其他选择时，再点一次会换首歌。「只听本地」同样生效。
- 「现在聆听」展示前 6 首推荐。打开「为你推荐」（⌘4）可向下浏览更多歌曲和推荐理由。点「无限连播」从第一首开始，点任意一首从该位置开始。这里也能换一批、隐藏歌曲或恢复推荐。
- 点歌曲旁的「…」可选「相似连播」「下一首播放」或「加入队尾」。从正在播放的原唱开启相似连播会接着当前位置播放。待播列表按实际顺序显示，支持移除歌曲和切换随机播放。
- 「最近播放」（⌘5）按实际收听排序。每次播放累计听满 10 秒或全曲的 75% 即记一次，暂停、缓冲和跳过的时间不计入。播放记录保留最近 100 次，列表按歌曲去重。记录和隐藏偏好按曲库路径分别保存在本机。
- 联网推荐从常用歌本、已有本地录音、喜爱和听过的曲目出发，继续从其他有演唱音源的歌本选歌。若剩余新歌集中在一本歌本里，同一批可从这本歌本选多首。相似连播会考虑起始歌曲所在的歌本。浏览和换一批只读本地资料，播放时优先使用本地录音。「只听本地」限制新开的推荐和相似连播队列。关闭自动下载后，此限制自动生效。

Mac 用 Swift 在本机构建个人偏好和词频索引。歌名、歌本分类、明确的专辑关系、演唱者、主题和按歌曲 ID 绑定的歌词构成加权 TF-IDF 向量，余弦相似度衡量与起始歌曲或个人偏好的相关性。个人偏好参考喜爱、收听次数和时间顺序。选歌时用最大边际相关性（MMR）减少过于相近的结果，并对近期听过的歌曲降权。算法实现参考 [Recommenders](https://github.com/recommenders-team/recommenders/blob/main/recommenders/models/tfidf/tfidf_utils.py)、[implicit](https://github.com/benfred/implicit/blob/main/implicit/nearest_neighbours.py) 和 [LangChain](https://github.com/langchain-ai/langchain/blob/master/libs/core/langchain_core/vectorstores/utils.py)。

### 跨专辑评测与语义推荐

可选的离线脚本用中文 BGE 和字符 TF-IDF 各自检索相似曲目，再用倒数排名融合（RRF）生成候选。只使用歌名和有对应 ID 的歌词。训练和测试按专辑分开，评测时排除同名或同录音 ID 的候选，按官网主题的重合度评估前五名，按预测的前三个主题计算精确率。预测结果只用于评测，界面仍显示已收录的主题标签。

1. 安装 Python 依赖 `numpy scipy scikit-learn onnxruntime tokenizers` 和 ICU 的 `uconv`。将固定版本的 `onnx/model_quantized.onnx` 和 `tokenizer.json` 放在 `models/hymnal-bge-small-zh/` 下，脚本会核对 SHA-256。[模型文件](https://huggingface.co/Xenova/bge-small-zh-v1.5/tree/75c43b069aac4d136ba6bc1122f995fedcfd2781)
2. 运行 `python3 Scripts/hymnal_recommendation_bench.py --neighbors rrf`。结果位于 `output/Benchmarks/recommendations.json`，相似曲目索引为同目录的 `neighbors.json`。
3. 再运行 `zsh build.sh` 或 `python3 Mobile/prepare.py` 后构建相应应用。应用只打包索引，按曲目 ID、歌本、编号、变体和标题复核候选。模型留在构建机上。

## 音频与空间

- 本地音频直接交给 AVPlayer；公开官网音频通过单次 HTTPS 下载同时供播放和缓存使用。
- 下载桥通过 127.0.0.1 上的随机端口和私有路径提供当前录音，支持 HTTP Range。播放器根据文件头识别 MP3 和 M4A。已知大小的 MP3 可在播放时同步校验和转码，M4A 在下载完成后校验和处理。播放器显示下载进度和平均速度。缓存只在整首传完并校验通过后写入，流式处理失败时用完整文件重试。
- 在「设置」的「音频下载与空间」中选择标准 AAC 128 kbps（默认）、节省空间 AAC 96 kbps 或原始音质。AAC 为有损压缩，只处理新下载且码率比目标高出 12 kbps 以上的音频。校验解码、时长和大小后才采用较小的转码文件。
- 相同官网 URL 复用同一缓存文件；内容相同的下载也使用内容哈希复用。不同版本分别记录，不按歌名擅自共用录音。
- 自动音频缓存上限可选 100 MB 至 5 GB，默认 1 GB。新下载超限时优先回收最久未使用的缓存。调低上限后可选「清理至上限」回收超出的部分，也可用「清理全部缓存」移除全部可回收音频。确认前会显示文件数、释放容量和预计剩余容量。确认时再次检查当前播放和离线保留标记，共享文件只计一次。手动导入与原曲库独立存放。
- 在线播放缓冲偏好为 2 秒。重复点播同一首正在下载的录音会复用任务。渐进播放中断时最多自动重试两次，有强 ETag 且服务支持 Range 时从断点续传，否则重取并逐字节核对已下载的前缀。切歌会取消旧任务。
- 容量上限仅针对 `AudioCache`，不包含原库、导入文件、歌谱、历史模型与当前下载临时文件。当前录音的临时原件在切换/退出后释放。

原版歌本按明确的录音 ID 请求诗歌本音源。主线路连接失败时会尝试备用 HTTPS 线路，每次请求都生成新的时间参数。缓存按稳定的录音标识复用，同一录音跨歌本、跨线路共用文件。Mac 下载桥在两条线路都失败后，通过 `Scripts/hymnal_service.py` 刷新服务发布的线路列表。换线下载成功后，接下来的 15 分钟会优先使用该线路。音频和歌谱分别记录。小羊诗歌的官网 MP3 链接失效时，Mac 会重新读取歌曲页，找到新链接后重试。官网查不到所选版本时，Mac 会尝试曲库中该版本对应的原唱或伴奏 ID。`./automate.sh sources` 可随时重新诊断，结果保存为 `Automation/sources.json`。

`./automate.sh recordings` 先核对在线目录中的歌本、歌曲 ID、标题、编号和版本，再查原服务关联录音，并进行 TLS/MP3 开头检查。结果通过 `hymn_service` 元数据 collector 发布到 `custom.hymn_audio`，原数据库保持只读；原有默认录音优先。多个关联演唱保留各自 ID 和演唱者，默认使用服务目录选中的可读取录音，否则使用第一份可读取关联录音。原服务也没有录音的条目继续列出缺失；同名其他歌本仅写入 `recording-candidates.csv` 供选择，不自动映射。应用“演唱版本”会标出本地、可下载和暂无音源，切换演唱保留当前歌谱。

## 歌谱

打开歌谱默认整页适配窗口，可切换「适合宽度」或按适配尺寸放大。多页 PDF 按页完整显示，下方按钮翻页；原色模式保持 PDF 矢量绘制。

缺谱时按当前曲库歌曲 ID 从诗歌本原服务自动获取图片，不按歌名选择其他版本。下载中显示状态；网络失败停止自动重试并提供「重新下载」，切歌取消旧任务。原谱使用 `LocalAssets/assets.json` 中的 `original-<歌曲ID>` 独立索引，保留已有导入图片/PDF；文件按内容哈希复用，损坏副本会被拒绝并可重新获取。原版容器和导入数据库不改写。

同一图片下载适配器也用于自动化队列，可用 `./automate.sh run --stages scores` 批量补齐默认三个歌本，或加 `--all-books --song-id <ID>` 定点处理其他歌本。沿用现有预算、校验、退避和复跑机制；脚本发布前仍需退出应用。小羊官网 PDF 继续作为可选来源保留在更多菜单。

「歌谱」选择具体歌本、编号及原谱/导入谱，只显示本地实际存在的图片或 PDF；「演唱 / 伴奏」显示当前录音并提供独立切换，保留正在看的歌谱，同一录音 ID 去重。缺少本地资源和下载入口的条目不显示；只有一个当前版本时显示名称，避免空切换。导入与可用的官网 PDF 下载移至右侧更多菜单。

调色板按钮提供原色、米纸、夜读及自选颜色。图片按连续明暗映射到纸色与字色，保留笔画和灰阶边缘，不识别、替换或重新绘制音符；透明底先按白纸处理。配色只在显示时生成，随时切回原色，原图和 PDF 字节保持不变。彩色批注会一起映射到所选字色，查看其原色时选择「原色」。PDF 的配色预览按当前显示尺寸绘制，原 PDF 保持矢量文件。纸色与字色也用于完整歌词阅读，设置与独立浏览状态一起保存。

图片还提供可关闭的 Lanczos 缩放及轻度锐化；这只能改善显示，不恢复原图已经丢失的音符细节。

本版应用不运行歌词识别、转写模型或歌词时间轴对齐。

## 数据

```
~/Library/Application Support/HymnalMusic/
  LibraryData/
    db/                      # 原库的只读导入副本
    诗歌本/                   # 已导入的本地原谱和音频
    AudioCache/tracks.json    # 可回收官网音频缓存与来源
    LocalAssets/assets.json  # 原服务歌谱图片、手动导入和官网 PDF
    Metadata/manifest.json   # 自动元数据、来源与冲突
    Metadata/Covers/         # 已验证封面和预览
  Automation/                # 任务、报告、人工编辑与网页缓存
  library.json               # 独立收藏、浏览历史与阅读配色
  network/                   # HTTPS DNS 缓存
  resolved.json              # 官网音源解析缓存
  engines/network/           # 现有 Python + curl_cffi 下载桥
```

新版不改写原版容器数据库。通过原版下载新资源后可运行 `Scripts/import_local.py` 重新导入。

## 构建与验证

```sh
zsh build.sh
zsh test.sh
```

使用 Xcode Command Line Tools、SwiftUI、PDFKit、AVFoundation、Core Image 和系统 SQLite。音频校验/转码使用 `/opt/homebrew/bin/ffmpeg` 与 `ffprobe`。本机临时签名。

默认签名构建产物位于 `~/Library/Application Support/HymnalMusic/Build/诗歌本 Music 0.12.3.app`，避免桌面同步服务在签名后追加 Finder 元数据。`HYMN_APP_OUTPUT` 可指定其他输出目录。构建的应用独立存放。

测试覆盖真实库检索、音频解码与静音播放、独立收藏、常用搭配恢复、场景筛选、电台补歌、预加载请求复用、缓存去重与回收、渐进 Range 读取、批处理恢复、元数据覆盖规则、原谱自动下载、整页适配及阅读配色。测试使用临时目录保存可写状态，原版数据库只读。真实曲库测试需要本机已完成导入。
