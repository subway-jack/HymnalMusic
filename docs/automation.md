# 曲库自动化接口

`automate.sh` 是唯一入口。`Config/pipeline.json` 选择默认阶段，`plan` 展示配置而不执行，`--stages` 可临时选择阶段。

```sh
./automate.sh plan
./automate.sh sources
./automate.sh recordings --book 灵栖清泉
./automate.sh recordings --offline
./automate.sh run
./automate.sh metadata
./automate.sh metadata --offline
./automate.sh run --stages audio,scores
./automate.sh metadata --overrides /absolute/path/overrides.json
```

`metadata` 只处理元数据和封面；不会重新下载音频/歌谱。`--offline` 读取已缓存的网页与本地编辑文件。没有缓存的网页或封面会报告待补齐，不伪造完成。默认 `run` 顺序执行扫描、音频/歌谱、元数据、封面和报告。

`./automate.sh run --stages audio` 会核对小羊诗歌的歌曲 ID、歌本、编号与官网页面，匹配成功就复用已有的永久 MP3 链接。缺少所需原唱或伴奏链接时会重新解析。单曲补下载会保留其余歌曲的资源索引。链接失效时加 `--retry-errors` 可跳过音源索引，按常规网页缓存规则重新解析。

## 身份和数据层

歌曲版本使用 `song:<原库 Image.id>`；专辑使用来源限定的 `album:lamb:<product id>`。同名分组独立于实体身份。官方明确指出的歌曲到专辑关系可以共享封面，不能据同名自动关联。

`LibraryData/Metadata/` 包含：

| 文件 | 内容 |
| --- | --- |
| `manifest.json` | schema_version=1，entities 字典；每个实体有 fields、provenance、conflicts、missing，以及可选 cover |
| `tags.json` | 主题标签到实体身份的倒排索引 |
| `covers.json` | 确切来源到已校验的封面文件、内容哈希、尺寸、质量和预览图 |
| `review.json` | 缺失字段与有冲突字段的汇总 |
| `Covers/` | 内容哈希命名的图片和最大 512 像素预览，原图不修改 |

来源观察保存在 Automation/state.sqlite3 的 `metadata_observations` 表。相同输入哈希和提取器版本不重复替换观察。manifest 内容未变化时不改写文件。字段来源包括 provider、source、input_digest、extractor、confidence；当前自动提取只记录原页面明确提供的值。

原生读取接口为 `HymnDatabase.metadata(_:)` 和 `coverURL(_:)`。前者保留任意扩展字段，后者校验文件身份与内容哈希。应用启动时按歌曲 ID 读取 manifest，按明确的 `album_id` 和主题建立浏览列表，并把专辑名、主题和演唱者加入搜索。

## 字段与人工修订

当前支持 title、album/album_id/album_page、tags、artists、composers、lyricists、arrangers、translators、choirs、genres、languages、year、track_number、ccli、isrc、description、copyright、catalog_book/catalog_category/catalog_number。tag 是主题/分类数组；音频文件的 ID3 等嵌入标签暂不改写。

新增业务字段可以先用 `custom.tempo_bpm`、`custom.meter` 等命名，值可为 JSON 数据。字段命名与类型由 `validate_fields()` 校验；年份、标识符和列表不会靠不确定字符串猜测。

默认人工输入为 Automation/overrides.json，或通过 `--overrides` 指定。参考 `Config/metadata.overrides.example.json`；示例不会自动应用。实际输入形如：

```json
{
  "schema_version": 1,
  "entities": {
    "song:29800": {
      "tags": ["敬拜", "个人收藏"],
      "cover_file": "/absolute/path/cover.jpg",
      "custom.tempo_bpm": 72
    }
  }
}
```

人工来源优先级高于明确官方来源，官方高于原库字段。人工 tags 数组会替换自动 tags，包括用空数组清空。整个输入先校验，再一次更新人工层；非法输入保留上一次有效修订。输入文件缺失时保留既有人工作业。明确提交 `entities: {}` 才撤销人工层。文件路径相对编辑文件解析，封面复制后按内容哈希保存，不改写原图片。

## 扩展资源与来源

新增一种二进制资源：在 `resource_handlers()` 注册 `ResourceHandler(budget, extension, maximum, prepare, publish, reuse)`。prepare 做格式/内容校验；publish 原子发布并返回路径；reuse 依据明确来源复用。不要在 handler 里自行开另一套重试循环或按歌名合并。

新增元数据来源：

