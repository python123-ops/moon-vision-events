# 第三方来源与分发说明

Moon Vision Events 的原创代码采用 [Apache-2.0](LICENSE)。第三方库、模型和数据各自适用上游条款。仓库提供源码、示例和评测报告，不随仓库分发预训练权重、原始录像或数据集压缩包。

## MoonBit 网关

[moon.mod](moon.mod) 声明直接依赖。构建时由 MoonBit 包管理器解析这些库。

| 组件 | 用途 | 许可证与来源 |
| --- | --- | --- |
| MBMOT | 多目标跟踪和空间状态 | [MIT，© 2026 Ce Yun](https://github.com/python123-ops/mbmot/blob/v0.3.1/LICENSE) |
| MoonDetEval | COCO 标注解析与检测指标 | [Apache-2.0](https://github.com/python123-ops/moondeteval/tree/v0.2.2)。多边形栅格化部分改编自 COCO mask API，另见 [BSD-2-Clause 声明](https://github.com/python123-ops/moondeteval/blob/v0.2.2/THIRD_PARTY_NOTICES.md) |
| moonbit-community/sqlite3 | 事件存储和投递事务 | [MoonBit 绑定](https://github.com/moonbit-community/sqlite3.mbt)采用 Apache-2.0，所含 [SQLite 引擎](https://www.sqlite.org/copyright.html)由作者声明置于公有领域 |
| moonbitlang/async、moonbitlang/x | 异步文件、HTTP、网络和摘要计算 | [async](https://github.com/moonbitlang/async) 和 [x](https://github.com/moonbitlang/x) 均采用 Apache-2.0 |
| moonbitlang/core | 随编译器提供的标准库 | Apache-2.0，另见 [Core 的第三方声明](https://github.com/moonbitlang/core/blob/main/NOTICE) |

分发原生程序时，随包保留项目的 `LICENSE`、本说明和实际构建版本的上游声明。以下文件可在完成原生构建的环境中找到。

- `$MOON_HOME/lib/core/NOTICE`
- `.mooncakes/python123-ops/mbmot/LICENSE`
- `.mooncakes/python123-ops/moondeteval/THIRD_PARTY_NOTICES.md`

## 视频适配器和测试工具

[requirements.txt](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/requirements.txt) 固定 [PyAV](https://pypi.org/project/av/15.1.0/)（BSD-3-Clause）、[NumPy](https://github.com/numpy/numpy/blob/v2.2.6/LICENSE.txt)（BSD-3-Clause）和 [ONNX Runtime](https://github.com/microsoft/onnxruntime/blob/v1.22.1/LICENSE)（MIT）。使用 [Dockerfile](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/Dockerfile) 构建的运行镜像会安装这些包。分发镜像时还应保留基础镜像、各安装包及其捆绑组件的许可证和第三方声明。

合成短片通过 PyAV 调用 `libx264`。本地 RTSP 检查另用 [MediaMTX](https://github.com/bluenviron/mediamtx/blob/main/LICENSE)（MIT）和 FFmpeg。FFmpeg 的适用条款取决于编译选项和所含编解码器，分发相关库或程序前应按实际构建核对 [FFmpeg 许可说明](https://ffmpeg.org/legal.html)。工作台浏览器测试使用 [Playwright for Python](https://github.com/microsoft/playwright-python)（Apache-2.0）。

## 另行获取的模型、录像和数据

[下载脚本](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/scripts/fetch-demo.py)记录演示素材与模型的来源和文件摘要。工作台的合成演示无需下载这些素材。

- **模型**　[SSD-MobileNetV1-12 模型卡](https://huggingface.co/onnxmodelzoo/ssd_mobilenet_v1_12)标注 Apache-2.0。YOLOX-Tiny 和 YOLOX-S 的 ONNX 权重来自 [Megvii 的 0.1.1rc0 发布页](https://github.com/Megvii-BaseDetection/YOLOX/releases/tag/0.1.1rc0)。[YOLOX 源码许可证](https://github.com/Megvii-BaseDetection/YOLOX/blob/0.1.1rc0/LICENSE)为 Apache-2.0，使用权重时还需核对对应发布说明。
- **录像**　Wikimedia Commons 的 [Street traffic.webm](https://commons.wikimedia.org/wiki/File:Street_traffic.webm) 和 [Cars driving at night.webm](https://commons.wikimedia.org/wiki/File:Cars_driving_at_night.webm) 均署名 [Editor](https://www.youtube.com/user/Editor)，采用 [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/)。演示按时间采样，RTSP 测试对录像做缩放和转码。
- **GRAM-RTM**　[阿尔卡拉大学发布页](https://gram.web.uah.es/data/datasets/rtm/index.html)限定科研用途，图像仅用于测试和报告结果，禁止训练或调参。[区域过滤脚本](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/scripts/roi.py)参考开发包 `inROI.m` 的框中心判定规则。
- **UA-DETRAC**　[测试录像及标注的镜像](https://www.kaggle.com/datasets/bratjay/ua-detrac-orig)在 [Kaggle 元数据](https://www.kaggle.com/api/v1/datasets/view/bratjay/ua-detrac-orig)中将许可标为 `Unknown`。复测脚本读取本地归档。再分发或用于其他场景前需向权利人确认授权。
