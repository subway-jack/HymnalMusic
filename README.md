# 诗歌本 · Music 0.7.2

面向个人使用的原生 macOS 歌谱阅读与播放器。Apple Silicon，macOS 14+。

本机安装位置：`~/Applications/诗歌本 Music.app`。原版 `/Applications/诗歌本.app` 独立保留。

应用标志「展卷成歌」结合展开的歌本、旋律线与留白音符。可编辑母版、透明标志和 macOS 图标位于 [Assets/Brand](Assets/Brand/README.md)；`build.sh` 自动从 SVG 生成各尺寸并打包。单独更新图标可运行 `swift Scripts/build_brand.swift "$PWD"`。

## 从源码运行

仓库包含应用源码、资源自动化脚本、测试和图标，不包含曲库数据库、歌曲音频、歌谱、用户收藏、缓存和本机实验结果。构建应用不代表已安装曲库；首次使用需要本机原版「诗歌本」已下载数据，再运行 `python3 Scripts/import_local.py` 导入独立副本。

需要 Apple Silicon Mac、macOS 14+ 和 Xcode Command Line Tools。下载与音频处理还需要 Python、`curl_cffi`、`/opt/homebrew/bin/ffmpeg` 和 `ffprobe`。下载桥使用独立 Python 环境：

```sh
python3 -m venv "$HOME/Library/Application Support/HymnalMusic/engines/network"
"$HOME/Library/Application Support/HymnalMusic/engines/network/bin/python" -m pip install curl_cffi
python3 Scripts/import_local.py
zsh build.sh
```

`build.sh` 输出构建路径，应用可在 Finder 中从该位置打开；构建不会自动安装或覆盖已有应用。`zsh test.sh` 验证依赖已导入的本地曲库，需要先完成上述数据准备。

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
- 批量预取达到预算/容量时保存延期状态，保留已有缓存；应用日常播放仍使用自己的 LRU 回收策略。下载后完整解码校验，高码率来源可转 AAC 128 kbps。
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

详细字段契约、扩展方式和人工编辑规则见 [自动化接口](docs/automation.md)。默认全流程包含 metadata 和 covers；界面的封面/标签布局可在这些统一产物之上继续接入。

## 使用

- 点击歌名打开歌谱：缺少本地歌谱时自动下载当前歌曲的原版图片，完成后直接显示并缓存；点击播放按钮才下载音频。
- 列表可合并同名条目；阅读页的「歌谱版本」与「演唱版本」分别选择。试听其他演唱版本时保留当前歌谱。
- 同名只是候选关系，不证明歌词、旋律、调性或编排相同。不同录音的原唱/伴奏不会套用同一播放位置。
- 歌谱来源可以导入高清图片或 PDF；小羊诗歌可获取官网 PDF。官网谱可能采用不同记谱法，请和原始谱对照。
- 通过「导入当前版本音频」关联本地 MP3/M4A/WAV 等音频。导入过程保留音频原始字节。
- 设置中选择缓存容量（默认 1 GB），当前官网录音可标为「保留离线」。

## 音频与空间

- 本地音频直接交给 AVPlayer；公开官网音频通过单次 HTTPS 下载同时供播放和缓存使用。
- 下载桥仅在 127.0.0.1 的随机端口提供当前录音的随机私有路径，支持 HTTP Range。播放不会再等待整首下载、解码校验和转码完成。
- 下载完成后校验完整解码；高于 140 kbps 的来源可缓存为 AAC 128 kbps。它是有损压缩，设置可关闭；低码率或转码不合格的录音保留原文件。
- 相同官网 URL 复用同一缓存文件；内容相同的下载也使用内容哈希复用。不同版本分别记录，不按歌名擅自共用录音。
- 超过上限时回收最久未使用的可重新下载缓存。当前播放、离线保留、手动导入与原曲库不进入回收名单。修改容量本身不立即删除文件。
- 进度缓冲偏好为 8 秒，仍可能受网络条件影响；拖到尚未下载的区域需要等待数据。
- 容量上限仅针对 `AudioCache`，不包含原库、导入文件、歌谱、历史模型与当前下载临时文件。当前录音的临时原件在切换/退出后释放。

原版歌本可按明确录音 ID 使用诗歌本音源服务；小羊保留官网适配器。请求时生成新的时间参数，持久化索引只保存稳定录音 ID；相同录音跨歌本共用缓存。`Scripts/hymnal_service.py` 负责受限的 HTTPS 下载和服务发布的备用线路发现，复用现有下载、校验与渐进播放机制。`./automate.sh sources` 可随时重新诊断，结果保存为 `Automation/sources.json`。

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

默认签名构建产物位于 `~/Library/Application Support/HymnalMusic/Build/诗歌本 Music 0.7.2.app`，避免桌面同步服务在签名后追加 Finder 元数据。`HYMN_APP_OUTPUT` 可指定其他输出目录；构建不会自动替换已安装应用。

测试覆盖真实库检索、音频解码与静音播放、独立收藏、录音切换保留歌谱、缓存去重与回收、渐进 Range 读取、批处理恢复、元数据覆盖规则、原谱自动下载、整页适配及阅读配色。测试使用临时目录保存可写状态，不改写原版数据库；真实曲库测试需要本机已完成导入。
