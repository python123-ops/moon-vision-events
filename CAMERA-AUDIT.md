# 配置 9 与逐机位验收

配置 9 适用于已标定统计线和运动过滤区的固定机位。它减少了 Urban1 的占用漏报，保留配置 8 的越线判定。4 段新增录像只有 1 段同时通过两项检查。建议保留已验证的机位配置，在独立录像上通过验收后逐台切换。

[配置 10 的复测](CROSSING-AUDIT.md)沿用本页的验收门槛，增加越线差异明细，并用相同检测记录对比各区域开启和关闭运动过滤的结果。

## 如何核对一个机位

按 [README](README.md#一条命令体验工作台) 启动合成演示。在「模型对比」选择「双区域验收」。6 帧检测记录里有一辆移动的车和一个在过滤区边缘抖动的静止目标。配置 8 在区域 1 漏算 0.10 秒，在区域 2 多算 0.20 秒。配置 9 在这组样例中消除了两处误差，两版各命中一次越线。

完成[原生构建](README.md#原生构建和回放)后运行以下命令。样例只依赖 Python 标准库和原生程序。

~~~sh
python3 scripts/acceptance.py --check
p=_build/acceptance-demo/pilot
exe=_build/native/release/build/cmd/cmd.exe
"$exe" audit "$p/v8.json" "$p/v9.json" "$p/pilot.ndjson" \
  "$p/truth.json" "$p/occupancy.json" > "$p/review.json"
~~~

将五个文件替换为待验机位的基线配置、候选配置、检测记录、越线标注和区域标注。报告可直接导入工作台。退出码 0 表示通过，3 表示评测完成且有未通过项，2 表示输入或执行错误。自动化部署只应在退出码为 0 时切换配置。

- 两次回放使用同一份 NDJSON。模型、统计线、区域多边形、窗口和断帧时限必须一致。报告分别记录帧时间轴与检测记录的指纹。比较不同模型请用 [`compare`](README.md#版本验收)。
- 录像只含一个机位、一个会话，帧时间严格递增。至少配置一条统计线和一个区域。每个区域都要按[标注格式](README.md#版本验收)覆盖同一连续时段，不能跳过难判的帧。占用区间含起点、排除终点。最后一帧可以正好落在终点，不向后推算占用。
- 只有人工确认整个时段无越线时，才把越线标注文件参数换成 `--no-crossings`。缺文件或空数组会被拒绝。无越线时要求候选误计为零，不用 F1 或计数 WAPE 判定。区域占用照常计分。

### 通过条件

| 检查项 | 判定 |
| --- | --- |
| 有越线标注 | 同机位、会话、线和方向在 ±0.5 秒内一对一匹配。F1 ≥ 0.90，计数 WAPE ≤ 10%。整体和单场景 F1 降幅、WAPE 增幅各不超过 2 个百分点 |
| 每个区域 | 观测覆盖率 ≥ 99%，错误时间占比 ≤ 10%，窗口占用比例 MAE ≤ 10% |
| 每个区域相对基线的变化 | 错误时间占比、窗口 MAE、漏报时长占观测时长的比例，增幅各不超过 2 个百分点 |

任一项失败，整段判定为未通过。缺测计入覆盖率损失。错误时间占比为误报与漏报时长之和除以实际观测时长。窗口 MAE 比较每个窗口内的占用比例，再对有观测的窗口等权平均。同一窗口的误报和漏报可能相互抵消，可查 `occupancy.regions[].candidate` 中两类错误各自最长的 5 个窗口。

## 定位观测缺口

`coverage` 对照一份配置、检测记录和连续占用标注，检查每个区域的观测时间是否至少覆盖标注时段的 99%。这里不检查越线或占用判断是否正确。完成[原生构建](README.md#原生构建和回放)后，下例先检查完整的六帧记录，再去掉最后一帧。

~~~sh
python3 scripts/acceptance.py --check --output _build/demo
p=_build/demo/pilot
exe=_build/native/release/build/cmd/cmd.exe
"$exe" coverage "$p/v9.json" "$p/pilot.ndjson" "$p/occupancy.json"
rc=0
head -n 5 "$p/pilot.ndjson" | "$exe" coverage "$p/v9.json" - "$p/occupancy.json" || rc=$?
test "$rc" -eq 3
~~~

完整输入返回 0。截短后两个区域都只观察到 400,000 微秒，覆盖率 80%，返回 3。输入或执行错误返回 2。报告按区域列出 `unobserved_us` 和 `gap_count`。`longest_gaps` 保留最长的五个缺口，时间相同时优先列出较早的一段。所有区间含起点、排除终点。

| 位置 | 如何复查 |
| --- | --- |
| `leading` | 核对标注开始时间与最早观测时间 |
| `interior` | 查看缺口前后的帧号、时间戳和断流记录 |
| `trailing` | 检查最后一帧是否落在采样网格外，本地录像可用 `--include-last` 重放 |
| `whole` | 整个标注时段都没有观测区间，一帧孤立画面不能确定持续时间 |

## 按计数线检查确认延迟

在工作台「机位验收」选择「排队起步」，切换 900 和 1000 毫秒两档时限。两份结果来自同一份 [MVI_40714 审计](verification/departure-audit-v18.json)。19 次候选越线中，有 2 次等待超过 900 毫秒，P95 为 933.760 毫秒。900 毫秒时，越线与占用都通过，延迟单独阻止切换。改用 1000 毫秒时该机位通过。点击越线时刻和确认时刻，可在关联的本地录像中对照两个位置。

在仓库根目录构建原生命令行程序后，可直接用随附报告复现，无需下载视频或模型。以下第一条检查返回 3，第二条返回 0。

~~~sh
exe=_build/native/release/build/cmd/cmd.exe
"$exe" check-rollout --max-p95-ms 900 examples/departure-v17.json examples/departure-v18.json \
  verification/departure-audit-v18.json > _build/strict.json || test "$?" -eq 3
"$exe" check-rollout --max-p95-ms 1000 examples/departure-v17.json examples/departure-v18.json \
  verification/departure-audit-v18.json > _build/normal.json
~~~

`--max-p95-ms` 接受正整数毫秒。每个机位的每条计数线在每段录像中单独排序，取从 1 开始的第 ⌈0.95 × 事件数⌉ 个值。等于时限时通过。统计包含全部候选输出，误计也占一个样本。没有输出的片段不贡献延迟样本，漏计、缺少正例和占用不足仍由原有规则判断。上例只有 19 个样本，P95 恰好等于最大值。

延迟为 `confirmed_pts_us - pts_us`，反映越线时刻到确认帧之间的媒体时间。实际告警还受视频传输、解码、推理和投递影响。示例的两档时限仅用于对照，项目没有默认延迟门槛。

配置 18 参与的 `audit` 自动记录两侧的 `confirmation_trace`。早期配置可在原 `audit` 命令末尾追加 `--with-confirmations` 重新生成。启用延迟检查时，程序会核对逐事件的计数线、方向、时间和重复次数，检查确认时间顺序并复算两侧的 P50、P95 和最大值。缺少或矛盾的证据返回 2。不能用整段 P95 代替逐线结果。

在工作台「模型对比」导入 [MVI_40851 审计](verification/entry-audit-v18.json)，可核对基线 18 次和候选 17 次确认，候选 P95 为 157807 微秒。若确认记录与预测或延迟汇总不符，页面会提示错误并隐藏结论。未附逐次记录的旧报告仍可查看，延迟表下方会标明只有汇总。

不指定时限时沿用 `camera.rollout` 版本 1。指定后输出[版本 2](verification/latency-v18.json)，每条线给出有输出的片段数、超时片段数和最慢片段的 P95。超过时限的片段附两版延迟分布和最多 5 次等待最长的超时记录。在「机位验收」点击「导入验收 JSON」，选择 `verification/latency-v18.json` 或同时选中上面生成的 `_build/strict.json` 和 `_build/normal.json`。工作台按时限从小到大排列，默认展示最严格的一档。切换时限后可查看该档的结论和超时明细。

多档对照请用相同的审计输入分别运行 `check-rollout`，每个时限只选一份。工作台核对两版配置、机位、逐线统计及对应的失败片段。通过的片段在切换报告中没有逐段指纹，复核原始录像时请保留对应的 `audit` 报告。需附加覆盖率或漏计证据时，请单独选择要复核的那一档。

## 在工作台复核未通过的片段

打开[工作台](README.md#一条命令体验工作台)的「机位验收」。选择「缺测样例」后，片段 `end` 在末尾缺少 100 毫秒，片段 `gap` 在中间缺少 200 毫秒。点击时间可定位到已关联的本地录像。请使用与报告媒体时间一致的整段录像，切换片段后重新选择文件。工作台不上传导入的报告或录像。

「公交车折返」使用 [MVI_40854 的 Tiny 报告](verification/bus-review-v17.json)。54 条参考越线中有 7 条漏计，轨迹 47 对应 3 条，轨迹 59 对应 4 条。7 条都涉及画面侧边裁切，其中 6 条涉及近线折返。25 秒时，第 625–626 帧与第 626–627 帧方向相反，时间相同，仍列为两条。这里统计的是参考越线次数，同一辆车可以多次出现。随仓库提供的报告不含原始视频。

完成[配置 17 复测](CROSSING-AUDIT.md#复现配置-16-至-18)后，可用以下命令从标注轨迹和同一段审计结果重新生成两个文件。第一条检查命令返回 3，表示该机位未达到切换条件。

~~~sh
exe=_build/native/release/build/cmd/cmd.exe
p=_build/settled/unseen-tiny/MVI_40854
"$exe" check-rollout "$p-base.json" "$p-bundle.json" "$p.json" > "$p-rollout.json" || test "$?" -eq 3
"$exe" review-misses "$p-tracks.json" "$p.json" > "$p-misses.json"
~~~

在「导入验收 JSON」里一次选中两个输出文件。也可附上对应的 [coverage 报告](#定位观测缺口)，或单独查看同一片段的证据。工作台按机位、会话、时间范围、检测记录指纹和候选配置核对，拒绝重复或不相符的证据。导入总大小上限为 32 MiB。单独查看证据时不判定能否切换。

`review-misses` 使用与 `annotate` 相同的[逐帧标注格式](examples/annotation.json)，适用于编号为 1 的单条水平计数线。来源帧从标注区间的第 1 帧起算，时间加上审计区间的起始偏移。命令会核对机位、会话、时长及每个方向、时刻的参考次数。同一时刻同方向有多个候选且只有部分漏计时，报告在 `ambiguous` 中列出候选，避免将漏计归给任意一辆车。输入不一致返回 2，成功生成追溯报告返回 0。

## 切换前逐条检查计数线

在当前源码中，`check-rollout` 用基线和候选两份配置核对送审范围。它只输出判定，不切换运行中的网关。以下两个样例都可离线运行。

~~~sh
exe=_build/native/release/build/cmd/cmd.exe
python3 scripts/acceptance.py --check --output _build/demo
p=_build/demo/pilot
"$exe" check-rollout "$p/v8.json" "$p/v9.json" "$p/audit.json"

rc=0
"$exe" check-rollout examples/night-v14.json examples/night-v15.json \
  verification/rate-audit-v15.json || rc=$?
test "$rc" -eq 3
~~~

合成演示返回 `ready`。夜间录像 MVI_40793 返回 `review`，第 1 条线有 37 次参考越线，漏掉 5 次，没有误计。虽然 F1 为 0.9275，计数 WAPE 仍达 13.51%，超过 10% 上限。可以直接用[这份审计报告](verification/rate-audit-v15.json)核对匹配与漏计明细。

每个机位的 `failed_clips` 按会话和开始时间排列。可用 `recording_fingerprint` 找回原报告，再用 `failed_lines` 定位计数退化，或从 `failed_regions` 查看漏观测、误占用和漏占用时长。机位没有报告或计数线缺少正例时，请同时查看机位级 `failed_checks`。

多机位部署时，逐段运行 `audit`，每次使用相同的两份完整配置。把产生的 1 至 256 份报告路径按空格追加到 `check-rollout` 的配置路径后，报告总大小上限为 128 MiB。每台相机至少配置一条线、一个区域。相同机位和会话内的标注时间段不能重叠。

| 退出码 | 含义 | 处理 |
| --- | --- | --- |
| 0 | `ready` | 所有机位都有报告，每条线至少有一次参考越线，逐段、逐线和逐区域检查均通过 |
| 3 | `review` | 检查每个机位和计数线的 `failed_checks`。缺少机位报告为 `missing_audit`，没有正例为 `untested_line`，逐线超限或退化分别为 `line_limits`、`line_regression` |
| 2 | 无有效判定 | 检查配置是否不同、机位与几何是否匹配、报告是否过期或重复、区域与车宽筛选是否一致 |

`summarize` 仍可汇总不同机位各自的配置对。切换前还需要看各条线的结果。例如一条线命中 60 次，另一条线的唯一一次越线漏计，合并计数偏差仅 1/61。`check-rollout` 会单独列出第二条线的漏计并要求复核。某个片段里没有标注越线的线必须没有误计。只有空车道片段时，还要补充有越线的标注片段。

## 配置变化

在配置 8 中保留 [`motion` 规则](README.md#区域占用配置版本-4)，将 `schema_version` 改为 9，保留原几何参数和检测模型。新配置有独立的 `bundle_id`。

1. 车辆底边中心进入过滤区时使用原边界。已在过滤区内的目标要越过额外的退出距离，才开始累计区外帧。每条边的距离取归一化坐标下的 `min_displacement`。这能减少停车目标在边缘抖动时的误报。
2. 当 `stable_frames` 至少为 2，且相邻观测确认同一轨迹进入统计区域、离开统计区域或离开过滤区时，网关可修正刚结束的一个间隔。已写出的窗口保持原值。新获得的运动证据不会向前补算。轨迹丢失、断帧或切换会话都会中断连续确认。

未配置 `motion` 的区域沿用原来的计时方式。若机位需要统计全部停放车辆，应保留普通区域。升级前保存当前配置，回滚时用原文件重启，核对历史事件 ID 和待投递数量。

## 录像结果

### Urban1

[YOLOX-Tiny 队列采样](verification/occupancy-v9.json)用同一份 8,190 帧检测记录回放，观测 937.28 秒，覆盖率 99.99%。两版的越线 F1 均为 0.9167，计数 WAPE 均为 1.39%。

| 占用指标 | 配置 8 | 配置 9 |
| --- | ---: | ---: |
| 误报时长 | 37.44 秒 | 35.24 秒 |
| 漏报时长 | 24.84 秒 | 11.60 秒 |
| 错误时间占比 | 6.64% | 5.00% |
| 窗口 MAE | 2.88% | 3.47% |

漏报时长下降 53.3%，按未取整的数值计算，窗口 MAE 上升 0.58 个百分点。自适应采样的错误时间占比从 7.75% 降至 6.08%。固定采样覆盖率只有 39.80%，即使观测时段内错误占比降至 3.67%，仍未通过。[YOLOX-S 队列采样](verification/occupancy-s-v9.json)的占用漏报从 70.64 秒降至 65.32 秒，误报从 20.20 秒升至 21.68 秒，越线 F1 仅为 0.60。

### UA-DETRAC 日间与雨天

[六段完整结果](verification/holdout-v9.json)使用原图、YOLOX-Tiny 416 输入和相同的 Urban1 统计线与过滤区。源帧率 25 fps，隔帧推理，参考事件和占用区间由全帧人工轨迹计算。前两段用于诊断配置 8。其余四段在固定规则后才进行图像推理，共 2,046 帧。通过与否按整帧推理结果判定，去除忽略区检测和使用人工框的结果单列用于排查。

| 片段 | 用途与天气 | 占用错误时间占比，配置 8 → 9 | 越线 F1 | 计数 WAPE | 未通过项 |
| --- | --- | ---: | ---: | ---: | --- |
| MVI_39371 | 开发，晴 | 18.66% → 7.71% | 0.8163 | 18.52% | 越线 |
| MVI_39511 | 开发，阴 | 1.32% → 0.26% | 0.9524 | 10.00% | 无 |
| MVI_39501 | 新增，阴 | 10.41% → 8.55% | 0.7451 | 30.00% | 越线 |
| MVI_40711 | 新增，阴 | 2.14% → 1.95% | 1.0000 | 0.00% | 无 |
| MVI_40864 | 新增，雨 | 14.86% → 14.20% | 0.9091 | 20.00% | 越线、占用 |
| MVI_40902 | 新增，雨 | 1.79% → 2.19% | — | — | 误计 1 次 |

晴天片段占用误报从 10.36 秒降至 4.20 秒，漏报从 0 增至 0.08 秒。雨天 MVI_40902 的标注中没有车辆进入指定区域，也没有越线。两版都在 2.438 秒附近误计一次，占用误报从 0.72 秒升至 0.88 秒。把[该段原生报告](verification/negative-v9.json)导入工作台，可查看证据帧 31–34。这里的帧号指采样后的检测记录序号。

### 其他回归与恢复

- [日间越线](verification/crossings-v9.json)的 18 组对照中，配置 8 与 9 的越线指标和确认延迟 P95 相同，10 组达到门槛。[夜间](verification/night-v9.json)固定模型升级规则通过 12/12 组，换用 YOLOX-S 通过 0/6 组。[公路](verification/detectors-v9.json)使用指定区域图通过 12/12 组，全画面通过 6/12 组。
- [四路故障恢复](verification/recovery-v9.json)覆盖 8 个会话、196 帧，最终收到 24 个不同的事件回执，待投递为 0。[版本切换](verification/switch-v9.json)从配置 1 逐级升至 9 再回到 1，保留 15 条事件及原始 ID。
- [本地双路 RTSP](verification/rtsp-v9.json)在 Linux x86-64、4 个逻辑 CPU 上用 FFmpeg 和 MediaMTX 推送两路 720p 录像。每路 YOLOX-Tiny 用 1 个线程，队列感知采样上限 12.5 fps。两路分别确认 308 和 252 帧，解码至网关确认的 P95 为 177.8 和 182.3 毫秒。两路都有主动跳帧，解码队列丢帧和提交失败均为 0。街道视频断流后重连，夜间视频持续处理，停流时记录了一次末帧超时。实际摄像头、现场网络与生产接收端仍需单独验证。

## 复现录像与网关检查

在仓库根目录完成原生构建和 Python 依赖安装。将 [UA-DETRAC 原始 ZIP](https://www.kaggle.com/datasets/bratjay/ua-detrac-orig) 放到下方路径。也可按[夜间评测的分装方式](README.md#复现夜间评测)提供 `ua-test-xml.zip` 和上表六个片段的原始 ZIP。脚本校验模型、标注及图像摘要。

~~~sh
python scripts/fetch-demo.py --model-only --detector yolox-tiny
python scripts/verify_holdout.py --archive _build/data/ua-detrac-orig.zip \
  --model _build/data/yolox_tiny.onnx --candidate-schema 9 --workers 8 \
  --audit-dir _build/check-9/audits --output _build/check-9/holdout.json
~~~

这组数据预期退出码为 3。工作台导入 `audits` 目录下各片段的 JSON，汇总文件 `holdout.json` 用于批量核对。省略 `--candidate-schema 9` 和 `--audit-dir` 后可复跑配置 7 与 8 的两段对照。

按[录像采集说明](README.md#复现配置-7-的录像对照)准备 Urban1、夜间和公路检测记录。复用相同记录才能直接比较数值。重新实时采样时，负载变化会改变采样时刻。夜间、公路、日间回归沿用链接中的命令，将配置参数改为 9 并指定新的输出目录。

~~~sh
python scripts/verify_occupancy.py --candidate-schema 9 --detector yolox-tiny \
  --model _build/data/yolox_tiny.onnx --reuse-recordings _build/acceptance/queue/yolox-tiny \
  --output _build/check-9/occupancy.json
python scripts/verify_occupancy.py --candidate-schema 9 --detector yolox-s \
  --model _build/data/yolox_s.onnx --reuse-recordings _build/acceptance/queue/yolox-s \
  --output _build/check-9/occupancy-s.json
~~~

两条命令按队列采样判定，Tiny 退出码为 0，S 为 3。下列前三条命令无需录像。最后两条用于双路推流，需提前下载 Tiny 权重，安装 MediaMTX 和支持 libx264 的 FFmpeg。

~~~sh
python3 -m unittest discover -s scripts -p 'test_*.py'
python3 scripts/verify.py --suite recovery --bundle-schema 9 --output _build/recovery-v9
python3 scripts/verify.py --suite bundle-switch --bundle-schema 9 --output _build/switch-v9
python scripts/fetch-demo.py --night
python scripts/verify.py --suite rtsp --bundle-schema 9 --rtsp-detector yolox-tiny \
  --rtsp-fps 12.5 --rtsp-queue-aware --data _build/data --output _build/rtsp-v9
~~~
