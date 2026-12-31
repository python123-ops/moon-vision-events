# Moon Vision Events 结项与验收

Moon Vision Events 从固定机位的逐帧检测结果中提取车辆越线事件，记录方向、时间和证据帧，按区域统计占用和缺测。网关保存事件与投递进度，工作台可复核录像、导出班次报表，并比较新旧配置。

## 2026 年 12 月交付版本

- **完整源码**使用 [`acceptance-2026-12`](https://github.com/python123-ops/moon-vision-events/tree/acceptance-2026-12) 标签，包含工作台、RTSP 适配器、命令行程序、测试和回放报告。与正式版相比，结项快照增加了多档时限报告导入和逐次确认延迟复算，修复了首次查询失败后的自动刷新及断流重连问题。
- **MoonBit 库**使用 [Mooncakes 0.4.0](https://mooncakes.io/docs/python123-ops/moon-vision-events)。[GitHub Release](https://github.com/python123-ops/moon-vision-events/releases/tag/v0.4.0) 提供同版本模块 ZIP 和校验文件。该 ZIP 的 134 个文件均与结项源码中的对应文件一致。
- **验证范围**包括 Linux x86-64 原生构建、配置 1–18 回放、恢复与回滚、Chrome 和 Edge 工作台操作。现场部署仍需按机位标定并实测，详见[录像结果与适用范围](#录像结果与适用范围)。

## 快速复现

有 Docker Compose 的 Linux x86-64 主机可以直接运行工作台。首次构建需要联网获取工具链和依赖，演示不需要摄像头或外部视频。

~~~sh
git clone --branch acceptance-2026-12 --depth 1 https://github.com/python123-ops/moon-vision-events.git
cd moon-vision-events
docker compose run --build --rm --service-ports acceptance
~~~

打开[本地工作台](http://127.0.0.1:8787/)，依次核对以下结果。

1. 在「班次对账」核对 3 条事件。点击第一条事件的媒体时间，再点「播放合成录像」，播放器会定位到 0.400 秒的确认帧。
2. 在「机位验收」选择「排队起步」。候选配置的 P95 为 933.760 毫秒。时限为 900 毫秒时显示「需复核」，改成 1000 毫秒后显示「可切换」。也可通过「导入验收 JSON」选择仓库里的 [latency-v18.json](verification/latency-v18.json) 重现两档结果。
3. 在「模型对比」导入 [entry-audit-v18.json](verification/entry-audit-v18.json)。工作台按基线 18 次、候选 17 次确认记录复算延迟，候选 P95 为 157807 微秒。详见[逐次确认延迟](CAMERA-AUDIT.md#按计数线检查确认延迟)。

按 Ctrl+C 结束演示。若只需自动验证，可用 `docker compose run --build --rm acceptance --check`，运行后容器会退出。没有 Docker 时，可按[原生验证步骤](#从干净的源码副本验证)运行。要复现发布时的工作台，将克隆命令中的标签改为 `v0.4.0`。

## 发布版本核对

| 检查项 | 核对方式 |
| --- | --- |
| 1. 实现语言与工具链 | [MoonBit 源码](src)实现跟踪、计数、存储、投递与审计。[安装脚本](scripts/install-moon.sh)固定 `moonc v1.0.0-rc3+59b6157b9`，执行 `moonc -v` 可核对版本。 |
| 2. 公开仓库与提交 | 查看[结项源码](https://github.com/python123-ops/moon-vision-events/tree/acceptance-2026-12)及[提交记录](https://github.com/python123-ops/moon-vision-events/commits/acceptance-2026-12/)。 |
| 3. 核心功能 | [引擎](src/engine)、[网关](src/cmd)、[评测](src/evaluation)和[报告](src/report)分别负责事件生成、持久化与服务、匹配和切换判定。 |
| 4. 安装与使用 | [README](README.md)说明构建、工作台、视频适配器和 HTTP 接入。[包使用指南](PACKAGE.md)提供可执行代码及 0.3.1 升级说明。 |
| 5. 持续集成 | [Validate 工作流](.github/workflows/validate.yml)执行格式检查、静态检查、构建、测试、注册表安装验证和浏览器回归。查看[运行记录](https://github.com/python123-ops/moon-vision-events/actions/workflows/validate.yml)。 |
| 6. 最小示例 | [独立示例](examples/consumer)只需合成的 7 帧检测框。执行 `bash scripts/verify_consumer.sh --published` 应输出 `line.crossed count=1 direction=left_to_right pts_us=250000 confirmed_us=400000 evidence=3-5`。 |
| 7. 测试 | 结项快照通过 189 项 MoonBit 测试、105 项 Python 测试和 8 项独立调用测试。Python 套件包含正式版的 101 项测试和新增的 4 项 RTSP 回归测试。[集成检查](scripts/verify_acceptance.sh)另行验证回放、断流、故障恢复和回滚。 |
| 8. 包发布 | [Mooncakes](https://mooncakes.io/docs/python123-ops/moon-vision-events) 的模块名为 `python123-ops/moon-vision-events`。在已有 MoonBit 模块内执行 `moon update` 和 `moon add python123-ops/moon-vision-events@0.4.0`。 |
| 9. 许可证 | 原创代码采用 [Apache-2.0](LICENSE)。[第三方声明](THIRD_PARTY.md)列出依赖和素材来源。源码和模块包均不分发评测原片或模型权重。 |

## 核心功能与预期结果

| 要验证的内容 | 入口与预期结果 |
| --- | --- |
| MoonBit 库 | [最小示例](examples/consumer/main.mbt)处理七帧输入，越线时刻为 250,000 微秒，400,000 微秒时确认 |
| 事件对账 | [工作台](README.md#一条命令体验工作台)提供班次查询、录像定位、区域占用、缺测与 CSV 导出 |
| 机位配置切换 | [逐线检查](CAMERA-AUDIT.md#切换前逐条检查计数线)给出合成样例的通过判定和真实夜间片段的失败原因 |
| 确认延迟 | 工作台打开「机位验收」中的「排队起步」，同一片段的 [P95 为 933.760 毫秒](verification/latency-v18.json)，900 毫秒时需复核，1000 毫秒时可切换 |
| 漏计追溯 | 工作台打开「机位验收」中的「公交车折返」，[两条轨迹](verification/bus-review-v17.json)分别对应 3 次和 4 次漏计 |
| 输入完整性 | [覆盖率检查](CAMERA-AUDIT.md#定位观测缺口)截去演示的末帧，两个区域均显示 100 毫秒观测缺口 |
| 崩溃恢复和回滚 | [配置 18 恢复报告](verification/recovery-v18.json)记录 24 条唯一回执、恢复后积压为零。[配置切换报告](verification/switch-v18.json)记录从 18 回滚到 1 后保留的 42 条事件 |
| 真实录像 | [起步确认和侧边误计](CROSSING-AUDIT.md#配置-18-的起步确认与侧边误计)给出两种模型的逐段结果、剩余错误与复现方法 |

## 从干净的源码副本验证

使用 Linux x86-64、GCC、OpenSSL 开发头文件和 Python 3.12。按 [README](README.md#原生构建和回放) 安装固定版本的工具链。以下检查不需要摄像头、模型文件或下载评测录像。第一次解析工具链和包依赖需要联网。

~~~sh
moonc -v
moon update
moon fmt --check
moon check --target native --deny-warn
moon test --target native --deny-warn
moon build --target native --release --deny-warn
python3 -m unittest discover -s scripts -p 'test_*.py'
bash scripts/verify_consumer.sh --packaged
bash scripts/verify_acceptance.sh
~~~

[验证脚本](scripts/verify_acceptance.sh)与 [GitHub Actions](.github/workflows/validate.yml) 使用同一套回放和集成检查。配置 1–18 均检查历史回放，配置 8–18 均检查恢复和切换。部分故意截短或漏计的样例应返回 3，脚本会核对具体失败原因。需要打开工作台时，在完成原生构建后运行 `python3 scripts/acceptance.py --clips`。

结项复测使用合成输入和仓库内的审计记录。以下文件由验证脚本写入 `_build/verification/`，可用来核对本次运行的结果。

| 输出文件 | 结项复测结果 |
| --- | --- |
| `demo/acceptance.json` | 24 帧、3 个会话、3 条唯一回执。重复提交未重复入账，跨缺帧误计和待投递数均为 0 |
| `budget-900.json`、`budget-1000.json` | 同一片段分别为 `review` 和 `ready`，与[两档时限报告](verification/latency-v18.json)一致 |
| `recovery-v18/recovery.json` | 恢复后收到 24 条唯一回执，待投递数为 0 |
| `bundle-switch-v18/bundle-switch.json` | 依次切换至配置 18 再回滚到 1，保留 42 条事件，事件 ID 不变 |

如未安装视频依赖，Python 单测会跳过 PNG 区域图解码。按 [README](README.md#原生构建和回放) 安装 `requirements.txt` 可在本地运行全部测试。[主分支 CI](https://github.com/python123-ops/moon-vision-events/actions/workflows/validate.yml) 还会在装有视频依赖的容器中执行区域图测试，并检查 Docker Compose 和浏览器复核流程。打包测试从 ZIP 解压后运行独立调用项目。运行 `bash scripts/verify_consumer.sh --published` 则从 [Mooncakes](https://mooncakes.io/docs/python123-ops/moon-vision-events) 安装 0.4.0，核对版本和两份使用说明，再用独立项目测试公开 API 和最小示例。

## 验证正式发布包

在结项标签或 v0.4.0 的 Git 工作树中运行 `bash scripts/prepare_release.sh`。脚本从 HEAD 导出干净副本，核对 CLI 版本、安装命令、模块文件、许可证及文档链接，并在独立工程里运行 ZIP 中的示例。产物位于 `_build/release/`，同名 JSON 记录提交、包版本、文件数与本次打包的 SHA-256。结项快照生成的文件名同时包含提交和包摘要的前 12 位，便于区分不同提交生成的相同模块包。脚本不上传文件。候选版本会在独立副本中预演，输出位于 `_build/release-preview/`。

[GitHub Release](https://github.com/python123-ops/moon-vision-events/releases/tag/v0.4.0) 中的模块 ZIP 供库用户使用，完整源码包含工作台、视频适配器和回放报告。下载模块 ZIP 和 `SHA256SUMS` 到同一目录后，用 `sha256sum -c SHA256SUMS` 核对下载内容。也可以把 ZIP 放到仓库根目录，在已安装工具链的环境运行以下检查。

~~~sh
bash scripts/verify_consumer.sh --archive python123-ops-moon-vision-events-0.4.0.zip
~~~

## 录像结果与适用范围

以下数据来自随仓库发布的录像评测报告。结项复测核对了审计结果，未重新运行整套视频推理。

配置 17 与 18 在 31 段 UA-DETRAC 固定机位录像上对照。两种模型、不同帧率合计 84 组、63,738 个输入帧次。排除重复统计的夜间 12.5 fps 回放后，原有 1,298 条匹配全部保留，误计从 22 次降到 21 次，漏计仍为 100 次。具体分组和复测命令见[配置 18 的回放记录](CROSSING-AUDIT.md#配置-18-的起步确认与侧边误计)。

| 联合检查 | YOLOX-Tiny | YOLOX-S |
| --- | --- | --- |
| 原有 22 段，原采样 | [16/22](verification/passage-tiny-v18.json) | [17/22](verification/passage-s-v18.json) |
| 新增 9 段，原采样 | [6/9](verification/unseen-tiny-v18.json) | [6/9](verification/unseen-s-v18.json) |
| 新增 9 段，补采真实末帧 | [8/9](verification/endpoints-tiny-v18.json) | [8/9](verification/endpoints-s-v18.json) |

整段通过要求每个连续标注区间同时通过越线与占用检查。MVI_40851 的 Tiny 误计从 2 次降至 1 次，MVI_40854 两种模型仍各漏计 7 次。CI 会核对未通过样例的具体失败原因。上述录像参与了规则开发，新机位需用独立录像验证。

现有实时链路证据来自[本地双路 RTSP 回放](verification/rtsp-v10.json)。现场摄像机、现场网络和生产接收端尚未联合实测。项目采用 [Apache-2.0](LICENSE)，依赖、原始数据和模型来源见[第三方声明](THIRD_PARTY.md)。

---

## v0.2.0 历史验收报告

本版面向固定机位车辆流量核对。运营人员按班次查越线、定位录像并导出，算法人员在相同帧上比较规则和检测器。配置 7 作为验收演示入口。配置 8 在 Urban1 的运动过滤区域减少误报，漏报有所增加。两段新增日间片段中，只有一段同时通过越线和占用检查。接入现场前仍需按机位复核。

## 从一次越线到一张班次报表

~~~mermaid
flowchart LR
    A[RTSP 或录像] --> B[Python 解码和检测]
    B --> C[DetectionFrame v1]
    D[第三方检测服务] --> C
    subgraph M[MoonBit 原生网关]
        C --> E[校验与会话分段]
        E --> F[MBMOT 关联与空间状态]
        F --> G[有限线段确认与区域计时]
        G --> H[(SQLite 事件和投递队列)]
        C --> I[回放与版本评测]
        J[参考标注] --> I
    end
    H --> K[班次对账与证据复核]
    H --> L[Webhook 接收端]
    I --> K
~~~

[MBMOT](https://github.com/python123-ops/mbmot) 提供跟踪和空间状态，[MoonDetEval](https://github.com/python123-ops/moondeteval) 提供框级评测。本项目在 MoonBit 中实现连续段管理、越线证据与时刻插值、按观测时长统计占用、持久化与补发、班次查询和事件级版本比较。输入只含检测框时同样可用。AI 工具参与了代码、测试、文档和演示材料制作。实测值来自下列可复跑的检查，合成短片用于解释输入与输出。

### 现场演示

按 [README](README.md) 启动合成演示，打开[本地工作台](http://127.0.0.1:8787/)。[配置文件](examples/acceptance-v7.json)中模型标识取自字符串 `synthetic-gate-v1` 的 SHA-256。24 帧输入由脚本生成，演示未运行目标检测器。

1. **班次对账。** 选择 gate，核对 3 个会话、左到右 2 次、右到左 1 次、待投递 0。导出 CSV 和 JSON，可按事件 ID 关联接收端。方向以有向线段为准。
2. **录像复核。** 点击 edge 的媒体时间，选择「播放合成录像」。越线约在 0.2625 秒，确认在 0.4 秒，证据覆盖第 3 至 5 帧。绑定本地原录像时，页面检查尺寸和确认时间范围。切换机位或会话会解除原绑定，来源仍需人工核对。
3. **占用与缺测。** 打开 resume 的会话观测。第 4 帧缺失，两个连续段合计观测 1 秒。缺帧处的位移不计越线。后续折返计 1 次。两个区域分别统计，不能将缺测时间计为空闲。回放结束后可出现机位离线和新的超时记录。
4. **模型对比。** 载入演示对比。固定输入轨迹，配置 6 命中 2 条，配置 7 命中 3 条。检查恢复的 edge 标注和证据帧。也可导入原生 `compare` 的完整 JSON。合成演示的分数只检验这三个用例。

[演示结果](verification/acceptance-v7.json)还核对了重复提交、三条 Webhook 回执和分页汇总。[第三方客户端](examples/shift_report.py)只用 Python 标准库。浏览器测试需启动上述演示、安装 Chrome 和 Playwright，然后运行 `python scripts/verify_workbench.py`。该脚本在桌面宽度检查导出、证据定位、解绑、双区域、报告解析和错误处理，在 390 像素宽度检查四页是否溢出。

## 区域占用

配置 8 保留配置 7 的越线规则。对配置了 `motion` 的区域，同一轨迹需要两段位移都达到阈值，方向夹角不超过 45°，且第二段在第一段失效前发生，才激活运动占用。激活后按媒体时间短暂保留。离开局部过滤区需连续满足 `stable_frames`，抑制边界抖动。缺测仍截断连续段。普通区域不启用该过滤。

项目为这次对比设定三个门槛。观测覆盖率至少 99%，错误时间占比至多 10%，窗口占用比例平均绝对误差（MAE）至多 0.10。错误时间占比以误报与漏报时长之和除以有效观测时长。窗口 MAE 对每个有观测的窗口等权，单个窗口内误报与漏报可能抵消。工具另列两类错误各自最严重的五个窗口。

[Urban1、YOLOX-Tiny](verification/occupancy-v8.json)使用同一批录制的检测结果，源帧率 25 fps，采样上限 12.5 fps。两版使用[相同的区域与阈值](examples/urban1-motion.json)，逐项核对录制摘要、帧时间、缺测、越线和确认延迟。该录像参与了规则开发。

| 策略 | 观测帧 | 覆盖率 | 错误占比 7 → 8 | 配置 8 窗口 MAE | 越线 F1 | 配置 8 综合判定 |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| 固定采样 | 8,188 | 39.80% | 20.84% → 20.82% | 0.1937 | 0.0138 | 未通过 |
| 自适应 | 6,753 | 99.99% | 25.51% → 7.75% | 0.0435 | 0.9129 | 通过 |
| 队列感知 | 8,190 | 99.99% | 23.45% → 6.64% | 0.0288 | 0.9167 | 通过 |

队列感知的 937.28 秒有效观测中，误报从 207.88 秒降至 37.44 秒，漏报从 11.92 秒增至 24.84 秒。配置 8 在第 770 至 780 秒有 5.52 秒误报，第 870 至 880 秒有 1.32 秒漏报。对漏报代价高的业务，应单看漏报时长。将检测框替换为人工框，错误占比由 3.55% 升至 3.60%。[YOLOX-S 对照](verification/occupancy-s-v8.json)的队列感知占用错误占比为 9.69%，越线 F1 只有 0.6000，综合未通过。

### 固定配置后验证新增录像

[UA-DETRAC 日间复测](verification/holdout-v8.json)选用测试集中标注连续的固定机位晴天序列和最短的连续标注固定机位阴天序列。冻结 Urban1 规则，YOLOX-Tiny 以 416 像素输入、12.5 fps 处理 885 帧。参考越线和占用来自 XML 轨迹。以下全画面结果在配置 7、8 上一致。

| 片段 | 帧数 | 覆盖率 | 占用错误占比 | 窗口 MAE | 越线 F1 | 计数 WAPE | 结论 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 晴天 MVI_39371 | 695 | 99.93% | 18.66% | 0.1965 | 0.8163 | 18.52% | 两项均未通过 |
| 阴天 MVI_39511 | 190 | 99.74% | 1.32% | 0.0157 | 0.9524 | 10.00% | 两项通过 |

晴天片段移除中心位于标注忽略区的检测框后，配置 7、8 的占用错误率分别为 3.96%、5.40%，越线仍未通过。该对照独立列出。两个短片不足以证明配置 8 对各种机位都有效。

## 事件回归与可靠性

- [日间越线](verification/crossings-v8.json)中配置 7、8 的 18 组指标一致，10 组达标。[夜间录像](verification/night-v8.json)固定检测器对比 7 和 8，12 组均通过，未发现找回或丢失的参考事件。固定配置 8 更换 Tiny 为 S，6 组均有退化。[公路检测器对比](verification/detectors-v8.json)中限定标注区域通过 12/12 组，全画面通过 6/12 组。
- [四路故障恢复](verification/recovery-v8.json)覆盖 8 个会话和 196 帧。崩溃时有 8 条待投递，接收端恢复后核对 24 条唯一回执，积压清零。[配置回滚](verification/switch-v8.json)依次加载 1 至 8 再回到 1，保留 12 条原事件和 8 份配置。
- 两路本地 720p RTSP 流使用 FFmpeg 7.0.2 和 MediaMTX 1.22.1，4 个逻辑 CPU，YOLOX-Tiny 各用 1 个推理线程，队列感知上限 12.5 fps。各版分别运行一次，主动断开街景流并重新推流，夜间流持续推进。P95 从解码到网关确认，未包含摄像头采集、网络上行和下游处理。两组均无解码队列丢帧或提交失败。

| 版本 | 街景确认帧 | 夜间确认帧 | 街景 P95 | 夜间 P95 |
| --- | ---: | ---: | ---: | ---: |
| [配置 7](verification/rtsp-v7.json) | 304 | 251 | 176.0 ms | 175.5 ms |
| [配置 8](verification/rtsp-v8.json) | 307 | 257 | 175.1 ms | 172.9 ms |

## 复现

从仓库根目录运行。按 [README 的原生构建步骤](README.md#原生构建和回放)准备 MoonBit 和 Python。70 项 MoonBit 测试、44 项 Python 单元测试在 Linux x86-64 通过。下面的基础检查无需数据集。

~~~sh
moon fmt --check
moon check --target native --deny-warn
moon test --target native --deny-warn
moon build --target native --release --deny-warn
python3 -m unittest discover -s scripts -p 'test_*.py'
python3 scripts/acceptance.py --check
python3 scripts/verify.py --suite recovery --bundle-schema 8 --output _build/recovery
python3 scripts/verify.py --suite bundle-switch --bundle-schema 8 --output _build/switch
~~~

双路验证需安装 MediaMTX、带 libx264 的 FFmpeg 和 Python 依赖。素材来源与许可见 [README](README.md#来源)。

~~~sh
python scripts/fetch-demo.py --night
python scripts/fetch-demo.py --model-only --detector yolox-tiny
for v in 7 8; do
  python scripts/verify.py --suite rtsp --bundle-schema "$v" --rtsp-detector yolox-tiny \
    --rtsp-fps 12.5 --rtsp-queue-aware --data _build/data --output "_build/rtsp-v$v"
done
~~~

Urban1 使用[已记录的采集命令](verification/gateway-v6.json)中 `capture_commands` 生成固定、自适应、队列感知三路检测记录。重新采集的采样点会受机器负载影响。若只看某一版本，可给 `scripts/gram_live.py` 增加 `--check-occupancy`，联合检查选中策略的越线和占用结果。夜间、公路、日间复测可沿用[配置 7 的录像对照](README.md#复现配置-7-的录像对照)，分别将 `--bundle-schema` 或 `--candidate-schema` 改成 8，并使用新的输出目录。

~~~sh
python scripts/verify_occupancy.py --detector yolox-tiny --model _build/data/yolox_tiny.onnx \
  --reuse-recordings _build/acceptance/queue/yolox-tiny --output _build/occupancy-v8.json
python scripts/verify_occupancy.py --detector yolox-s --model _build/data/yolox_s.onnx \
  --reuse-recordings _build/acceptance/queue/yolox-s --output _build/occupancy-s-v8.json
python scripts/verify_holdout.py --archive _build/data/ua-detrac-orig.zip \
  --model _build/data/yolox_tiny.onnx --workers 8 --output _build/holdout-v8.json
~~~

新增日间验证使用[原始数据集](https://www.kaggle.com/datasets/bratjay/ua-detrac-orig)。也可传入含 `ua-test-xml.zip`、`MVI_39371.zip`、`MVI_39511.zip` 的目录，分包保留原包内路径。实测使用分包，并用保留相同目录结构的合并样本复核。脚本校验 XML 和每段图像摘要。评测退出码 3 表示已完成但有指标未达标。上述 S 和新增录像两条命令会返回 3。

## 答辩常见问题

**为什么框级精度提高，仍可能拒绝换模型？** 同一辆车在计数线附近的漏检、重复检测和身份切换会改变事件。模型验收对齐同一时间轴，检查整体和逐片段的 F1、计数误差与退化幅度。

**崩溃重试会重复记账吗？** 网关把输入水位、事件和待投递项放进同一事务。网络重试可能重复送达，接收端以事件 ID 去重并先持久化再返回成功。试点应同时检查业务数据库的唯一约束和积压监控。

**为什么班次用入库时间？** 录像重连后媒体时间可以从零开始。班次采用网关写入时间。历史录像补录会计入补录班次，如需还原实际生产日期，应由业务侧额外记录采集时钟。

**现场上线还要验证什么？** 按机位标定统计线和运动过滤区，留出独立时段复核排队、停车和遮挡。验证目标硬件、摄像头网络和真实接收端下的延迟、补发和保存周期。当前双路数据来自本地推流。
