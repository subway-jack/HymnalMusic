# 诗歌本 · 展卷成歌

展开的歌本是主体，左页三条曲线表示歌谱与旋律，右页留白形成一个音符。暖红色沿用应用的强调色，米白纸页保持小尺寸对比。Dock 版本使用圆角底板，独立标志没有底板。

- `Logo.svg`：唯一可编辑图形母版，透明底。
- `Logo.png` / `Logo-white.png`：红色、米白色透明标志，1024 像素。
- `Logo-white.svg`：由母版导出的米白色矢量标志。
- `BrandMark.png`：裁去外围留白的应用侧栏标志。
- `AppIcon.svg` / `AppIcon.png`：macOS 圆角底板版本，1024 像素，外围透明。
- `AppIcon.icns` / `AppIcon.iconset/`：16 至 1024 像素的标准 macOS 图标资源。
- `Preview.png`：明暗背景与小尺寸展示。
- `manifest.json`：配色、来源与导出文件哈希。

使用可编辑 SVG 与 AppKit 原生渲染绘制，无图像生成模型。修改 `Logo.svg` 后运行：

```sh
swift Scripts/build_brand.swift "$PWD"
```

`build.sh` 会自动生成并打包 ICNS 和侧栏标志；无需逐个维护尺寸。所有操作在后台完成。