1. 实现 `collector(context)`，返回 `(issues, reused_count)`。context 包含 store、library、songs、resources、fetch_html、manual_path 等。
2. 调用 `store.observe(entity, provider, source, fields, input_digest, extractor)`。输入必须对应明确的歌曲版本或专辑；原始值和来源不能丢失。
3. 注册 `COLLECTORS[provider]` 和 `SOURCE_PRIORITIES[provider]`，并在配置的 metadata.sources 中启用。
4. 提取规则变更时升级 extractor；用隔离数据检查来源冲突、恢复和人工修订保护。

网络桥支持 w247.net，以及 `hymnal_service.py` 注册的诗歌本公开音源服务。赞美之泉、灵栖清泉的原唱和伴奏分别采用只读目录中的 gid/bid；请求按公开网页播放器协议生成实时参数，索引使用不含时效参数的稳定 URL。相同录音 ID 自然进入同一任务，不按同名猜测共用。

`recordings` 补查旧目录缺失的原唱 ID。`hymnal_recordings.py` 先读取公开 `/catalogue/bi?imageId=...`，按歌本、歌曲 ID、标题、编号、multiTag 检查当前身份，再用 `/music` 的 **imageId 请求头** 获取明确关联；同名不构成映射，已被上游改作其他歌曲的旧 ID 拒绝补入。响应和 MP3 开头探测逐份缓存到 `recording-responses/`；失败复跑仅补未完成项，默认有效期一天，`--refresh-recordings` 强制刷新，`--offline` 完全复用。默认并发 2、间隔 0.6 秒、最多 2,000 次逻辑查询/探测；实际 HTTP 重试另计。元数据共用 Network 的 64 MB 预算、时限、磁盘保留和重试。中断保留完整响应，复跑继续。

`recording-map.json` 是自动输入，`recording-report.json` 和 `recording-progress.json` 记录结果/进度；`recording-candidates.csv` 仅列出同名其他歌本的候选录音，须由用户在应用中选择，不写成原唱映射。`hymn_service` collector 已注册于 `COLLECTORS`、`SOURCE_PRIORITIES` 和默认配置。扩展字段 `custom.hymn_audio` 保存独立 schema、完整原库身份、每份关联录音的 ID/fileId/类型/演唱者及 HTTPS/MP3 探测结果；字段 provenance 保留接口、输入哈希和 extractor。不会将某一录音的演唱者写成该歌谱所有演唱的 artists。

原生层和批处理层只在原目录对应 ID 缺失、完整身份相同、选中 ID 确实在已验证关联列表中时采用补充映射。已有原目录 ID 和人工本地音频优先；原图不变。在线查询可在应用打开时进行，发布 manifest 会检测应用状态并延期；退出应用后用 `recordings --offline` 发布，无需重新查询。随后 `run --stages audio` 使用原有资源队列下载和完整解码，无须另一套下载任务。

完整解码失败时，只允许清理 MP3 最后一个不含 MPEG 同步字、与前一数据包连续且不超过 256 字节的非音频尾包。生成副本后必须再次完整解码，且时长差小于 0.05 秒；不截断音频帧、不修改下载原件。2026-10-26 的录音 109594 自动清理 42 字节后通过检查；测试同时拒绝把含 MPEG 帧头的截断音频作为尾部杂项删除。

`./automate.sh sources` 读取服务发布的 HTTPS 备用线路，并检查每个歌本一个有明确录音 ID 的样本，保存 `Automation/sources.json`。它检查响应、长度与 MP3 头，不等于完整播放验收。`--song-id` 可重复指定，只补采几个明确条目；省略时仍处理全量，并遵守原预算与断点。`Scripts/inspect_hymn_sources.py --latest-release --probe --output /absolute/report.json` 可自动比较已安装原版与官网公开版本的内置线路（HTTP Range 读取发布包，不安装、不启动原版）。

新增域名时需要实现对应的受限网络适配器与来源身份匹配。collector 使用统一的 `fetch_html`，封面使用统一资源任务；未接入来源保留缺失状态。

封面预算独立于音频：默认每次 32 MB，总量 128 MB；原图最大 10 MB。128 像素以下或宽高比异常的候选拒绝。512 像素以下保留 source_thumbnail 标记。专辑明确指定的 OG 图片可以使用，通用网站分享图不能使用。

## 验证

`zsh test.sh` 包括原有库/播放器、批处理和元数据测试；`Tests/BatchIntegration.swift` 在无窗口进程中验证真实应用模型能读取自动产物。实际运行收据和日志保存在 experiments；原版容器与导入数据库不被修改。
