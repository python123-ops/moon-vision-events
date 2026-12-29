# Moon Vision Events

[验收与复现](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/ACCEPTANCE.md) · [逐机位检查](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CAMERA-AUDIT.md) · [录像复测](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md) · [Mooncakes 稳定包](https://mooncakes.io/docs/python123-ops/moon-vision-events) · [稳定版示例](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/PACKAGE.md)

固定机位视觉事件网关。将 RTSP、录像或已有检测框转为车辆越线和区域占用数据。事件可以按录像时间复核，通过 Webhook 投递，并用于评估检测模型或规则的改动。

MoonBit 负责输入验证、流生命周期、MBMOT 跟踪、有限线段确认、时段占用、SQLite 持久化、投递重试和回归评测。Python 适配器用 PyAV 解码、ONNX Runtime CPU 推理。换用第三方检测器时可直接提交 DetectionFrame v1。

**[v0.4.0](https://github.com/python123-ops/moon-vision-events/releases/tag/v0.4.0)** 支持配置 1–18。[配置 18](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#配置-18-的起步确认与侧边误计)缩短排队车辆的越线确认等待，并过滤部分画面侧边裁切引起的误计。工作台「机位验收」可复核缺测、漏计和确认超时。使用 [`check-rollout --max-p95-ms`](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CAMERA-AUDIT.md#按计数线检查确认延迟) 可设定统一的确认时限，按录像片段和计数线分别检查。从 Mooncakes 安装库即可使用全部 18 种配置。运行工作台和录像评测请下载同版本的完整源码。

在 31 段 UA-DETRAC 固定机位录像的回归检查中，配置 18 保留了配置 17 的全部匹配，减少 1 次误计。两段排队起步录像的 P95 确认延迟分别从 1.306 秒降至 0.934 秒、从 1.103 秒降至 0.863 秒。对其中新增的 9 段[补采标注区间的真实末帧](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#补采真实末帧)后，YOLOX-Tiny 和 YOLOX-S 均有 8 段同时通过越线和占用检查。MVI_40854 在两种模型下仍各有 7 次漏计。

**v0.3.1** 支持[逐机位验收](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CAMERA-AUDIT.md)和[越线差异复核](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md)。可选配置 10 在原有 6 段 YOLOX-Tiny 录像中找回 3 次越线，消除 1 次雨天误计。新增 8 段中，6 段通过越线检查，沿用原运动过滤区时仅 1 段同时通过占用检查。试点前请按机位验证停留车辆是否应计入占用。

[v0.2.0](https://github.com/python123-ops/moon-vision-events/releases/tag/v0.2.0) 提供班次对账、录像复核、占用与缺测查询和模型对比。该版的[验收报告](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/ACCEPTANCE.md#v020-历史验收报告)记录了[配置 7](#越线配置版本-7)的越线规则和[配置 8](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/ACCEPTANCE.md#区域占用)的运动过滤结果。

## 先运行一个纯 MoonBit 示例

已有 MoonBit 模块时，在模块内运行 `moon add python123-ops/moon-vision-events@0.4.0`，按[调用示例](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/PACKAGE.md)导入 `python123-ops/moon-vision-events/engine`。包内提供 MoonBit 库和原生命令行程序源码。以下脚本和工作台需使用[完整仓库](https://github.com/python123-ops/moon-vision-events)。

要运行仓库中的示例，可先获取固定版本的源码。以下命令从仓库外执行一次。

~~~sh
git clone --branch v0.4.0 --depth 1 https://github.com/python123-ops/moon-vision-events.git
cd moon-vision-events
~~~

目标平台为 Linux x86-64，使用 `moonc v1.0.0-rc3+59b6157b9`。已有工具链和 GCC、OpenSSL 开发头文件时，在仓库根目录运行以下命令。首次安装请看[原生构建和回放](#原生构建和回放)。

~~~sh
moonc -v
moon update
bash scripts/verify_consumer.sh
~~~

脚本在临时目录创建独立调用项目，运行[文档示例](PACKAGE.md)和[越线程序](examples/consumer/main.mbt)。无需视频、Python、模型或数据库。模拟车辆经过 7 帧，在第 3–4 帧之间越线，第 5 帧确认。输出如下。

~~~text
line.crossed count=1 direction=left_to_right pts_us=250000 confirmed_us=400000 evidence=3-5
~~~

用 `bash scripts/verify_consumer.sh --packaged` 检查本地生成的模块包。脚本用 Python 3 标准库解压 `moon package` 生成的 ZIP，在临时项目中验证公开接口、文档示例和许可文件。此命令不会发布包。

要从 [mooncakes.io](https://mooncakes.io/docs/python123-ops/moon-vision-events) 安装并核对实际版本，执行 `bash scripts/verify_consumer.sh --published`。

| 要完成的工作 | MoonBit 源码 | 使用说明 |
| --- | --- | --- |
| 从检测框生成越线、占用和缺测记录 | [engine](src/engine) | [输入约定](#接入约定) |
| 按人工轨迹生成标注，定位遮挡疑点 | [annotation](src/annotation) | [标注示例](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#从人工轨迹生成参考事件) |
| 对照人工框定位检测中断和空闲区域内的检测 | [diagnose](src/annotation/diagnostics.mbt) | [逐帧复核](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#逐帧复核检测中断) |
| 匹配越线事件、验证单个区域和汇总多个机位 | [evaluation](src/evaluation) 和 [report](src/report) | [汇总验收结果](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#汇总多个机位) |
| 统计排队车辆并复核忽略区与延续时间 | [queue](src/engine/queue.mbt) | [check-queue](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#用两段录像检查排队区配置) |
| 核对慢车起步和超出匹配容差的越线 | [passage](src/engine/passage_v12.mbt) 和 [timing_review](src/evaluation/timing_review.mbt) | [慢车复核](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#在工作台复核慢车) |
| 检查近线往返、端点和侧边裁切 | [review_line](src/annotation/line_review.mbt) | [统计线位置检查](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#统计线位置检查) |
| 从车辆轨迹估计最小车宽并核对误计 | [fit_width](src/annotation/width_fit.mbt) 和 [width](src/engine/width.mbt) | [fit-width 示例](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#配置-13-的车宽筛选) |
| 在第二段录像上验证区域设置 | [calibrate](src/cmd/calibrate.mbt) | [标定与复测](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CROSSING-AUDIT.md#用第二段录像验证区域设置) |
| 管理 SQLite 事务、HTTP 服务和事件投递 | [store](src/internal/store) 和 [cmd](src/cmd) | [班次对账和恢复](#会话对账与故障恢复) |

## 一条命令体验工作台

Linux x86-64 上安装 Docker Compose 后，在仓库根目录运行以下命令。首次构建需要联网下载工具链和依赖。演示使用本地生成的轨迹与短片，无需下载模型、视频或数据集。

~~~sh
docker compose run --build --rm --service-ports acceptance
~~~

如果 ECR 拉取基础镜像时返回 429，在当前终端执行 `export PYTHON_IMAGE=docker.io/library/python:3.12-slim-bookworm` 后重试，改用 Docker Hub 的同版本官方镜像。

打开[工作台](http://127.0.0.1:8787/)。在「班次对账」查找 `gate` 的 3 条事件，点击第一条的媒体时间，播放合成录像并核对确认框。切换到「模型对比」载入演示对比，可看到配置 7 找回了侧边裁切的一次越线。点击「双区域验收」可以查看配置 8 和 9 在两个区域的误报和漏报。点击「雨天误计复测」查看配置 9 在第 31–34 帧的误计。点击「排队区漏报复测」查看 MVI_40904 的漏报时长和错误窗口。点击「慢车越线复测」，在差异明细中选择「时间偏差复核」，可以并排查看超出匹配容差的标注和预测。点击「车宽筛选复测」，查看雨天被排除的检测框、消除的 3 次越线误计及增加的占用漏报。点「慢车估时复测」后选「候选找回」，可比较首次碰线、估计越线和人工标注的时间。导入[阴天片段报告](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/cloudy-v10.json)后，可按找回、漏计和误计筛选，核对时间与证据帧。演示使用独立的临时数据库，按 Ctrl+C 结束。端口冲突时先停止其他演示或设置 `GATEWAY_PORT=8789` 并访问对应端口。

只验证并退出可用 `docker compose run --build --rm acceptance --check`。完成[原生构建](#原生构建和回放)后也可执行 `python3 scripts/acceptance.py --check`，这条命令只需 Python 标准库，结果在 `_build/acceptance-demo/`。安装 `requirements.txt` 后，执行 `python3 scripts/acceptance.py --clips` 可打开带合成短片的同一工作台。

## 运行演示

如需验证真实视频解码和推理，下列命令使用配置 1，启动网关和示例接收端，运行开放许可的街道录像并发送一组外部检测框。

~~~sh
docker compose run --build --rm demo
~~~

打开 [本地复核页](http://127.0.0.1:8787/)。选择机位和事件，加载同一会话的录像即可跳到确认帧。页面在浏览器本地读取所选文件。查看完用 docker compose down 停止服务。

如果容器所在网络无法访问素材地址，可以在宿主机预取素材，随后让容器直接使用校验过的文件。

~~~sh
python3 scripts/fetch-demo.py
VISION_FIXTURES=./_build/data docker compose run --build --rm demo
~~~

已有本地录像时，直接指定文件路径和机位。用 RTSP 地址替换文件路径，适配器会在失联后重连并生成新会话。

~~~sh
python scripts/fetch-demo.py --night
python scripts/video.py _build/data/street.webm \
  --model _build/data/ssd_mobilenet_v1_12.onnx --camera street \
  --endpoint http://127.0.0.1:8787/v1/frames \
  --record _build/street.ndjson --summary _build/street-adapter.json
~~~

处理本地短片时，可给上例加 `--fps 12.5 --include-last`。如果抽帧跳过了片尾，适配器会用最后一帧的原始时间戳补做一次推理。`--seconds` 指定结束时间时，只使用该时间之前的帧。已采到末帧时不会重复发送。`--summary` 中的 `last_frame_added` 表示是否发生补采。

该选项适用于本地普通文件和数值帧率，与 RTSP、`--live-replay` 和 `--fps source` 互斥。自动生成的会话号会区分补采、帧率和时限。手动指定 `--session-id` 时，改变采样方式后应换用新的会话号。

如需限定观测范围，给 `scripts/video.py` 增加 `--roi-mask gate.png`。区域图使用与视频同尺寸的 PNG 或 JPEG。检测框中心落在纯黑像素上时，适配器在发送前剔除该框。建议使用黑白 PNG，避免 JPEG 压缩使边界出现非黑像素。尺寸不匹配时停止处理。过滤同时影响越线和占用，空帧仍按原时间戳发送。

启用区域图后，`--summary` 记录 `roi_mask_sha256` 和 `roi_excluded_boxes`。本地文件的默认会话号包含区域图指纹。手动指定 `--session-id` 时，更换区域图后应使用新的会话号。区域图由适配器处理，网关的 `bundle_id` 仍只绑定规则和模型。

## 原生构建和回放

原生构建需要 Git、curl、GCC、OpenSSL 开发文件和 sha256sum。下面的脚本校验 Linux 工具链及标准库的 SHA-256 摘要，安装到项目内的独立目录。Python 3.12 用于视频接入和集成测试。

~~~sh
bash scripts/install-moon.sh "$PWD/_build/toolchain"
export MOON_HOME="$PWD/_build/toolchain"
export PATH="$MOON_HOME/bin:$PATH"
moon version --all
moon update
moon fmt --check
moon check --target native --deny-warn
moon test --target native --deny-warn
moon build --target native --release --deny-warn

exe=_build/native/release/build/cmd/cmd.exe
"$exe" replay examples/bundle.json examples/detections.ndjson
~~~

安装视频和测试依赖时可使用单独的 Python 环境。

~~~sh
python3 -m venv .venv
. .venv/bin/activate
python -m pip install -r requirements.txt
python -m unittest discover -s scripts -p 'test_*.py'
~~~

样例检测流含七帧，可复现一次越线。replay 输出 NDJSON，包括确认事件、连续观测的占用时段贡献和缺测记录。serve 用 SQLite 聚合时段贡献，一条记录对应一个机位、会话、连续段、规则版本、区域和时间窗口。

~~~sh
python examples/receiver.py _build/received.sqlite
~~~

在另一个终端启动网关。

~~~sh
_build/native/release/build/cmd/cmd.exe serve examples/bundle.json \
  _build/events.sqlite 127.0.0.1:8787 http://127.0.0.1:8788/events web/index.html
~~~

## 接入约定

| 操作 | 接口 |
| --- | --- |
| 发送一帧或报告断流 | POST /v1/frames，Content-Type 为 application/json，正文上限 32 KiB |
| 按机位查询越线 | GET /v1/events?after=0&limit=100&camera=street，使用 next_cursor 翻页 |
| 按写入时间跨会话对账 | GET /v1/shift?camera=gate&from_s=0&to_s=2000000000，使用 until 和 next_cursor 翻页 |
| 查询缺测、占用 | GET /v1/gaps、GET /v1/occupancy |
| 查询单次会话的事件、待投递量和占用汇总 | GET /v1/session?camera=gate-0&session=first |
| 查看流水线版本 | GET /v1/bundle?BUNDLE_ID |
| 查看源状态、积压和指标 | GET /healthz、GET /metrics |

- 按 [检测框样例](examples/detections.ndjson) 发送一行 JSON。xyxy 为原图连续像素坐标。seq 在同一会话内从正整数递增。pts_us 为媒体时间，单位微秒。每帧最多 128 框。微秒值可输入安全整数或十进制字符串。响应中的 64 位整数字段使用十进制字符串。
- 源断开时可提交 kind 为 gap 的 v1 消息，提供 camera_id、session_id 和 reason。分辨率变化、PTS 倒退、帧序列缺口和进程重启都会截断连续段。每路指定一个生产者。重发最近已提交帧会返回 duplicate，内容冲突或来自已退役会话的帧返回 409。
- 越线方向相对于从 start 指向 end 的线定义。轨迹底边中心必须在连续观察中穿过有限线段，确认条件由配置版本决定。`pts_us` 通常是插值的穿越时间，`confirmed_pts_us` 对应确认帧。配置 14 对长时间贴线后起步的部分车辆重新估时，此时 `pts_us` 是估计时刻，`raw_contact_us` 保留原始相交时刻。bundle_id 绑定规则和模型哈希，以历史版本解释当时输出。
- 事件、待投递记录和输入水位在同一个 SQLite 事务提交。Webhook 收到 2xx 后出队。接收端应先按 event_id 持久化去重，再响应 2xx。网关默认保留七天的已投递事件和观测统计，待投递事件保留到确认。待投递队列上限为一万条，数据库上限为 131072 页。部署时将 SQLite 放在本地持久卷。
- 接收端返回 HTTP 429 或 503 并给出正整数秒数的 `Retry-After` 时，网关会暂停向同一完整 URL 投递，最长 24 小时。暂停覆盖新排队事件，网关重启后仍有效。其他 URL 可继续接收。原有单条事件退避仍生效，日期格式、无效值或零值仅使用原退避。`/healthz` 的 `outbox_throttled` 和 `/metrics` 的 `vision_outbox_throttled` 给出当前受限的待投递事件数。
- 默认监听本机回环地址。服务放在共享网络时，通过可信反向代理管理访问，并为生产者设置 MOON_VISION_TOKEN。该可选令牌校验帧写入，查询接口由部署边界控制。

示例接收端可替换成任意支持同一 Webhook 协议的程序。源服务也可以将第三方推理元数据转换为 DetectionFrame v1，通过同一个接口投递。

## 会话对账与故障恢复

`GET /v1/shift` 按网关写入的 Unix 秒筛选，包含 `from_s`，不含 `to_s`。工作台按浏览器本地时区展示。会话内的媒体时间只用于定位录像。服务按配置、计数线和方向汇总越线，`session_count` 只计算有越线的会话。单页默认 100 条，上限 500 条。首个请求不传 `until`，后续请求带上首个响应的 `until` 和上一页的 `next_cursor` 作为 `after`，持续到 `has_more` 为假。这样可排除后来写入的事件。清理已过期事件、投递和新增缺测仍会影响后续查询。完整导出前会复核总数、唯一 ID 和分组计数。

以下[外部系统示例](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/examples/shift_report.py)查询最近一小时，每页请求 1 条，输出全班次 JSON。工作台也能导出包含事件编号和证据帧的 CSV。请在有数据时运行，演示需保持启动。

~~~sh
end=$(( $(date +%s) + 1 ))
python3 examples/shift_report.py gate "$((end - 3600))" "$end" --limit 1 > shift.json
~~~

`GET /v1/session` 要求同时指定 `camera` 和 `session`。缺少参数、重复参数或附加分页参数返回 400，查不到会话返回 404。`/v1/events`、`/v1/gaps` 和 `/v1/occupancy` 都能按机位或机位与会话组合过滤。不同机位可以复用同一会话名。越线和缺测明细用各自的 `next_cursor` 翻页，切换筛选条件时从 0 开始。

~~~sh
curl -fsS 'http://127.0.0.1:8787/v1/session?camera=gate-0&session=first'
curl -fsS 'http://127.0.0.1:8787/v1/events?camera=gate-0&session=first&after=0&limit=2'
~~~

用实际机位和会话名替换上面的示例值。汇总在同一个 SQLite 读取快照内完成，返回当前仍保留的数据。历史会话的最后一条明细清理后，会话本身也可能过期。

- `current` 表示该机位最后使用的会话，`online` 表示该会话仍在线。`last_seq`、`last_pts_us` 是最后提交帧的序号和媒体时间。序号可以跳跃，不能据此推算收帧数。
- `retained_events`、`retained_gaps`、`outbox_pending` 分别给出保留的越线数、缺测数和待确认的投递数。`lines` 按配置哈希、规则和方向拆分越线及待确认数。
- `regions` 按配置哈希和区域列出有观测的连续段数、观测时长、占用时长、车辆累计时长和峰值。占用率用总占用时长除以总观测时长，断流区间不计入分母。没有观测的区域没有汇总行。

完成原生构建后，可独立运行恢复测试和可选的加速负载测试。

~~~sh
python3 scripts/verify.py --suite recovery --bundle-schema 6 --output _build/verification/recovery
python3 scripts/verify.py --suite load --bundle-schema 6 --load-seconds 180 --unpaced --output _build/verification/load
~~~

[四路恢复测试](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/recovery-v6.json)在接收端离线且有 8 条待投递事件时强制终止网关。预先写入一条接收记录模拟确认丢失，重启后再提交重复帧、冲突帧、断流、跳号和新会话。8 个会话共提交 196 帧，产生 16 条缺测，接收端去重后保存 24 个事件，积压归零。脚本将越线、缺测和占用汇总与离线回放核对，并逐条校验接收内容。配置 6 在断流后重新累积运动证据，靠近统计线的短距离折返可能达不到确认条件。

[加速负载测试](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/load-unpaced-v6.json)省略帧间等待，用 19.595 秒提交了 7,200 帧合成检测框。样本覆盖 180 秒媒体时间，不含解码和推理。

## 版本验收

在同一机位升级规则时，用 [`audit` 同时核对越线和各区域占用](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/CAMERA-AUDIT.md)。任一区域不达标，该机位即未通过。完成原生构建后，以下命令可生成并复跑一组双区域样例。

~~~sh
python3 scripts/acceptance.py --check
p=_build/acceptance-demo/pilot
_build/native/release/build/cmd/cmd.exe audit "$p/v8.json" "$p/v9.json" "$p/pilot.ndjson" \
  "$p/truth.json" "$p/occupancy.json"
~~~

使用同一片源，冻结机位、会话、帧号和视频时间。如果只改规则，重复传入同一份检测流。替换模型时，分别对同一片源推理并传入对应的版本配置。

~~~sh
"$exe" compare baseline.json candidate.json baseline.ndjson candidate.ndjson truth.json
"$exe" bbox coco-annotations.json coco-predictions.json
~~~

truth.json 是过线事件数组。每条包含 camera_id、session_id、rule_id、direction 和 pts_us。比较按机位、会话、规则、方向和 ±0.5 秒做一对一匹配。候选版本要求 F1 至少 0.90，计数加权绝对误差至多 0.10，整体及各片段的相关指标退化至多 0.02。退出码为 3 时仍会输出漏计、误计和匹配偏差。确认通过并保存原配置后，再用新配置重启网关。回滚时加载前一份通过的配置。bbox 命令调用 MoonDetEval 评估检测框，便于定位错误来自检测还是事件规则。

`compare` 的 `reference_changes` 按同一批人工标注对照两侧结果。`lost` 列出只有基线匹配到的事件，`recovered` 列出只有候选匹配到的事件。`matched_by_both` 和 `missed_by_both` 统计两侧均匹配和均漏计的数量。`baseline_unmatched` 与 `candidate_unmatched` 列出两侧未匹配的预测。可用 `evidence` 中的事件编号、轨迹号、起止帧和确认框查验原始记录。同机位、会话、计数线、方向和时刻有多条预测时，保留数量，证据置空。

两种采样策略可能保留不同的帧。用 `score` 将每条检测流单独对照同一份标注，`compare` 仍要求两条流的帧和缺测记录一致。

~~~sh
"$exe" score bundle.json detections.ndjson truth.json occupancy.json
~~~

`occupancy.json` 为可选的区域占用标注。每个机位、会话和区域内按媒体时间升序排列，区间包含起点、排除终点，允许留白，重叠的标注会被拒绝。

~~~json
[
  {"camera_id":"street","session_id":"clip","region_id":1,"start_us":0,"end_us":200000,"occupied":false},
  {"camera_id":"street","session_id":"clip","region_id":1,"start_us":200000,"end_us":1120000,"occupied":true}
]
~~~

- `coverage_fraction` 为连续观测与标注重合的时长占标注总时长的比例。序号缺口和超过 `max_gap_us` 的时段会中断观测。
- `error_fraction` 为重合时段内占用判断错误的时间比例。误报和漏报时长分别见 `false_positive_us` 和 `false_negative_us`。
- `window_mae` 先计算每个窗口内预测与标注占用比例的绝对差，再对有观测的窗口等权平均。没有重合时段时，两项误差均为 `null`。

`worst_false_positive_windows` 和 `worst_false_negative_windows` 各列出误报或漏报时长最长的至多 5 个窗口。窗口内二者可能抵消，排查时应分别查看。

`score` 输出匹配明细、确认延迟和覆盖统计。退出码 0 表示越线 F1、计数 WAPE 均达到绝对门槛，3 表示至少一项未达标，2 表示输入或执行出错。占用指标单独报告。

~~~sh
python3 scripts/verify.py --output _build/verification
python3 scripts/verify.py --outage-seconds 600 --output _build/outage
python3 scripts/verify.py --suite load --bundle-schema 6 --output _build/load
python scripts/verify.py --suite rtsp --mediamtx mediamtx --ffmpeg ffmpeg \
  --data _build/data --output _build/rtsp
~~~

RTSP 核验使用 MediaMTX 和带 libx264 的 FFmpeg，将公开录像以 720p 发布为两路本地流，验证一路失联时另一路继续推进。负载测试按需运行，默认四路各发 10 fps 合成检测框，用 `--load-seconds` 指定样本时长或加 `--unpaced` 取消等待。验收不要求连续运行固定时长。

配好 GRAM-RTM 开发包和单独下载的 Urban1 图像归档后，可以运行独立标注评测。只提供开发包时，脚本使用作者附带的检测结果。图像分支使用同一个 SSD-MobileNetV1-12 适配器。标注 XML 以零起始编号，检测和图像以一起始编号。参考穿越时间来自人工标注轨迹按 25 fps 名义时基计算。

~~~sh
python scripts/gram.py --labels _build/data/gram-labels.zip \
  --images _build/data/urban1.zip --model _build/data/ssd_mobilenet_v1_12.onnx \
  --exe "$exe" --output _build/urban1
~~~

评估第二个预训练模型时，下载 [YOLOX-Tiny ONNX 权重](https://github.com/Megvii-BaseDetection/YOLOX/releases/download/0.1.1rc0/yolox_tiny.onnx)，核对 SHA-256 为 `427cc366d34e27ff7a03e2899b5e3671425c262ea2291f88bb942bc1cc70b0f7`。评测脚本自动写入独立配置。直播切换时，向适配器传入 `--detector yolox-tiny`，并用对应模型哈希更新网关配置。

~~~sh
python scripts/gram.py --labels _build/data/gram-labels.zip \
  --images _build/data/urban1.zip --model _build/data/yolox_tiny.onnx --detector yolox-tiny \
  --exe "$exe" --output _build/urban1-yolox
python scripts/gram.py --labels _build/data/gram-labels.zip --oracle \
  --exe "$exe" --output _build/urban1-oracle
~~~

## 配置 1 实测

Urban1 按 5 fps 采样 4,687 帧。固定统计线从人工标注轨迹推导出 144 个参考越线事件。两种预训练模型和人工框对照均使用同样的跟踪器、规则和时间容差。

| 输入 | AP50 | 越线 F1 | 计数 WAPE | 漏计 | 误计 |
| --- | ---: | ---: | ---: | ---: | ---: |
| SSD-MobileNetV1-12 | 0.207 | 0.076 | 0.910 | 138 | 7 |
| YOLOX-Tiny | 0.386 | 0.337 | 0.597 | 110 | 24 |
| 人工标注框 | 1.000 | 0.703 | 0.458 | 66 | 0 |

按同一段录像比较 SSD 和 YOLOX 时，候选版本通过相对回归比较，因达不到绝对准确率门槛而退出 3。人工框仍漏计 66 个事件，跟踪和事件确认需要继续检验。

- 两路 720p RTSP 每路请求 5 fps，解码到提交确认的 P95 为 49.8 ms 和 39.3 ms。一路失联时，另一路继续推进。恢复的流以新会话入库。
- 四路检测流以各 10 fps 持续运行 180 秒，提交 7,200 帧，HTTP 请求到提交确认的 P95 不超过 16 ms。
- Webhook 接收端离线 600 秒，期间强制终止网关。网关重启后补发同一个事件 ID，接收端仅保存一条记录，积压归零。
- 演示录像 `night.webm` 已验证解码、推理、事件生成和 RTSP 接入。这段录像还缺少独立的越线标注。配置 6 的[夜间复测](#夜间独立标注复测)使用另一组带标注录像。

[v0.1.0 历史验证结果及复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification.json)

## 越线配置版本 2

将配置副本的 `schema_version` 改为 `2`，即可通过 `serve`、`replay` 或 `compare` 使用新规则。检测帧和输出事件仍使用 v1 协议。配置版本 1 保留原有回放结果和事件 ID，回滚时可加载先前的配置。

- 同一轨迹的相邻底边中心连线必须与有限统计线段相交，再由目的侧的 `stable_frames` 次观测确认。在线上的观测参与定位接触点，等待确认期间回到起始侧会取消事件。源断流和轨迹缺测会截断越线证据。
- MBMOT 高分关联阶段使用预测框与检测框的 IoU。置信度继续决定检测进入哪一轮关联，以及能否创建新轨迹。

固定 Urban1 的 144 个参考事件和同一批 5 fps 检测帧，YOLOX-Tiny 的越线 F1 从 0.337 升至 0.561，计数 WAPE 从 0.597 降至 0.139。匹配数由 34 增至 78，误计由 24 增至 56。两项指标仍未达到部署要求。人工框输入在 5 fps 下，版本 2 匹配 88 个事件。在完整 25 fps 人工框输入下，两版均匹配全部 144 个事件。这项对照衡量采样率及其对跟踪的影响。

~~~sh
python3 scripts/verify.py --bundle-schema 2 --output _build/verification-v2
python3 scripts/verify.py --suite bundle-switch --output _build/bundle-switch
python3 scripts/gram.py --labels _build/data/gram-labels.zip --oracle \
  --sample-stride 1 --compare-bundle-versions --exe "$exe" --output _build/oracle-25fps
~~~

[版本 2 实测结果及复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/crossing-v2.json)

## 越线配置版本 3

把配置副本的 `schema_version` 设为 `3`，即可通过 `serve`、`replay` 或 `compare` 使用按媒体时间确认的越线规则。统计线两侧各有 0.01 个归一化坐标单位的缓冲带。对水平线，这相当于图像高度的 1%。

轨迹从缓冲带外的一侧穿过有限线段后，目标侧的观测需要连续落在缓冲带外，达到 `stable_frames` 帧及 `(stable_frames - 1) × 200 ms` 的时间跨度。默认两帧对应 200 ms。回到缓冲带内会重新计算稳定时间。返回起始侧、轨迹缺测或源断流时，清除尚未确认的越线候选。

`compare` 报告中的 `baseline_confirmation_delay_us` 和 `candidate_confirmation_delay_us` 汇总已发出事件从穿越到确认的媒体时间差，单位为微秒。两个字段各含样本数、P50、P95 和最大值，分位数用最近秩计算。

~~~sh
python3 scripts/verify.py --bundle-schema 3 --output _build/verification-v3
python3 scripts/verify.py --suite bundle-switch --bundle-schema 3 \
  --output _build/bundle-switch-v3
~~~

按高帧率报告准备检测记录和配置。下面以 YOLOX-Tiny 的 25 fps 记录为例。

~~~sh
bench=_build/yolox-tiny-25fps
python3 - "$bench/bundle-v2.json" > _build/urban1-bundle-v3.json <<'PY'
import json
import sys
from pathlib import Path

bundle = json.loads(Path(sys.argv[1]).read_text())
bundle["schema_version"] = 3
print(json.dumps(bundle, indent=2))
PY
"$exe" compare "$bench/bundle-v2.json" _build/urban1-bundle-v3.json \
  "$bench/detections.ndjson" "$bench/detections.ndjson" "$bench/truth.json"
~~~

同一批 25 fps 记录中，Tiny 的误计由 259 降到 60，F1 从 0.518 升到 0.760。YOLOX-S 的误计由 498 降到 31，F1 从 0.347 升到 0.785，漏计由 9 增到 31，确认延迟 P95 从 78 ms 增到 483 ms。5 fps 下两种模型的计数 WAPE 均上升，六组回放均未达到部署门槛。

[配置 3 实测与复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/timed-crossing.json)

## 区域占用配置版本 4

停车位通常要统计所有在场车辆。通行车道的多边形如果覆盖了路边停车带，长时间停放的车辆也会让车道一直显示为占用。配置 4 沿用配置 3 的越线规则，可单独为每个区域设置 `motion`，只在指定位置要求车辆近期有过移动。

将配置副本的 `schema_version` 设为 `4`，再把以下对象写入目标区域的 `motion` 字段。示例坐标取自 Urban1，其他机位需按画面重新划定。

~~~json
{
  "min_displacement": 0.03,
  "hold_ms": 2000,
  "zones_xyxy": [[0.03, 0.63, 0.17, 0.70], [0.58, 0.63, 0.76, 0.90]]
}
~~~

- 横纵坐标分别除以画面宽高。车辆框底边中心落在任一矩形内或边界上时才检查运动。每个矩形按左、上、右、下排列，允许 1 至 16 个非退化矩形。省略 `zones_xyxy` 时整个区域都检查运动。省略 `motion` 时保留原有占用统计。
- 从轨迹首次可见的位置开始，底边中心相对上次达标位置的欧氏距离达到 `min_displacement`（大于 0 且不超过 1）时，更新位置并重新计时。允许车辆进入区域前的连续移动作为证据。静止抖动不会逐帧累加路程。
- `hold_ms` 为 1 至 3,600,000 的整数。网关按媒体时间在每帧判断是否到期，沿用上一帧的计数到当前帧时间。只有仍可见且被跟踪器判定在区域内的车辆才计入。目标丢失或视频中断会清除运动证据。过滤影响占用时长、累计车时和峰值，观测时长保持不变。

旧版 JSON 无需修改。配置 1 至 3 拒绝启用运动过滤，配置 4 使用独立的 `bundle_id`。直接在 MoonBit 中构造 `RegionRule` 时，原有代码需补上 `motion: None`。

## 越线配置版本 7

配置 7 适用于车辆从画面两侧经过水平计数线，或视频恢复时车辆已经靠近计数线的场景。复制现有机位配置，将顶层 `schema_version` 设为 `7`，保留模型哈希、机位、规则和区域配置。配置 1 至 6 仍可加载。输入帧、事件格式和区域占用规则均未改变。

- **侧边裁切。** 当越线前后的两个框都贴住同一侧边时，只对水平线放行。两帧必须直接穿越有限线段，分数均达到 0.25，上下边界均可见。离开线后至少观察两帧，框的上下边界从穿越前到确认时须同向移动，位移分别达到平均框高的 1/8。框中心沿法线还须走过起点与确认框平均高度的 60%。回到原侧会取消待确认事件并重建起点。
- **观测段开头的折返。** 只对首帧已经出现的轨迹保留第二个起点。需要连续两个强观测框支持车辆先远离线，取其中距离较近的位置。转向后的有效位移仍须达到法线方向平均框跨度的 60%。起点采集和折返确认分别受原有时间窗口限制。缺帧、断流或会话切换会清除旧轨迹。越线时刻仍由实测位置插值。

### 固定模型比较越线规则

[夜间复测](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/night-v7.json)复用[配置 6 的检测记录和参考轨迹](#夜间独立标注复测)，同一模型的两版规则逐帧读取相同的输入。8 段录像共 147 次参考越线。下表列全画面结果。按忽略区域过滤后，逐片段指标与全画面一致。

| 模型 | 采样率 | 漏计 6 → 7 | 误计 6 → 7 | 配置 7 F1 | 计数 WAPE 6 → 7 | 规则升级 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| Tiny | 5 fps | 18 → 12 | 7 → 7 | 0.9343 | 11.56% → 8.84% | 通过 |
| Tiny | 12.5 fps | 20 → 13 | 8 → 8 | 0.9273 | 13.61% → 8.84% | 通过 |
| Tiny | 25 fps | 20 → 13 | 7 → 7 | 0.9306 | 11.56% → 6.80% | 通过 |
| S | 5 fps | 17 → 12 | 5 → 5 | 0.9408 | 10.88% → 7.48% | 通过 |
| S | 12.5 fps | 17 → 11 | 3 → 3 | 0.9510 | 10.88% → 8.16% | 通过 |
| S | 25 fps | 18 → 11 | 5 → 5 | 0.9444 | 10.20% → 8.16% | 未通过 |

固定模型升级规则通过 10/12 组。两组未通过均来自 S 在 25 fps 下的 MVI_40775。该片段原有 2 次漏计和 2 次误计，数量恰好抵消。新规则补回 2 次漏计后仍有 2 次误计，24 次参考越线对应的计数 WAPE 从 0 增至 8.33%，超过逐片段允许的退化幅度。固定配置 7 再把 Tiny 换成 S，6 组均有片段退化，模型升级未通过。两类结论分别保存在 `rule_upgrades_by_model` 和 `detector_upgrade_passed`。

[日间规则对照](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/crossings-v7.json)共通过 10/18 组，Urban1 离线通过 5/6 组，已有实时采样记录通过 2/6 组，公路原检测器通过 3/6 组。8 组均因绝对指标未达标而失败。另将配置 7 用于[公路检测器对照](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/detectors-v7.json)，限定标注范围通过 12/12 组，全画面通过 6/12 组。M-30-HD 全画面有 4 组的未匹配预测数增加。两版对照均使用已有录像，夜间样本也参与了规则开发，还需用新机位数据验证。

### 升级与恢复

[升级回滚测试](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/switch-v7.json)依次加载配置 1 至 7，再回到配置 1。侧边裁切和断流后折返两个用例在配置 7 下各产生一次事件。回滚后 9 条事件的编号、内容及原配置均可查询。[四路故障恢复](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/recovery-v7.json)复核了 24 条唯一回执，积压归零。[加速负载测试](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/load-unpaced-v7.json)用 20.549 秒提交 7,200 帧合成检测框，HTTP 请求到确认的 P95 区间上界为 17 ms，不含视频解码和模型推理。

~~~sh
python3 scripts/verify.py --suite bundle-switch --bundle-schema 7 --output _build/acceptance/compat-v7/switch
python3 scripts/verify.py --suite recovery --bundle-schema 7 --output _build/acceptance/compat-v7/recovery-7
python3 scripts/verify.py --suite load --bundle-schema 7 --load-seconds 180 --unpaced --output _build/acceptance/compat-v7/load
~~~

### 复现配置 7 的录像对照

按[夜间评测](#复现夜间评测)和[公路评测](#复现公路评测)准备检测记录。Urban1 使用[原帧率推理](#源帧率接入与复验)生成两个模型的全帧记录，按下列路径保存。[实时采样命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/gateway-v6.json)见 `capture_commands`，重新采集时采样时刻会随机器负载变化。没有实时记录时可去掉 `--live` 和 `--queue-aware`，只复测 12 组离线记录。

~~~sh
python scripts/verify_night.py --bundle-schema 7 --archive _build/data/ua-detrac-orig.zip \
  --reuse-recordings _build/acceptance/ua-recordings --output _build/acceptance/night-v7
python scripts/verify_crossings.py --candidate-schema 7 --roads \
  --urban1-tiny _build/validation/high-rate/tiny-stride1/detections.ndjson \
  --urban1-s _build/validation/high-rate/s-stride1/detections.ndjson \
  --live _build/acceptance/queue --queue-aware --output _build/acceptance/crossings-v7
python scripts/verify_detectors.py --bundle-schema 7 --reuse-recordings _build/acceptance/roads \
  --output _build/acceptance/detectors-v7
~~~

三条命令分别写出 `results.json` 和逐组对照。当前都有未通过项，退出码为 3。夜间报告中带 `-v6-v7-compare.json` 后缀的文件保存同一模型下找回、丢失的越线和对应证据帧，人工框对照只用于诊断。

## 夜间独立标注复测

在 [UA-DETRAC 测试集](https://www.kaggle.com/datasets/bratjay/ua-detrac-orig) 的 40 份 XML 中，8 段同时标为固定机位和夜间，全部纳入复测。标注包含车辆框和轨迹编号，视频规格为 960 × 540、25 fps，详见 [UA-DETRAC 论文](https://arxiv.org/abs/1511.04136)。本次使用 11,163 帧有标注图像，未计入 MVI_40743 和 MVI_40793 各自末尾无标注的一帧。

复用公路评测的水平线，从归一化坐标 (0.03, 0.63) 到 (0.80, 0.63)，所有片段共用。以同一标注编号的车辆框底边中心为轨迹点，在相隔至多两帧的点之间插值，得到 147 次参考越线。这些事件由人工轨迹推导，未逐次人工复核越线时刻。不同采样率都对照这组原始时间戳。配置 6 和最小置信度 0.1 固定，比较 YOLOX-Tiny 与 YOLOX-S。计数 WAPE 按机位、会话、规则和方向分别取预测数与参考数的绝对差，再将差值之和除以参考总数。

| 采样率 | 回放帧数 | Tiny F1 | Tiny 计数 WAPE | S F1 | S 计数 WAPE | S 同时达标片段 | S 退化片段 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 5 fps | 2,233 | 0.9117 | 11.56% | 0.9220 | 10.88% | 3/8 | 40742、40773 |
| 12.5 fps | 5,584 | 0.9007 | 13.61% | 0.9286 | 10.88% | 4/8 | 40742 |
| 25 fps | 11,163 | 0.9039 | 11.56% | 0.9181 | 10.20% | 4/8 | 40742 |

[逐片段结果](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/night-v6.json)显示，三档帧率下 S 的总体 F1 均超过 0.90，计数 WAPE 均高于 10%，且部分片段相对 Tiny 退化超过 0.02。六组升级判定均未通过。表中达标片段数单独统计每段的 F1 和 WAPE，升级判定沿用[版本验收](#版本验收)的整体门槛和退化限制。MVI_40774 和 MVI_40792 各只有 4 次参考越线，一次计数偏差就会改变该段 WAPE 25 个百分点。

全画面和过滤忽略区域两组的逐片段指标一致。过滤组在跟踪前移除中心位于 XML 忽略区域内的框，参考事件保持不变。25 fps 时过滤了 Tiny 的 70,616 个框、S 的 93,029 个框和 8,774 个标注框。人工框对照只输入框，隐藏轨迹编号，沿用同一套关联和确认规则。三档帧率下其 WAPE 分别为 10.20%、10.88% 和 10.88%，说明使用人工框仍存在计数偏差。该对照只用于诊断。

### 复现夜间评测

完成原生构建并安装 `requirements.txt`，将数据集原始 ZIP 保存为 `_build/data/ua-detrac-orig.zip`。脚本检查测试集筛选结果、标注和逐帧图像摘要、模型权重及检测记录。每个模型使用一个 ONNX 推理线程，`--workers` 控制每个模型的图像处理并行度。

~~~sh
python scripts/fetch-demo.py --model-only --detector yolox-tiny
python scripts/fetch-demo.py --model-only --detector yolox-s
python scripts/verify_night.py --archive _build/data/ua-detrac-orig.zip \
  --workers 8 --output _build/acceptance/ua-recordings
~~~

保留首次运行生成的 `recordings.json` 和同目录的检测记录后，可以跳过推理，复测原生程序。

~~~sh
python scripts/verify_night.py --archive _build/data/ua-detrac-orig.zip \
  --reuse-recordings _build/acceptance/ua-recordings --output _build/acceptance/night-v6
~~~

本次使用按片段分装的原始文件。`--archive` 也接受含 `ua-test-xml.zip` 和八个 `MVI_*.zip` 的目录。前者包含全部测试集 XML，后者分别包含对应片段的原始 JPEG，均保留原 ZIP 内部路径。输出目录保存汇总 `results.json`、逐组比较和人工框对照。退出码 3 表示评测完成但未通过升级判定，2 表示输入或执行错误。

## 公路机位的检测器验收

在配置 6 下，分别用 YOLOX-Tiny 和 YOLOX-S 替换 GRAM-RTM 开发包附带的检测器。两侧共用人工轨迹、计数线、采样帧、置信度门槛 0.10、两帧确认规则和 ±500 ms 配对容差。每个机位测试 5、10 和 30 fps。以下结果衡量离线越线精度，采样频率不代表在线推理吞吐量。

[GRAM-RTM 数据集](https://gram.web.uah.es/data/datasets/rtm/index.html)的 M-30 和 M-30-HD 原片均为 30 fps，Urban1 为 25 fps。脚本按原始帧号换算微秒时间，穿越时刻由相邻人工标注位置插值得到。公路默认从图像 1 开始，每 6、3 或 1 帧采样一次。[原检测器与人工框对照](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/roads-v6.json)中，M-30 在 5 fps 下分别漏计 42 辆和 3 辆。

开发包 `README.txt` 指出排除区域的车辆缺少标注。为检验它对结果的影响，每组保留全画面和标注区域两次回放。标注区域组在跟踪前按 `ROI/<机位>-map.jpg` 过滤两侧检测框，沿用 `inROI.m` 的框中心判定。所有人工越线事件都保留。这里评测的是网关越线事件，与原数据集的检测框评分方法不同。

[24 组检测器对照](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/detectors-v6.json)中，全画面通过 6/12 组，标注区域通过 12/12 组。下表列出 5 fps 的结果。M-30 有 253 个参考事件，M-30-HD 有 233 个。

| 机位 | 检测器 | 全画面未匹配预测 | 标注区域漏计 | 标注区域误计 | 标注区域 F1 | 标注区域计数 WAPE |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| M-30 | YOLOX-Tiny | 7 | 3 | 7 | 0.9804 | 1.58% |
| M-30 | YOLOX-S | 1 | 4 | 1 | 0.9901 | 1.19% |
| M-30-HD | YOLOX-Tiny | 71 | 0 | 3 | 0.9936 | 1.29% |
| M-30-HD | YOLOX-S | 67 | 0 | 1 | 0.9979 | 0.43% |

M-30 的 Tiny 在 5 fps 下补回了原检测器漏掉的 42 个参考事件，同时漏掉了原来能匹配的 3 个事件。M-30-HD 的 Tiny 在全画面中有 71 次未匹配预测，其中 66 次的确认框中心位于排除区。过滤发生在跟踪前，可能改变轨迹关联。两组结果不能通过直接扣减排除区事件换算。全画面未标注区域的实际计数精度仍未知。

### 复现公路评测

完成原生构建并安装 `requirements.txt`。从上面的数据集页面下载开发包、M-30 和 M-30-HD 的原始图像 ZIP，分别保存为 `_build/data/gram-labels.zip`、`_build/data/m-30.zip` 和 `_build/data/m-30-hd.zip`。图像只用于测试。脚本校验归档和权重，记录区域图、检测记录与时间轴的 SHA-256。

~~~sh
python scripts/fetch-demo.py --detector yolox-tiny
python scripts/fetch-demo.py --detector yolox-s
python scripts/verify_detectors.py --workers 8 --threads 1 --output _build/acceptance/roads
~~~

首次运行会保存全帧检测流，并完成两种范围的对照。下列命令可复用检测记录，或单独复核原检测器与人工框。三次评测都包含未达标的组，保存报告后返回 3。输入或执行错误返回 2。

~~~sh
python scripts/verify_detectors.py --reuse-recordings _build/acceptance/roads --output _build/acceptance/detectors-v6
python scripts/verify_crossings.py --candidate-schema 6 --roads --output _build/acceptance/roads-v6
~~~

`verify_detectors.py` 的 `results.json` 按范围汇总通过数，`*-compare.json` 保留逐条配对。`review.csv` 的 `nearest_image`、`first_evidence_image` 和 `confirmation_image` 对应原始 JPEG 编号，首张为 1。`confirmation_best_iou` 是确认框与同帧人工车辆框的最大交并比。`confirmation_inside_roi` 记录确认框中心是否位于标注区。这两列用于定位问题，不参与验收判定。

下文配置 5 和 6 的历史公路结果沿用 25 fps 名义时基。复现历史报告中的 `--roads` 命令时增加 `--legacy-road-clock`，即可恢复当时的采样帧和时间轴。Urban1 的结果不受影响。

## 越线配置版本 6

配置 6 改进了快速车辆刚进入画面时的关联。原有配置和事件格式保持兼容。使用时复制机位配置，将 `schema_version` 设为 `6`，核对模型哈希和计数线。区域占用仍使用配置 4 的规则。

- 两个观测间隔在 125 至 250 ms 时，首次匹配的搜索范围按时间从一个框扩大至两个框。已有轨迹仍用速度预测位置，超出时间范围时使用原有搜索半径。
- 分数在 0.10 至 0.25 之间且满足 `minimum_score` 的框可以暂存一帧。分数达到 0.25 的轨迹优先匹配。暂存框只有在下一帧匹配到剩余的高分框且中心移动至少半个框时才能延续。
- 初次位移超过一个框或轨迹起始分数低于 0.25 时，需要第三次观测。第二步位移至少为 0.2 个框，两步方向的夹角不超过 45°。低分起点还需沿线的法向移动至少 0.6 个框。匹配只使用相邻实测帧，缺帧、换会话、时间回退或目标消失都会截断证据。

### 低帧率复测

在 5 fps 下，使用同一份检测记录、计数线和人工轨迹。预测穿越时刻与参考穿越时刻的配对容差仍为 ±500 ms。表中 F1 和计数 WAPE 均按越线事件计算。

| 机位与检测器 | 配置 5 → 6 漏计 | 配置 5 → 6 误计 | 配置 6 F1 | 计数 WAPE |
| --- | ---: | ---: | ---: | ---: |
| Urban1 · YOLOX-Tiny | 19 → 14 | 7 → 10 | 0.915 | 4.17% |
| Urban1 · YOLOX-S | 16 → 15 | 5 → 6 | 0.925 | 6.25% |
| M-30 · 数据集附带检测器 | 86 → 44 | 0 → 0 | 0.905 | 17.39% |
| M-30-HD · 数据集附带检测器 | 22 → 19 | 0 → 0 | 0.957 | 8.15% |

M-30 在 253 个参考事件中仍漏计 44 个，超过 10% 的计数误差上限。换用完全相同时间点的人工框，漏计从配置 5 的 14 个降到 2 个。此对照只用于区分检测和轨迹关联的影响。

[原有 20 组记录](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/crossings-v6.json)中，配置 6 对配置 5 的升级判定通过 10 组。以配置 4 为共同基线，配置 5 和 6 均通过 9 组。差别来自 Urban1 的 YOLOX-S 25 fps 记录，两个版本的计数 WAPE 都比配置 4 高 6.25 个百分点。人工框和夜间目视估计继续单列。

`score` 和 `compare` 先最大化匹配数量，同一机位、会话、计数线和方向内有多种配对时，再最小化总时间偏差。按超过容差的时间间隔分段。单段参考数与候选数的乘积超过 65,536 时，按时间顺序匹配最早可配对事件以限制开销。复核 M-30 的配置 5 时，匹配数仍为 167，平均绝对时间偏差从 69.1 ms 降到 29.8 ms。变化来自配对方式，网关记录的事件时间没有改动。

### 实时队列与断流

`scripts/video.py --queue-aware --fps 12.5` 适用于 RTSP 或 `--live-replay`。每路最多保留一帧等待推理。队列忙时，在分配帧号前跳过当前图像，位置空出后按原始媒体时间采样。超过 `max_gap_us` 仍记录缺测。该选项与 `--adaptive-fps` 互斥。优先降低确认延迟时，建议先测自适应采样。

[一次完整的 Urban1 实时回放](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/queue-v6.json)使用 23,435 帧原始图像，每个模型同时运行三种策略并共享四个逻辑 CPU，每路一个推理线程。采样上限为 12.5 fps。实时接收使用配置 5，表中 F1 和计数 WAPE 来自配置 6 对原始记录的复测。延迟为采集时最后至多 4,096 个样本从解码到入库确认的 P95。

| 模型 | 采样 | 入库帧 | 编号后丢帧 | P95 | F1 | 计数 WAPE |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Tiny | 固定 | 8,188 | 3,530 | 278 ms | 0.014 | 99.31% |
| Tiny | 自适应 | 6,753 | 0 | 140 ms | 0.913 | 2.08% |
| Tiny | 队列余量 | 8,190 | 0 | 262 ms | 0.917 | 1.39% |
| S | 固定 | 2,208 | 9,510 | 629 ms | 0 | 100% |
| S | 自适应 | 1,901 | 3 | 730 ms | 0.413 | 68.75% |
| S | 队列余量 | 2,205 | 0 | 981 ms | 0.600 | 54.17% |

Tiny 按队列余量采样时，编号前共跳过 15,245 帧，其中 11,181 帧因队列忙跳过。`pressure_skipped_frames` 是 `policy_skipped_frames` 的子集，`decoder_queue_drops` 只统计编号后被挤掉的帧。S 在相同策略下最长采样间隔为 680 ms，仍有大量车辆在两次采样间驶过计数线。

双路 720p RTSP 使用 Tiny 和配置 6。队列余量模式将连接探测限制在 200 ms 和 256 KiB，减少启动阶段集中解码导致的空档。故障测试主动断开街景流一次，要求街景连接两次、夜间连接一次，全部已采样帧得到确认，且无队列丢帧或额外缺测。网关在最后一帧后检测到的正常停源超时单独记录。实测两路入库 282、234 帧，解码到确认 P95 为 201、200 ms。现场机位验证仍待完成。

### 复现配置 6

原生构建后，前两项无需视频素材。第三项使用 GRAM-RTM 开发包，因 M-30 未通过而返回 3，保留完整差异报告。

~~~sh
python3 scripts/verify.py --bundle-schema 6 --output _build/acceptance/integration-6
python3 scripts/verify.py --suite bundle-switch --bundle-schema 6 --output _build/acceptance/switch-6
python3 scripts/verify_crossings.py --candidate-schema 6 --roads --legacy-road-clock --output _build/acceptance/roads-6
~~~

准备好下文的 Urban1 归档和 Tiny 权重后，可用以下命令在配置 6 上重新采集三路记录。脚本按队列余量模式的越线结果返回退出码。机器负载会影响采样点。复用已有三路记录时，用 `--reuse-recordings` 和记录目录替换 `--images` 及其路径。

~~~sh
python scripts/gram_live.py --labels _build/data/gram-labels.zip --images _build/data/urban1.zip \
  --detector yolox-tiny --model _build/data/yolox_tiny.onnx --threads 1 --fps 12.5 \
  --queue-aware --bundle-schema 6 --motion-rule examples/urban1-motion.json --output _build/live-tiny-6
~~~

[网关实测、运行条件与全量复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/gateway-v6.json)

## 越线配置版本 5

建议先用 [Urban1 的 YOLOX-Tiny 配置](examples/urban1-v5.json) 复测。在自有机位上使用时，按画面重画计数线和区域，核对模型哈希。在已有配置副本中设置 `schema_version` 为 `5` 即可启用，输入继续使用 DetectionFrame v1。

配置 5 按相邻观测的媒体时间差估计车辆位置，并按类别、框尺寸和预测位置做一对一匹配。预测只用于关联。越线点和时间来自实测框底边中心与有限线段的交点。至少需要三次连续观测，起止位置都要离开线边的缓冲带，车辆中心也要沿穿越方向移动。

- 新轨迹和确认帧的置信度至少为 0.25。已有轨迹可以使用分数达到 0.10 的观测继续关联。两者都受配置的 `minimum_score` 下限约束。
- 默认 `stable_frames=2`。快速车辆的三次观测跨度达到 200 ms、两步都向目标侧移动且位移足够时，允许在首个越线后的观测确认。设置为 3 或更高时，按指定的目标侧样本数确认。待确认时间最长为 1 秒和 `stable_frames × max_gap_us` 中较大的一项，包含在线上停留的时间。
- 目标缺测、序号跳变、分段或断流会清除越线证据。仅在同一 `bundle_id`、机位、会话和 `segment_first_seq` 内解释越线 `track_id`。区域占用继续使用配置 4 的 MBMOT 轨迹，不能按该编号关联两类数据。

### 同一批检测框的升级结果

Urban1 使用 144 个参考事件，按原阈值比较配置 4 和 5。F1 至少为 0.90，计数 WAPE 至多为 10%，相比基线的整体和各片段退化都不能超过 2 个百分点。判定使用未舍入的数值。确认延迟为媒体时间差。

| 模型 | fps | F1 从配置 4 到 5 | 配置 5 误计 / 漏计 | 配置 5 计数 WAPE | 确认 P95 | 升级判定 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| YOLOX-Tiny | 5 | 0.571 → 0.906 | 7 / 19 | 8.33% | 450 ms | 通过 |
| YOLOX-Tiny | 12.5 | 0.749 → 0.906 | 13 / 14 | 2.08% | 298 ms | 通过 |
| YOLOX-Tiny | 25 | 0.760 → 0.908 | 10 / 16 | 4.17% | 313 ms | 通过 |
| YOLOX-S | 5 | 0.550 → 0.924 | 5 / 16 | 7.64% | 415 ms | 通过 |
| YOLOX-S | 12.5 | 0.784 → 0.896 | 10 / 19 | 10.42% | 313 ms | 两项未达标 |
| YOLOX-S | 25 | 0.785 → 0.926 | 8 / 13 | 7.64% | 302 ms | WAPE 较基线上升 6.25 个百分点 |

复用[两轮带标注的实时回放记录](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/labeled-live-replay.json)，保留原始时间戳和队列缺帧。Tiny 自适应两轮 F1 分别为 0.9003、0.9220，计数 WAPE 分别为 2.08%、4.86%，均通过。Tiny 固定采样的 F1 只有 0.279、0.188。YOLOX-S 两种采样方式都未通过。首轮 Tiny 自适应的区域占用错误时长占比为 23.48%，与配置 4 的局部运动过滤结果一致。两轮均来自同一段录像。

M-30 和 M-30-HD 使用 GRAM-RTM 开发包随附的检测记录，沿用 Urban1 的归一化线段和 25 fps 名义时基。原始检测分数超过 1 的按 1 处理。M-30-HD 的 233 次参考越线在三档采样下均通过，5 fps 的 F1 为 0.950，计数 WAPE 为 9.44%。M-30 有 253 次参考越线，5 fps 漏掉 86 次，三档都未通过。两个机位使用的检测器与 Urban1 的 YOLOX 不同。

在相同时间点改用人工标注框，M-30 在 5 fps 下的漏计从 86 次降到 14 次，12.5 和 25 fps 下的 253 次越线均匹配。该机位需要同时检查检测框质量和稀疏采样下的轨迹关联。

全量 20 组有标注的记录中 9 组通过。人工框对照和[夜间目视估计](examples/night-review.json)单列在 `diagnostic_only`。夜间取公开录像前 60 秒，93 个越线时刻由 AI 查看原视频缩略图估计，尚无人独立复核。它们可用于回看漏计片段，不计入验收通过数。

四路合成检测框各 10 fps、每帧 24 框，按实际节奏运行 180 秒，7,200 帧全部提交，请求至确认 P95 所在区间上界为 20 ms。另用两路本地 720p RTSP 流、Tiny 自适应上限 5 fps 测试，街景流断开后重连，夜间流在此期间继续推进。两路解码到确认 P95 分别为 86.0、83.3 ms。街景队列丢了 2 帧。独立夜间标注的后续结果见[配置 7 复测](#夜间独立标注复测)。现场机位仍需单独验证。

[逐组越线数据](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/crossings-v5.json) · [运行环境、网关结果和复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/gateway-v5.json)

### 复现配置 5

完成原生构建后，以下两项无需下载数据集。第二项依次载入配置 1 至 5，再回滚到 1，检查历史事件 ID。

~~~sh
python3 scripts/verify.py --bundle-schema 5 --output _build/acceptance/integration-5
python3 scripts/verify.py --suite bundle-switch --bundle-schema 5 --output _build/acceptance/bundle-switch
~~~

按[来源](#来源)准备开发包与 Urban1 图像归档，安装视频适配器依赖。以下命令只推理 5 fps 对应的帧。已生成原帧率记录时，也可以直接将其传给 `--urban1-tiny`。

~~~sh
python scripts/fetch-demo.py --detector yolox-tiny
python scripts/gram.py --labels _build/data/gram-labels.zip \
  --images _build/data/urban1.zip --detector yolox-tiny --model _build/data/yolox_tiny.onnx \
  --sample-stride 5 --output _build/urban1-tiny-5
python scripts/verify_crossings.py --urban1-tiny _build/urban1-tiny-5/detections.ndjson \
  --strides 5 --output _build/acceptance/tiny-5
~~~

只需开发包即可复测另两个机位。脚本对配置 4、5 使用相同的输入，再按同一时间轴回放人工框。默认采样步长为 5、2、1。每组的 `*-compare.json` 含漏计和误计时刻，汇总保存在 `results.json`。任一有标注的检测记录未通过时返回 3，输入或执行错误返回 2。

~~~sh
python3 scripts/verify_crossings.py --roads --output _build/acceptance/roads
~~~

在下文的 `scripts/gram_live.py` 命令中增加 `--bundle-schema 5 --motion-rule examples/urban1-motion.json`，即可在实时队列中使用相同的配置。全量复测命令见[网关报告](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/gateway-v5.json)的 `reproduction` 字段。重新运行实时队列时，机器负载会影响采样点和丢帧数。

## 源帧率接入与复验

`scripts/video.py --fps source` 按每个不同的源 PTS 取样。数字帧率按媒体时间限速。同一录像换帧率写入同一个事件库时，使用不同的 `--session-id`。RTSP 解码队列满时丢弃最早的待处理帧，保留序号缺口来截断越线证据。适配器报告队列丢帧数和比例，方便按现场算力选择帧率。

RTSP 可用 `--fps 12.5 --adaptive-fps` 按处理能力调整采样。数字帧率为上限，适配器从 2 fps 与上限中的较小值起步。它用推理和提交的耗时降低过载时的目标帧率，在处理速度恢复后逐步提高。断流重连会保留耗时估计，并从新会话的媒体时间重新采样。

摘要中的 `policy_skipped_frames` 统计编号前按采样策略跳过的帧，`decoder_queue_drops` 统计编号后被队列挤掉的帧，其中 `decoder_queue_startup_drops` 是每次连接首次送入推理前的丢帧。实际入库帧数见 `acknowledged_frames`，采样稀疏会影响越线确认和区域占用的观测密度。网关继续依据序号缺口和配置的 `max_gap_us` 记录缺帧。

YOLOX-Tiny 固定输入 416×416，YOLOX-S 固定输入 640×640。切换模型时，将网关配置的 `model_sha256` 改为所用权重的哈希，并给适配器传入对应的 `--detector`。 [官方 YOLOX ONNX 权重](https://github.com/Megvii-BaseDetection/YOLOX/releases/tag/0.1.1rc0)

用下列命令下载 YOLOX-S 权重并校验 SHA-256。配好官方 Urban1 图像包后做一次原帧率推理。脚本顺序读取 ZIP，限制并行推理队列，按帧号写出结果。之后可以复用同一份检测记录做低帧率对照。复用时核对权重哈希和所需时间点，保留时间戳并重新编排样本序号。

~~~sh
python scripts/fetch-demo.py --detector yolox-s --night
python scripts/gram.py --labels _build/data/gram-labels.zip \
  --images _build/data/urban1.zip --model _build/data/yolox_s.onnx --detector yolox-s \
  --sample-stride 1 --workers 8 --threads 1 --compare-bundle-versions \
  --exe "$exe" --output _build/yolox-s-25fps
python scripts/gram.py --labels _build/data/gram-labels.zip \
  --reuse-detections _build/yolox-s-25fps/detections.ndjson \
  --model _build/data/yolox_s.onnx --detector yolox-s --sample-stride 2 \
  --compare-bundle-versions --exe "$exe" --output _build/yolox-s-12.5fps
~~~

用公开日间和夜间录像验证两路实时接入，并记录每路的队列丢帧和入库确认延迟。延迟超过验收目标时，脚本仍写出 `rtsp.json`，并返回退出码 3。可以用 `--rtsp-publisher-cpus` 将 FFmpeg 模拟摄像头的编码负载放到独立的 CPU 上。

~~~sh
python scripts/verify.py --suite rtsp --bundle-schema 2 --rtsp-detector yolox-s \
  --rtsp-fps 12.5 --mediamtx mediamtx --ffmpeg ffmpeg --output _build/rtsp-yolox-s
~~~

增加 `--rtsp-adaptive-fps` 可对照自适应模式，并从报告的 `gateway_gap_counts` 读取网关实际记录的缺帧和断流次数。

配置 3 的双路 720p 测试将接入、推理和网关限制在 4 个逻辑 CPU，使用 YOLOX-S，每路请求 12.5 fps。固定和自适应各测两轮。开启自适应后，累计队列丢帧由 938 降到 2，网关的 `missing_frames` 由 284 降到 2。确认帧数从 297 降到 251，各路的解码到入库确认 P95 从 503–533 ms 升到 672–699 ms。两轮均记录断流并以新会话恢复。 [自适应采样实测与复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/adaptive-rtsp.json)

固定 Urban1 的 144 个参考越线事件、统计线和匹配容差，分别比较三档采样率。每档的配置 1 和 2 使用同一份检测框。

| 权重 | 采样 fps | 配置 1 F1 | 配置 2 F1 | 配置 2 计数 WAPE | 配置 2 误计 |
| --- | ---: | ---: | ---: | ---: | ---: |
| YOLOX-Tiny | 5 | 0.337 | 0.561 | 0.139 | 56 |
| YOLOX-Tiny | 12.5 | 0.699 | 0.606 | 1.069 | 164 |
| YOLOX-Tiny | 25 | 0.625 | 0.518 | 1.778 | 259 |
| YOLOX-S | 5 | 0.256 | 0.401 | 0.458 | 139 |
| YOLOX-S | 12.5 | 0.473 | 0.456 | 1.931 | 293 |
| YOLOX-S | 25 | 0.395 | 0.347 | 3.396 | 498 |

两种权重在三档采样率下的越线 F1 都低于 0.90。Tiny 配置 2 在 25 fps 匹配了 141 个参考事件，同时产生了 259 个误计。

两路 720p RTSP 的独立复测均通过断流恢复。将模拟摄像头的编码放到独立 CPU，并将接入、推理和网关限制在 4 个逻辑核时，Tiny 在每路请求 12.5 fps 的测试中，解码到入库确认 P95 分别为 215.1 ms 和 223.9 ms，队列丢帧为 8.6% 和 5.5%。YOLOX-S 在同档帧率的队列丢帧约为 74%。

[完整实测与复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/high-rate.json)

## 带标注的实时回放

`scripts/video.py --live-replay` 让本地录像按源时间进入容量为两帧的实时队列。可同时传入 `--adaptive-fps --fps 12.5` 测试推理过载时的采样。对同一网关重复回放同一文件时，每次传入新的 `--session-id`。

使用 GRAM-RTM 开发包和 Urban1 图像归档，执行以下命令同时运行固定采样和自适应采样。脚本将原始 JPEG 按帧号封装为 25 fps 的临时视频，使用独立的网关数据库。全片回放约 16 分钟，另需约 1.1 GB 临时空间。

~~~sh
python scripts/fetch-demo.py --detector yolox-tiny
python scripts/gram_live.py --labels _build/data/gram-labels.zip \
  --images _build/data/urban1.zip --detector yolox-tiny --model _build/data/yolox_tiny.onnx \
  --fps 12.5 --threads 1 --output _build/live-tiny
~~~

脚本按自适应流的越线门槛返回退出码，未达标时仍写出 `results.json`。用 `--reuse-recordings _build/live-tiny` 替换 `--images _build/data/urban1.zip` 可复用两条检测记录。每条记录另用相同时间戳和序号缺口回放人工框，检查采样与跟踪对结果的影响。详细的越线匹配和漏计见 `fixed-score.json` 与 `adaptive-score.json`。

`empty_region_detections` 帮助复核占用分歧。脚本在标注为空闲的采样帧中，按检测框底边中心统计区域内最常出现的三个 30×30 像素网格，记录网格左上角坐标、帧数和首次出现的 `first_pts_us`。同一帧内同一网格计一次。这项统计取自跟踪前的检测框，时长误差取自跟踪后的占用结果。

两轮本地回放都使用配置 3、每路 12.5 fps 上限、144 个参考越线事件和 937.36 秒占用标注。同一模型的两路适配器和网关共享 4 个逻辑 CPU。表中范围为两轮实测的最小值和最大值。

| 模型 | 采样 | 队列丢帧 | 越线 F1 | 计数 WAPE | 有效观测秒数 |
| --- | --- | ---: | ---: | ---: | ---: |
| YOLOX-Tiny | 固定 | 2,088–2,257 | 0.115–0.166 | 0.910 | 576.40–603.84 |
| YOLOX-Tiny | 自适应 | 0–2 | 0.687–0.740 | 0.153–0.160 | 936.96–937.28 |
| YOLOX-S | 固定 | 9,116–9,152 | 0 | 1.000 | 0.08–0.16 |
| YOLOX-S | 自适应 | 0 | 0.141–0.152 | 0.903–0.917 | 937.12–937.32 |

两种模型均未达到越线部署门槛。自适应模式下，Tiny 的占用判断有 71.86%–71.90% 的观测时间与标注不符，同一时间轴换成人工框后降到 3.42%–3.57%。首轮 Tiny 有 5,729 帧标注为空闲，其中 5,499 帧在左上角为 (30, 210) 的网格内出现车辆框。可从首帧复核画面左侧车辆与标注的对应关系。 [两轮逐项数据与复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/labeled-live-replay.json)

### 用同一批检测框比较占用规则

完成上面的回放后，可以直接复用检测记录，无需再次推理。

~~~sh
python scripts/gram_live.py --labels _build/data/gram-labels.zip \
  --reuse-recordings _build/live-tiny --detector yolox-tiny --model _build/data/yolox_tiny.onnx \
  --fps 12.5 --threads 1 --motion-rule examples/urban1-motion.json --output _build/motion-tiny
~~~

指定 `--motion-rule` 后，`results.json` 的 `occupancy` 保存所选规则的结果。`occupancy_controls.presence` 对照配置 3 的全部在场车辆。若规则指定了矩形，`occupancy_controls.whole_region` 还会用同一位移和时长对整个区域过滤。脚本逐条核对越线匹配、确认延迟统计、时间轴和观测覆盖。越线未达标时依然退出 3。

以下为 Urban1 两轮自适应采样的结果。占用错误时间占比等于误报与漏报时长之和除以有效观测时长。每条记录均观测到至少 936.96 秒，标注总长为 937.36 秒。

| 模型 | 统计范围 | 误报（秒） | 漏报（秒） | 占用错误时间占比 |
| --- | --- | ---: | ---: | ---: |
| YOLOX-Tiny | 全部在场车辆 | 671.68–671.84 | 1.64–2.08 | 71.86%–71.90% |
| YOLOX-Tiny | 全区域检查运动 | 168.32–169.04 | 94.88–98.52 | 28.17%–28.47% |
| YOLOX-Tiny | 仅指定矩形检查运动 | 207.44–208.08 | 12.60–12.84 | 23.48%–23.57% |
| YOLOX-S | 全部在场车辆 | 660.08–661.16 | 4.00–4.96 | 70.86%–71.07% |
| YOLOX-S | 全区域检查运动 | 133.32–138.96 | 149.32–159.76 | 30.76%–31.27% |
| YOLOX-S | 仅指定矩形检查运动 | 158.80–166.80 | 42.56–45.32 | 21.78%–22.34% |

指定矩形后，两种模型相对原规则都减少了误报，也漏掉了更多真实占用时间。路口排队和停车位统计需要保留静止车辆，应按机位选择规则。示例矩形根据 Urban1 画面和首轮记录划定，两轮使用同一段视频，尚未验证其他机位。固定采样的 YOLOX-S 仅有 0.08–0.16 秒有效观测，不能据此判断效果。

两种采样方式共 8 条记录、44,364 帧，三种规则下的越线匹配结果一致。两种模型的自适应越线表现仍未达到部署门槛。详见[逐条对照数据和复现命令](https://github.com/python123-ops/moon-vision-events/blob/v0.4.0/verification/motion-occupancy.json)。

另用四路合成检测框单独测试网关，每路 10 fps、每帧 24 个框。配置 3、4 依次各运行 60 秒，均提交 2,400 帧，未出现拒收和缺测。HTTP 请求至提交确认的 P95 所在区间上界分别为 16 ms 和 14 ms。另一次配置 4 测试与离线评分同时运行，区间上界为 30 ms。该测试不含解码和推理，每种条件只测一次。

## 来源

- 复用 [MBMOT 0.3.1](https://github.com/python123-ops/mbmot/releases/tag/v0.3.1) 的跟踪和空间状态以及 [MoonDetEval 0.2.2](https://github.com/python123-ops/moondeteval/releases/tag/v0.2.2) 的检测指标。新增功能为多路接入、带证据的有限线段事件、投递事务和业务事件级验收。
- 演示素材为 Wikimedia Commons 的 Street traffic.webm 和 Cars driving at night.webm。原作者在素材页列为 YouTube Editor，许可 CC BY 3.0。演示按原始时间采样，RTSP 核验对素材做了缩放和转码。 [白天录像](https://commons.wikimedia.org/wiki/File:Street_traffic.webm) · [夜间录像](https://commons.wikimedia.org/wiki/File:Cars_driving_at_night.webm)
- 预训练模型来自 ONNX Model Zoo，页面标注 Apache-2.0。学术评测用 Universidad de Alcalá 发布的 GRAM-RTM，作者要求仅用于测试。数据通过来源地址下载。 [模型卡](https://huggingface.co/onnxmodelzoo/ssd_mobilenet_v1_12) · [GRAM-RTM](https://gram.web.uah.es/data/datasets/rtm/index.html)

本项目原创代码采用 [Apache-2.0](LICENSE)。模型、录像、评测数据的使用条件以及镜像中的上游声明见[第三方来源与分发说明](THIRD_PARTY.md)。
