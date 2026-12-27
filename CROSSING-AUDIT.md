# 配置 10 的越线复测与区域占用选择

配置 10 可按机位启用。原有 6 段录像中，YOLOX-Tiny 找回了 3 次越线，减少 1 次误计。新增 8 段的越线计数没有改善。用同一组运动过滤区处理所有机位，两种模型都只有 1 段同时通过越线和占用验收。建议保留已验收的生产配置，先用目标机位的独立录像对照。

## 在工作台复核

按[演示说明](README.md#一条命令体验工作台)打开「模型对比」。下列报告可单独导入。帧号是采样后检测记录的序号，时间是录像内的媒体时间。

- 点击「雨天误计复测」。[MVI_40902](verification/negative-v10.json) 没有参考越线。配置 9 在 2.438 秒误计一次，证据帧为 31–34。配置 10 没有误计，仍有 0.88 秒占用误报。
- 导入 [MVI_39501](verification/cloudy-v10.json)，选择「候选找回」。16.108 秒的标注对应第 202–205 帧，预测时间为 16.086 秒。切换到「两版漏计」可查看 10 条共同遗漏。两版各有 2 条误计。
- 对照[全程有车](verification/presence-occupied-v10.json)和[全程空闲](verification/presence-empty-v10.json)的区域。两个报告都固定配置 10，只在候选中移除运动过滤。两段均无参考越线，占用结论相反。

## 规则和评分

配置文件的 `schema_version` 从 9 改为 10，检测输入沿用 DetectionFrame v1。占用算法和[验收门槛](CAMERA-AUDIT.md#通过条件)保持不变。回放同一份检测记录时，脚本检查两个版本的占用指标完全一致。

- 对帧间隔不超过 100 毫秒的连续观测，已经碰线、等待确认的轨迹遇到同类别的局部弱框与强框时，优先考虑距离合适的强框。一个检测框最多分给一条轨迹。
- 慢车可用后续观测补强低置信度的起点。新增的慢速确认条件要求至少 6 次连续观测，最后 3 次在出口一侧且得分均不低于 0.25，最后两步向目标侧推进。断帧、空帧或切换会话后不跨段补计。
- 对沿线移动的裁切框或弱框，若垂直于统计线的位移较小且确认分数偏低，还要检查框顶是否朝目标侧移动，避免仅凭框底扩张确认越线。

越线事件按同机位、会话、统计线和方向在 ±0.5 秒内一对一匹配，要求 F1 ≥ 0.90、计数 WAPE ≤ 10%。无越线片段要求零误计。每个区域要求观测覆盖率 ≥ 99%、错误时间占比和窗口占用比例 MAE 均 ≤ 10%。相对基线的退化检查照常执行。表中“同时通过”按每段原生 `audit` 的最终判定统计。

## 两个模型的 14 段对照

[YOLOX-Tiny 416](verification/holdout-v10.json) 和 [YOLOX-S 640](verification/holdout-s-v10.json) 使用相同的 UA-DETRAC 测试片段、统计线和 [Urban1 运动过滤区](examples/urban1-motion.json)。源图 960 × 540，25 fps。全帧标注生成参考事件和占用区间，模型每隔一帧推理一次。每个模型处理原有 2,931 帧和新增 5,771 帧。CPU 推理使用 8 个工作线程，每次 ONNX 调用使用 1 个线程。

原有 6 段用于分析问题。另选标注从首帧起连续、机位固定的其余雨天片段共 6 段，以及符合相同条件的其余阴天片段中最短的 2 段。片段清单和校验摘要见[复测脚本](scripts/verify_holdout.py)。判定使用整帧推理结果，去掉忽略区内的检测及改用人工框的结果单列用于排查。

| 模型与片段 | 命中，9 → 10 | 误计，9 → 10 | 漏计，9 → 10 | 配置 10 越线通过 | 占用通过 | 同时通过，9 → 10 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Tiny 原有 6 段 | 78 → 81 | 9 → 8 | 18 → 15 | 3/6 | 5/6 | 2/6 → 3/6 |
| S 原有 6 段 | 83 → 83 | 5 → 5 | 13 → 13 | 4/6 | 4/6 | 4/6 → 4/6 |
| Tiny 新增 8 段 | 89 → 89 | 2 → 2 | 6 → 6 | 6/8 | 2/8 | 1/8 → 1/8 |
| S 新增 8 段 | 89 → 89 | 1 → 1 | 6 → 6 | 6/8 | 2/8 | 1/8 → 1/8 |

Tiny 在晴天 MVI_39371 找回 2 次越线，F1 从 0.8163 升至 0.8627，计数 WAPE 从 18.52% 降至 11.11%，仍未通过。雨天 MVI_40864 两个模型各有 3 次误计。新增片段中，MVI_40901 的唯一一次参考越线被两个模型漏掉，MVI_40891 各漏计 4 次、误计 1 次。

阴天 MVI_39501 的人工轨迹 1 有 10 对相邻的反向越线，间隔均不超过 1 秒，期间框底距线最远 5.33 像素。报告中的 `near_line_reversals` 标出往返期间距离不超过图高 1% 和框高 1/8 中较大值的情况，供人工复核。这些标注全部参与评分。

## 怎样选择区域占用规则

对排队区、停车区，停着的车也可能占用区域。对只统计运动目标的通行区，需要保留运动过滤，并按本机位的画面设置过滤范围。先确定标注口径，再用同一段录像分别统计空闲误报和有车漏报。

`full_frame.presence_control` 固定模型、检测帧、统计线、区域和时间轴，在配置 10 中仅移除 `motion`。脚本核对越线结果与确认延迟，并单独记录占用结论。下表是 Tiny 的错误时间占比，分母为实际观测时长。

| 片段 | 使用原运动过滤区 | 移除运动过滤 | 变化 |
| --- | ---: | ---: | --- |
| MVI_40905，全程有车 | 88.99% | 0.12% | 漏报从 60.80 秒降至 0.08 秒 |
| MVI_40902，全程空闲 | 2.19% | 99.80% | 误报从 0.88 秒增至 40.08 秒 |
| MVI_40904，全程有车 | 92.43% | 22.40% | 仍漏报 11.36 秒 |
| MVI_40901，全程有车 | 98.20% | 21.14% | 仍漏报 11.28 秒 |

关闭运动过滤后，新增 8 段中 Tiny 的占用通过 6 段、同时通过 5 段，S 的占用通过 8 段、同时通过 6 段。原有 6 段中两个模型都只剩 2 段同时通过。对照结果不会覆盖主报告的通过条件，也不自动切换生产配置。

### 在本机比较单个区域

完成[原生构建](README.md#原生构建和回放)后运行以下样例。第一份报告检查升级越线规则的影响，第二份报告只移除区域 2 的运动过滤。样例只使用合成记录和 Python 标准库。

~~~sh
python3 scripts/acceptance.py --check --output _build/acceptance-demo >/dev/null
p=_build/acceptance-demo/pilot
exe=_build/native/release/build/cmd/cmd.exe
python3 - "$p" <<'PY'
from pathlib import Path
import json, sys
p = Path(sys.argv[1])
bundle = json.loads((p / "v9.json").read_bytes())
bundle["schema_version"] = 10
(p / "v10.json").write_text(json.dumps(bundle))
for area in bundle["cameras"][0]["regions"]:
    if area["id"] == 2:
        area.pop("motion", None)
(p / "presence.json").write_text(json.dumps(bundle))
PY
"$exe" audit "$p/v9.json" "$p/v10.json" "$p/pilot.ndjson" \
  "$p/truth.json" "$p/occupancy.json" > "$p/upgrade.json"
"$exe" audit "$p/v10.json" "$p/presence.json" "$p/pilot.ndjson" \
  "$p/truth.json" "$p/occupancy.json" > "$p/presence-audit.json"
~~~

在工作台导入 `upgrade.json` 和 `presence-audit.json`。前者通过。后者在区域 2 多报 0.40 秒，退出码为 3。两次均命中 1 次越线。使用实际机位时，按[逐机位验收](CAMERA-AUDIT.md#如何核对一个机位)替换输入。只有确认整段无越线时才用 `--no-crossings` 替换越线标注文件参数。保留原配置，按目标机位的通过结果决定是否切换。

## 用第二段录像验证区域设置

`calibrate` 适用于标注口径包含停车时间、现有机位配置含 `motion` 的情况。先按本文的单区域样例运行 `python3 scripts/acceptance.py --check` 生成合成录像的检测记录和标注。以下命令在仓库根目录执行。

~~~sh
p=_build/acceptance-demo/pilot
exe=_build/native/release/build/cmd/cmd.exe
"$exe" calibrate "$p/v10.json" "$p/train.ndjson" "$p/train.json" \
  "$p/day.ndjson" "$p/day.json" > "$p/day-check.json"
"$exe" audit "$p/v10.json" "$p/presence-check.json" "$p/day.ndjson" \
  --no-crossings "$p/day.json" > "$p/day-audit.json"
"$exe" calibrate "$p/v10.json" "$p/train.ndjson" "$p/train.json" \
  "$p/rain.ndjson" "$p/rain.json" > "$p/rain-check.json"
~~~

第一条命令在第一段记录中选择区域 1 移除运动过滤，区域 2 保持原样。在第二段记录中，区域 1 的占用错误时间占比从 66.67% 降至 3.33%。演示脚本已将同一次选择得到的配置另存为 `presence-check.json`。第二条命令再用人工确认无越线的时段做联合验收。最后一条命令复测一个空闲时仍有固定检测框的反例，错误时间占比从 0 增至 63.33%，返回 3，`candidate` 为空。三段均为合成输入。

实际使用时提供同一机位两次独立会话的检测记录和连续区域标注。程序拒绝重用会话，也会识别只改了会话名或时间戳的同序检测框。第一段逐区域选择，第二段只验证选定的组合。只有观测到有车和空闲两种状态、总错误时长下降、空闲时误报比例增幅不超过 2 个百分点且通过原有区域检查，才保留改动。任一区域失败都不导出候选。输入错误返回 2。

`decision` 为 `candidate` 时可提取 `candidate` 字段作为完整配置。为 `keep` 时原配置通过且无需改动。为 `review` 时应查看各区域的 `failed_checks`。程序不会更改运行中的网关。标定只验证占用，更新设备前还需用独立机位录像执行 `audit` 核对越线和占用。

## 从人工轨迹生成参考事件

~~~sh
_build/native/release/build/cmd/cmd.exe annotate examples/annotation.json
~~~

[样例](examples/annotation.json)含 4 帧、3 个轨迹 ID。输入给出图像尺寸、整数帧率、从 1 开始连续编号的帧、像素坐标框、归一化水平线 `[x1,y,x2]` 和矩形区域 `[x1,y1,x2,y2]`。轨迹 3 在 50,000 微秒越线。轨迹 1 的标注中断两帧，恢复时已经在线的另一侧，列入 `occlusion_review` 复核，不另加事件。

同一轨迹中断 1 帧到 1 秒后再次出现时，报告提供中断前后的框、帧号、时间和重叠比例。另一目标覆盖至少 25% 且框底更低时标记 `possible_foreground`，这只能提示可能遮挡。已按原规则计入的单帧缺标插值标为 `already_counted`。14 段日间录像的 809 条人工轨迹没有中途断标，这项断标检查的正例来自合成轨迹。

## 逐帧复核检测中断

如果人工轨迹连续，检测器却短暂丢失了目标，可以用 `diagnose` 对照[检测记录](examples/annotation-detections.ndjson)和人工框。

~~~sh
_build/native/release/build/cmd/cmd.exe diagnose \
  examples/annotation.json examples/annotation-detections.ndjson
~~~

样例中，轨迹 2 在第 1、4 帧匹配成功，中间两帧均未匹配，记为 1 次中断。轨迹 1 缺少人工标注的两帧不参与匹配。报告的帧号从 1 开始，指向源录像。两类复核样例各保留前 20 条，汇总计数覆盖整段。

- 输入为同一机位、会话和分辨率的完整逐帧标注，以及同一模型的 DetectionFrame v1，每行一条。记录序号从 1 连续递增，时间戳须对应源帧的微秒时间，首帧时间为 0。允许降帧，未采样的源帧不计漏检。遇到断流需分段复核。
- 按框的交并比从高到低一对一匹配，下限为 0.5。相同时依次选置信度高、人工轨迹 ID 小、输入顺序靠前的框。匹配不区分类别，不评估跟踪器的身份切换。
- 连续两次命中相隔不超过 1 秒，中间至少一次采样未命中，且同一人工 ID 在全部源帧持续存在，才记为一次中断。未命中时，框底中心横坐标落在有限线段内、纵向距离不超过图高 1% 和框高 1/8 的较大值，记为近线。疑似前景沿用上述覆盖规则。两种提示可来自同一次中断中的不同帧。
- 区域内没有人工框底中心，但至少有一个检测框底中心时，该帧进入 `empty_region_with_detection_frames`。边界点排除。整帧检测保留标注忽略区内的框，且未经过运动过滤。这项统计用于定位画面，不能直接换算为占用误报时长。

[YOLOX-Tiny 逐段结果](verification/diagnostics-v10.json)覆盖 17,400 个源帧、8,702 个采样帧。2,328 次短时匹配中断中，1,962 次出现人工框重叠，900 次符合疑似前景条件。9 次近线中断全部来自 MVI_39371，其中 3 次同时有疑似前景。新增 8 段的 1,776 次中断均未满足近线条件。该检查无法覆盖整段未检出或未恢复的目标，结果不改变越线计数和验收判定。

## 汇总多个机位

~~~sh
_build/native/release/build/cmd/cmd.exe summarize \
  verification/negative-v10.json verification/cloudy-v10.json
~~~

示例 2 段中 1 段通过越线、2 段通过占用、1 段同时通过，命令返回 3。每批接收 1–256 份 `camera.audit` 文件，总计不超过 128 MiB。每个机位必须使用同一组基线和候选配置，同会话覆盖的时间段不可重叠。程序复算事件匹配、分区域错误和通过条件。任何片段失败都会使整批失败，不能靠总量平均抵消。只有无越线片段时，F1 和计数 WAPE 留空。

## 其他回归和运行检查

- [日间越线](verification/crossings-v10.json)从 10/18 组升至 11/18 组。Urban1 的 S 隔帧推理多命中 1 次，F1 达到 0.9000，计数 WAPE 为 9.72%。Tiny 全帧推理找回 1 次、丢失 1 次，误计从 9 次增至 11 次，F1 从 0.9110 降至 0.9046。Tiny 队列采样仍为 0.9167。
- [夜间](verification/night-v10.json)固定模型比较规则通过 12/12 组，换用 S 通过 0/6 组。[公路](verification/detectors-v10.json)使用指定道路区域通过 12/12 组，全画面通过 6/12 组。
- [配置切换](verification/switch-v10.json)从 1 逐级升至 10 再回滚到 1，18 条历史事件 ID 保持一致。[四路故障恢复](verification/recovery-v10.json)覆盖 8 个会话、196 帧，收到 24 个不同的事件回执，待投递清零。
- [本地双路 RTSP](verification/rtsp-v10.json)使用 Linux x86-64、4 个逻辑 CPU，FFmpeg 和 MediaMTX 推送 720p 街道与夜间录像。每路 Tiny 使用 1 个线程，队列感知采样上限 12.5 fps。两路分别确认 314 和 261 帧，解码到确认的 P95 为 168.7 和 170.9 毫秒。两路均有主动跳帧，解码队列丢帧和提交失败均为 0。街道流中断后重连，夜间流持续处理，停流时记录 1 次末帧超时。尚未接入实际摄像头、现场网络和生产接收端。

## 复现录像对照

完成原生构建并安装 `requirements.txt`。将 [UA-DETRAC 原始 ZIP](https://www.kaggle.com/datasets/bratjay/ua-detrac-orig) 放到下方路径，或按[夜间评测](README.md#复现夜间评测)的分装方式提供 `ua-test-xml.zip` 与 14 段 `MVI_*.zip`，将 `--archive` 指向它们所在的目录。脚本检查标注、图像、模型以及基线参数的摘要。

~~~sh
out=_build/validation-10/final
for model in tiny s; do
  python scripts/fetch-demo.py --model-only --detector "yolox-$model" || exit 2
  python scripts/verify_holdout.py --archive _build/data/ua-detrac-orig.zip \
    --candidate-schema 10 --detector "yolox-$model" --workers 8 \
    --review-dir "$out/review-$model" --audit-dir "$out/$model" \
    --output "$out/holdout-$model.json" || test "$?" -eq 3 || exit 2
done
~~~

两个模型的汇总报告均为 `passed: false`。脚本退出码 3 表示评测完成且有未通过项，循环会继续执行第二个模型。每个模型目录中的 `MVI_*.json` 比较配置 9 和 10，带 `-presence.json` 后缀的文件比较占用设置。可逐份导入工作台。

可选的 `--review-dir` 保存每段的源帧标注、整帧检测和汇总结果。复核时可直接对照已发布的 Tiny 汇总，再查看单段的中断帧号和重叠框。

~~~sh
cmp "$out/review-tiny/diagnostics.json" verification/diagnostics-v10.json
_build/native/release/build/cmd/cmd.exe diagnose \
  "$out/review-tiny/MVI_39371-labels.json" \
  "$out/review-tiny/MVI_39371-detections.ndjson"
~~~

日间、夜间和公路对照沿用[录像复测命令](README.md#复现配置-7-的录像对照)，将配置参数设为 10 并使用新的输出目录。恢复、回滚和双路推流沿用[网关检查](CAMERA-AUDIT.md#复现录像与网关检查)中的 `verify.py` 命令，将 `--bundle-schema` 设为 10。实时采样时刻和延迟会随负载变化。
