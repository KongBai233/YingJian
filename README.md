<div align="center">

# 影简 · YingJian

**为 Apple 芯片 Mac 打造的中文照片编辑器**

离线调色与人像精修 · 中文指令 · 生成式修图 · 批量导出

[![版本](https://img.shields.io/badge/v0.6.1-Preview-8066CC?style=flat-square&logo=github&logoColor=white)](https://github.com/KongBai233/YingJian/releases/tag/v0.6.1)
![macOS](https://img.shields.io/badge/macOS-13%2B-363746?style=flat-square&logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-arm64-167D80?style=flat-square)
![Swift](https://img.shields.io/badge/Swift-WebKit-CE542F?style=flat-square&logo=swift&logoColor=white)

[![下载影简 macOS 版](https://img.shields.io/badge/Download_for_Mac-ZIP_1.21_MB-6650B7?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/KongBai233/YingJian/releases/download/v0.6.1/YingJian-0.6.1-macOS-arm64.zip)

**[直接下载 Mac 试用版](https://github.com/KongBai233/YingJian/releases/download/v0.6.1/YingJian-0.6.1-macOS-arm64.zip)**　·　[更新日志与校验值](https://github.com/KongBai233/YingJian/releases/tag/v0.6.1)　·　[反馈问题](https://github.com/KongBai233/YingJian/issues)

[快速开始](#快速开始)　·　[工作台](#工作台)　·　[生成式修图](#生成式修图)　·　[隐私与验证](#隐私与验证)　·　[本机构建](#本机构建)

</div>

![影简工作台，左侧选择工具，中央查看画面，右侧调整文字水印，底部切换照片](docs/workbench.png)

*工作台界面示例 · 使用合成测试图，右侧正在设置导出水印。*

## 快速开始

1. **安装**　下载上方 ZIP，解压后将 `影简-Stage6B2.app` 拖入「应用程序」。使用预编译版无需安装 Xcode。
2. **试一次本机修图**　点「打开照片」，在左侧「AI指令」输入 `全图亮度设为25`，选择「用本地规则」，查看预览。
3. **对比并保存**　点「对比」，左右拖动白线查看差异。满意后应用调整，从右上角「导出」保存副本。按 **⌘Z** 可撤销。

> **运行要求**　Apple 芯片 Mac，macOS 13 或更高版本。0.6.1（build 12）为预发布版，采用本机临时签名，未经 Apple 公证。若系统拦截，请先核对[下载来源与 SHA-256](https://github.com/KongBai233/YingJian/releases/tag/v0.6.1)。

## 工作台

| 任务 | 从哪里开始 | 可以做什么 |
| --- | --- | --- |
| 挑选照片 | 底部照片栏 | 评级、标记、筛选待处理照片 |
| 调整光色 | 快修、调色、专业 | 修改亮度和色彩，用对比线检查变化 |
| 局部修饰 | 人像、图层 | 调整人像，检查图层合成效果 |
| 补齐画幅 | 扩图 | 离线使用镜像或纯色填充 |
| 交付成片 | 水印、导出、打印 | 添加文字或图片水印，批量导出 JPEG、PNG、16 位 TIFF 或 8 位 PSD，排版输出 PDF |

## 生成式修图

想保留原构图，只把画布向上延伸？在「生成式扩图」里把上边设为 **25%**，其余三边设为 **0**。在「画面要求」里写下「延续天空的颜色与云层，不增加建筑」，生成预览后检查新旧画面的衔接。

### 接入图像服务

1. 在顶部「AI 接入中心」退出离线模式，添加图像档案。支持 Agnes Image 2.5 Flash、OpenAI GPT Image 和 Gemini Image 接口。
2. 在「图像生成路由」中为要用的任务选择档案，点「保存图像路由」。每项任务可以使用不同模型。
3. 在左侧「生成式」选择任务、标出范围，点「生成预览」。核对接收方及发送内容后再同意。图像服务可能收费。

| 想做什么 | 在「生成式」中选择 | 如何开始 |
| --- | --- | --- |
| 横图改竖构图，补足画面边缘 | 生成式扩图 | 设置需要扩展的边缘，描述希望延续的景物 |
| 移除画面中的杂物 | 选区消除 | 拖出编辑区，必要时补充要移除的内容 |
| 试穿另一件衣服 | 参考图换装 | 选择衣物区域并添加服装参考图 |
| 保留主体，更换场景 | 背景生成 | 确认主体保护范围，描述新背景 |

**参考图会整张发送。** 换装需选择 JPEG 或 PNG，提交后再次生成需重新选择。背景生成可以圈选背景，整幅生成时需要先标出主体保护区。

### 中文指令与图像生成有什么区别？

中文指令可用本地规则、本机模型或兼容文字服务生成调整步骤。配置文字模型不会自动启用图像生成。CLI 目前支持检测和手动定位，尚不能复用登录状态修图。

## 隐私与验证

- 每次启动默认离线。图像请求由原生窗口逐次确认，发送前清除照片元数据。本机代理仍可能转发请求。
- 保护区在本机合成时生效，**不能用来遮挡不想上传的内容**。发送之前请检查照片及参考图。
- 放弃预览不会改动当前照片。确认应用后只新增一条记录，可一步撤销。请求超时后先核对服务商用量，避免重复付费。
- 图像接口使用本机模拟服务与合成图验证。真实商业服务的生成效果与扣费、实体相机、打印机及 macOS 13 实机兼容性仍需验证。

## 本机构建

需要 macOS 13 或更高版本、Xcode 命令行工具和 macOS SDK。在仓库根目录运行以下命令。

```bash
bash app/build.sh
open "build/影简-Stage6B2.app"
```

默认构建使用本机临时签名，未经过 Apple 公证。仓库提供完整工作台构建，内部测试用的 `--native-only` 模式依赖未随源码提供的测试文件。

工作台使用 Swift 与 WebKit 构建。[原生代码](app/native)负责文件、图像和服务请求，[编辑界面](app/web)负责画布交互与参数调整。提交问题时请勿附上密钥或私人照片。
