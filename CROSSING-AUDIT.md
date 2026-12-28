# 越线复测与区域占用选择

[配置 18](#配置-18-的起步确认与侧边误计)缩短排队起步确认等待，过滤侧边裁切导致的误计。[配置 17](#配置-17-的排队起步复测)利用过线后的移动确认排队起步车辆。[配置 16](#配置-16-的开场越线复测)补充开场越线确认和[末帧补采对照](#补采真实末帧)。[配置 15](#配置-15-的夜间双帧率复测)改进高帧率下的侧边裁切判定。[新增 9 段录像](#新增-9-段固定机位录像)补齐测试集中标为固定机位的片段。[配置 14](#配置-14-的越线复测)增加慢车估时和遮挡处理。[配置 13](#配置-13-的车宽筛选)按机位筛选窄框。[配置 12](#配置-12-的慢车越线复测)增加慢车起步确认和时间偏差复核。[配置 11](#配置-11-的排队区复测)增加排队区规则，沿用配置 10 的越线算法。以下先列出配置 10 的基线与失败样本。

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

汇总及各机位的 `transitions` 将两版按绝对门槛分成均通过、新增通过、不再通过、均未通过四类。候选达到绝对门槛但未通过退化检查的片段另记入 `blocked_by_regression`，最终通过数仍看 `passed_count`。事件级的 `recovered` 与 `lost` 分别统计找回和丢失的标注，保留同一时刻的重复标注。`early` 和 `late` 统计可复核的提前或滞后组合，不影响得分。

## 配置 18 的起步确认与侧边误计

本轮在同一份录像和检测结果上比较配置 17 与 18，保持帧率、区域、计数线和原有验收门槛。新增的确认时限是独立的部署选项，不参与下表的越线和占用判定。

| 录像与模型 | 配置 17 | 配置 18 | 变化 |
| --- | --- | --- | --- |
| [MVI_40714 · Tiny](verification/departure-audit-v18.json) | P95 1305.910 ms | P95 933.760 ms | 一次确认从 32.000 秒提前至 31.600 秒 |
| [MVI_40773 · S](verification/passage-s-v18.json) | P95 1102.971 ms | P95 862.971 ms | 一次确认从 14.960 秒提前至 14.720 秒 |
| [MVI_40851 · Tiny](verification/entry-audit-v18.json) | 16 命中、2 误计、0 漏计 | 16 命中、1 误计、0 漏计 | 计数 WAPE 从 12.50% 降至 6.25% |

**起步确认。** 配置 17 遇到一个分数略低于 0.5 的框就重新累计连续高分帧。配置 18 在保留原路径的同时，要求最后 4 帧中至少 3 帧分数达到 0.5，且最后一帧也须达到 0.5。此路径只使用实测交点，过线后每帧至少 0.4。运动证据仍需覆盖 8 步和 600 毫秒，其中至少 6 步向前推进。上下边的位移分别累计，每步前进最多计入相邻平均框高的 1/32，回退全额扣除。两边累计位移都要达到首尾平均框高的 3/32，且从起步前算起两边至少移动相应平均框高的 1/4。两次提前确认均保留原始越线时刻。单次提前量和 P95 降幅可能不同，因为最慢事件可能改变。

**侧边入场。** 部分框从画边进入时，可见宽度快速增加，框中心随之移动。对于水平计数线，若起点在近端点外且接触同侧画边、底边离线不超过过线前框高的一半、宽度至少翻倍，程序检查交点前后是否仍然缺乏强观测。只在交点离端点不超过一个框宽、中心向内移动、起点及过线前两帧分数都低于 0.5、过线后首帧低于 0.75 时过滤这一类交点。MVI_40851 的 35.680672 秒误计消失，26.013197 秒仍有一次误计。可在工作台「模型对比」中导入上表的逐事件报告复核。

**复测范围。** 原有 22 段按原采样复测，[Tiny](verification/passage-tiny-v18.json) 和 [S](verification/passage-s-v18.json) 仍分别有 16 段和 17 段同时达标。另对其中 8 段夜间录像做 [Tiny](verification/rate-tiny-v18.json) 和 [S](verification/rate-s-v18.json) 的双帧率对照。原有 22 段、另 9 段的 12 个连续标注区间及夜间 8 段额外的 25 fps 回放，按两种模型合计 84 组、63,738 个输入帧次。去掉重复的夜间 12.5 fps 记录后，逐事件核对得到 1,298 条匹配，匹配时刻、方向和次数全部保留。输出从 1,320 条减至 1,319 条。

| 新增 9 段 | 17 原采样 | 18 原采样 | 18 补采真实末帧 |
| --- | --- | --- | --- |
| Tiny | 5/9 | [6/9](verification/unseen-tiny-v18.json) | [8/9](verification/endpoints-tiny-v18.json) |
| S | 6/9 | [6/9](verification/unseen-s-v18.json) | [8/9](verification/endpoints-s-v18.json) |

两种模型补采后均有 11/12 个区间同时达标，12/12 个区间通过占用检查。剩余的 MVI_40854 在两种模型下都漏计 7 次，与[轨迹复核](CAMERA-AUDIT.md#在工作台复核未通过的片段)中的两条轨迹一致。这些录像参与了规则开发，结果用于回归检查。新机位需用独立录像核对侧边裁切和排队车流。

## 配置 17 的排队起步复测

车辆排队时常贴近统计线停住，越线前的位移不足以确认一次通行。配置 17 只对水平线启用额外判断。需要实测交点，且从起始观测到交点至少 2 秒。过线后至少再观察 8 步、累计至少 600 毫秒。相邻帧相隔不超过 100 毫秒，框中心至少有 6 步沿通行方向各前进相邻平均框高的 1/128，最后 4 帧的置信度均不低于 0.5。还要求上下边缘共同移动，避免把框变大当成车辆前进。检测中断或边缘明显回退会中止本次补充确认。原有确认路径和配置 1–16 保持原样。

比较时只调整 `schema_version`。两种模型使用相同的录像范围、采样方案、标签和判定门槛。下表的三项计数依次是命中、误计、漏计。达标要求越线和占用同时通过，同一录像拆出的所有区间都通过才计入整段。

| 录像 | 模型 | 配置 16 | 配置 17 | 整段达标 |
| --- | --- | --- | --- | --- |
| 原有 22 段 | [Tiny](verification/passage-tiny-v17.json) | 310 / 6 / 28 | 310 / 6 / 28 | 16/22 |
| 原有 22 段 | [S](verification/passage-s-v17.json) | 313 / 3 / 25 | 314 / 3 / 24 | 17/22 |
| 新增 9 段 | [Tiny](verification/unseen-tiny-v17.json) | 197 / 4 / 17 | 199 / 4 / 15 | 4/9 → 5/9 |
| 新增 9 段 | [S](verification/unseen-s-v17.json) | 200 / 3 / 14 | 200 / 3 / 14 | 6/9 |

[MVI_40714 的逐事件报告](verification/settled-audit-v17.json)中，Tiny 的 20 条参考越线从命中 16 条增至 18 条，误计仍为 1 条，计数 WAPE 从 15% 降至 5%，P95 确认延迟从 0.879 秒增至 1.306 秒。MVI_40773 使用 S 时由 11 次命中增至 12 次，P95 从 0.403 秒增至 1.103 秒。延迟按事件时间到确认帧的媒体时间差计算。低延迟告警场景需先核对这项变化。

夜间 [Tiny](verification/rate-tiny-v17.json) 和 [S](verification/rate-s-v17.json) 的双帧率复测中，只有 12.5 fps 的 S 多命中上述 MVI_40773 的 1 次，已计入原有 22 段。25 fps 未出现变化。全部对照中，原命中未丢失，误计未增加。

对新增 9 段单独[补采真实末帧](#补采真实末帧)，[Tiny](verification/endpoints-tiny-v17.json) 同时达标的区间从 8/12 增至 10/12，整段从 5/9 增至 7/9。[S](verification/endpoints-s-v17.json) 从 9/12 增至 11/12，整段从 6/9 增至 8/9。两种模型的占用都达到 12/12。Tiny 在 MVI_40851 仍有 2 次误计，MVI_40854 两种模型均漏计 7 次，详见[原始轨迹复核](CAMERA-AUDIT.md#在工作台复核未通过的片段)。这些录像已用于分析和调整规则，不能由此推算新机位的通过率。

## 配置 16 的开场越线复测

当录像开头两帧之间发生越线时，首帧的车辆可能已经十分接近统计线。配置 15 要求先看到车辆与线拉开距离，这些车辆缺少早期观测。配置 16 为连续观测段的开头保留首步实测交点，只在后续动作足以确认时计数。

此规则只处理水平线。前两帧的框底中心须在有限线段内实际穿越，避开两端。相邻观测间隔不超过 100 毫秒，检测置信度至少 0.5，框不能被裁切。框顶和框底须持续同向移动，在 600 毫秒内至少获得三次过线后观测，并满足位移和稳定帧数要求。触线折返、单帧跳动、缺帧和断流都不能直接确认越线。

在 MVI_40712 的 27 次参考越线中，两个模型均从 24 次匹配提升到 25 次，误计均为 0。第 1、2 帧之间发生的越线在第 6 帧确认，时间为 400 毫秒。可直接用原生程序检查 [Tiny 审计报告](verification/opening-audit-v16.json)。

~~~sh
_build/native/release/build/cmd/cmd.exe summarize verification/opening-audit-v16.json
~~~

本次改动参考了新增 9 段中的失败样本。这组结果用于检查修复是否有效。表中 22 段和 9 段均保留原有 12.5 fps 采样方式，夜间 8 段属于原有 22 段，不重复计入总数。

| 测试范围 | 模型 | 命中 / 误计 / 漏计，配置 15 → 16 | 整段通过 |
| --- | --- | --- | --- |
| 原有 22 段 | [Tiny](verification/passage-tiny-v16.json) | 310 / 6 / 28 → 310 / 6 / 28 | 16/22 |
| 原有 22 段 | [S](verification/passage-s-v16.json) | 313 / 3 / 25 → 313 / 3 / 25 | 17/22 |
| 新增 9 段 | [Tiny](verification/unseen-tiny-v16.json) | 196 / 4 / 18 → 197 / 4 / 17 | 3/9 → 4/9 |
| 新增 9 段 | [S](verification/unseen-s-v16.json) | 199 / 3 / 15 → 200 / 3 / 14 | 5/9 → 6/9 |

在夜间 8 段的 12.5 fps 和 25 fps 对照中，[Tiny](verification/rate-tiny-v16.json) 和 [S](verification/rate-s-v16.json) 的匹配、误计、漏计和占用结果在配置 15 与 16 之间保持一致。两档帧率下仍各有 6/8 段通过。

### 补采真实末帧

对新增 9 段的 12 个连续区间固定使用配置 16。先校验原始检测缓存和配置 16 的逐段结果，再只对 10 个未采到末帧的区间各补做一次真实 JPEG 推理。标签、时间范围、统计线和验收门槛保持不变。两个模型的审计帧数均从 6,420 增至 6,430，观测时长从 512.64 秒增至 513.04 秒，覆盖了全部标注时长。

| 模型 | 占用通过 | 越线与占用同时通过 | 整段通过 | 仍未通过的录像 |
| --- | --- | --- | --- | --- |
| [Tiny](verification/endpoints-tiny-v16.json) | 10/12 → 12/12 | 7/12 → 9/12 | 4/9 → 6/9 | MVI_40714、40851、40854 |
| [S](verification/endpoints-s-v16.json) | 10/12 → 12/12 | 9/12 → 11/12 | 6/9 → 8/9 | MVI_40854 |

补采只改变了覆盖时长，未改变越线匹配、误计、漏计以及占用误报和漏报时间。两个模型在 MVI_40854 的 7 条未匹配参考集中在两辆画面侧边的公交车，其中 2 条在同一时刻方向相反。这里按参考事件计数，同一辆车可能对应多次越线。评测保留全部参考事件和原有防抖限制。

### 复现配置 16 至 18

准备[原有 22 段的检测记录](#复现配置-14)以及[新增 9 段的图像和检测缓存](#复现新增录像)。以下命令分别检查固定采样的配置变更、夜间帧率以及末帧补采。退出码 3 表示已完成评测且有未达标片段，退出码 2 表示输入或执行错误。

~~~sh
mode=--departure
version=18
out=_build/departure
# 复现配置 17 时改用 mode=--settled、version=17 和 out=_build/settled
# 复现配置 16 时改用 mode=--opening、version=16 和 out=_build/opening
for m in tiny s; do
  for suite in passage rate unseen endpoints; do
    case "$suite" in
      passage) set -- --review-dir "_build/validation-10/final/review-$m" --night-recordings _build/acceptance/ua-recordings ;;
      rate) set -- --night-recordings _build/acceptance/ua-recordings ;;
      unseen) set -- --recordings "_build/unseen/detections-$m" ;;
      endpoints) set -- --recordings "_build/unseen/detections-$m" --model "_build/data/yolox_$m.onnx" ;;
    esac
    python "scripts/verify_$suite.py" "$mode" --archive _build/data/ua-detrac-orig.zip \
      --detector "yolox-$m" "$@" --audit-dir "$out/$suite-$m" \
      --output "$out/$suite-$m-v$version.json" || test "$?" -eq 3 || exit 2
    cmp "$out/$suite-$m-v$version.json" "verification/$suite-$m-v$version.json" || exit 2
  done
done
p="$out/endpoints-tiny/coverage/MVI_39051_1061-1120"
exe=_build/native/release/build/cmd/cmd.exe
"$exe" coverage "$p-bundle.json" "$p-before.ndjson" "$p-occupancy.json" || test "$?" -eq 3
"$exe" coverage "$p-bundle.json" "$p-after.ndjson" "$p-occupancy.json"
~~~

最后两条命令分别检查补采前后的同一区间。原始输入缺少 [44.72, 44.76) 秒的观测，补采后缺口消失。另一段 MVI_39271 的第 1 至 76 帧缺少 [2.96, 3.00) 秒，同样可用 `MVI_39271_1-76` 对照复核。

## 配置 15 的夜间双帧率复测

配置 14 在确认画面侧边被裁切的车辆时，检查相交前后两个采样间隔。在 12.5 fps 下这段时间是 160 毫秒，到 25 fps 只剩 80 毫秒。某些车辆在此时还没有完全离开统计线。

配置 15 在相邻采样间隔不超过 50 毫秒时保留相交前的实测框，最多保留 200 毫秒。它只处理水平统计线。车辆须连续向画面侧边移动，可见框逐帧变窄，框顶沿越线方向移动，置信度至少为 0.5，末两帧还要满足原有几何判定。断帧、反向或停止收缩会丢弃这段证据。

8 段夜间录像共 147 次参考越线。同一模型的两档输入来自同一批 25 fps 检测记录。保留配置 14 的车宽筛选、排队区和评分门槛。表内依次列出命中、误计、漏计。

| 模型 | 帧率 | 配置 14 | 配置 15 | 配置 15 的 F1 | 计数 WAPE | 同时达标 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [Tiny](verification/rate-tiny-v15.json) | 12.5 | 137 / 2 / 10 | 137 / 2 / 10 | 0.9580 | 5.44% | 6/8 |
| Tiny | 25 | 136 / 3 / 11 | 137 / 3 / 10 | 0.9547 | 4.76% | 6/8 |
| [S](verification/rate-s-v15.json) | 12.5 | 138 / 1 / 9 | 138 / 1 / 9 | 0.9650 | 6.80% | 6/8 |
| S | 25 | 137 / 3 / 10 | 138 / 3 / 9 | 0.9583 | 6.80% | 6/8 |

同帧率对比时，两个模型都只在 25 fps 的 MVI_40793 找回 1 次越线，均未丢失原有匹配。全部区域占用结果保持一致。MVI_40742 和 MVI_40793 仍未通过越线检查。可以用[逐线检查](CAMERA-AUDIT.md#切换前逐条检查计数线)离线复核后一段。

换帧率会改变匹配到的车辆。以配置 15 的 S 为例，25 fps 相对 12.5 fps 找回 2 次，也丢失 2 次，误计由 1 次增加到 3 次。报告的 `rate_changes` 单独列出这类差异。`stride_2` 是 12.5 fps，`stride_1` 是 25 fps。抽帧后若末尾缺少 40 毫秒的观测，区域占用比例和对应真值均按实际观测时长计算，覆盖率仍以整个标注时段为分母。

### 复现配置 15

先按[夜间评测](README.md#复现夜间评测)生成两种模型的全帧率检测记录。下例校验检测记录和 XML 摘要，并将 12.5 fps 的基线与原有配置 14 结果核对。退出码 3 表示结果含未通过片段。输入或运行错误返回 2。

~~~sh
out=_build/validation-15
for model in tiny s; do
  python scripts/verify_rate.py --archive _build/data/ua-detrac-orig.zip \
    --night-recordings _build/acceptance/ua-recordings --detector "yolox-$model" \
    --audit-dir "$out/$model" --output "$out/rate-$model-v15.json" \
    || test "$?" -eq 3 || exit 2
  cmp "$out/rate-$model-v15.json" "verification/rate-$model-v15.json" || exit 2
done
cmp "$out/tiny/stride_1/MVI_40793.json" verification/rate-audit-v15.json
~~~

不下载录像也可运行 `python3 scripts/verify.py --bundle-schema 15 --suite recovery --output _build/recovery-15` 和 `python3 scripts/verify.py --bundle-schema 15 --suite bundle-switch --output _build/switch-15`，对照[故障恢复](verification/recovery-v15.json)和[版本回滚](verification/switch-v15.json)记录。

## 新增 9 段固定机位录像

[UA-DETRAC 测试集](https://www.kaggle.com/datasets/bratjay/ua-detrac-orig)的 40 份 XML 中有 31 份标为 `camera_state=stable`。去掉[原有 22 段](#配置-14-的越线复测)，剩下 9 段用于检验已固定的配置 13 和 14。这里按录像编号计数，多段录像可能来自同一物理机位。两版使用相同的检测记录、12.5 fps 采样、480 毫秒排队保持时间、原有统计线和区域。未对这 9 段拟合车宽筛选。

三段晴天录像存在缺标。MVI_39051 缺第 992–1060 帧，MVI_39211 缺第 477–570 帧，MVI_39271 缺第 77–80 帧。脚本按连续标注区间分别建立轨迹并保留原始时间，排除 167 帧。13,005 张原图中有 12,838 帧具备标注，抽样推理 6,503 帧，其中 6,420 帧参与审计。12 个连续区间共 214 次参考越线，含 2 个无越线区间。

| 模型 | 命中 / 误计 / 漏计 | F1 | 计数 WAPE | 越线通过 | 占用通过 | 同时通过 | 整段通过 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| [Tiny](verification/unseen-tiny-v14.json) | 196 / 4 / 18 | 0.9469 | 8.41% | 8/12 | 10/12 | 6/12 | 3/9 |
| [S](verification/unseen-s-v14.json) | 199 / 3 / 15 | 0.9567 | 6.54% | 10/12 | 10/12 | 8/12 | 5/9 |

配置 13 和 14 在这组录像的表内结果相同，没有找回或丢失参考越线。整段通过要求所有连续标注区间都通过。两种模型在 MVI_40712 和 MVI_40854 各漏计 3 次和 7 次。Tiny 另有 MVI_40714 和 MVI_40851 未通过越线检查。

两种模型的占用检查都在 MVI_39051 的 1061–1120 帧和 MVI_39271 的 1–76 帧失败。这两个短区间采用隔帧采样后，末尾各有 40 毫秒未观测，覆盖率分别为 98.31% 和 98.67%，低于 99%。原报告保留了两次失败。

### 复现新增录像

完成[原生构建](README.md#原生构建和回放)并安装视频依赖。下例从原始 ZIP 推理。也可以将 `--archive` 指向含全部测试标注的 `ua-test-xml.zip` 和这 9 个 `MVI_*.zip` 的目录，保留原始 ZIP 内部路径。再次运行时可用 `--recordings "$out/detections-$model"` 替换 `--model` 和 `--save-recordings` 两项。使用缓存时仍校验原图与检测记录摘要。

~~~sh
out=_build/unseen
for model in tiny s; do
  python scripts/fetch-demo.py --model-only --detector "yolox-$model" || exit 2
  python scripts/verify_unseen.py --archive _build/data/ua-detrac-orig.zip \
    --detector "yolox-$model" --model "_build/data/yolox_$model.onnx" \
    --save-recordings "$out/detections-$model" --audit-dir "$out/audit-$model" \
    --output "$out/unseen-$model-v14.json" || test "$?" -eq 3 || exit 2
  cmp "$out/unseen-$model-v14.json" "verification/unseen-$model-v14.json" || exit 2
done
~~~

## 配置 14 的越线复测

在配置 13 文件中把 `schema_version` 改为 14 即可逐机位复测，车宽和排队区规则不变。先保留旧配置，用同一份检测和标注运行 `audit`。如果下游用事件时间计算行程或班次边界，请同时核对原始相交时刻、估计时刻与确认帧。

### 统计线位置检查

原生构建后，可用[合成轨迹](examples/annotation.json)检查原线及其上下各平移画面高度 1%、2% 的平行线。

~~~sh
exe=_build/native/release/build/cmd/cmd.exe
"$exe" review-line examples/annotation.json
~~~

每行报告统计越线次数、实际越线的轨迹数、近线往返对数、往返涉及的越线次数，以及侧边裁切、靠近端点的越线次数。相邻两对往返共用的那次越线只计一次。交点距任一端点不超过当时插值框宽的 1/8 视为靠近端点。夹住交点的任一框距画面左右边界不超过 1 像素就标为侧边裁切。两类标记可以重叠。超出画面的平行线会跳过。

[阴天 MVI_39501](verification/line-review-v14.json) 的原线在画面高度的 63%。19 条轨迹产生 30 次参考越线，10 对近线往返涉及 11 次越线。向上移到 62% 后有 25 次，向下移到 64% 后只有 18 次且少了一条轨迹。现场布线应核对目标车道、遮挡范围和实际通行方向。工具不自动移动统计线，以下对照仍按原线计算全部 30 次参考越线。

### 配置 14 如何处理越线

- **遮挡与重复框**。相邻观测间隔不超过 100 毫秒时，前两个置信度低于 0.25 的非裁切框可暂时关联。首框分数至少 0.15，第二框分数上升，第三框至少 0.4 且运动方向一致。已有轨迹优先。两个不同轨迹在同一机位、同一连续片段、同一条线上产生同类别同方向的越线时，检查证据帧是否重叠。原始相交时间相差不超过 200 毫秒，确认相隔不超过两帧和 200 毫秒，确认框交并比至少 0.45 且交集覆盖较小框至少 80%，才保留先确认的一次。拥堵时要复核紧跟的两辆车是否被合并。
- **有限线段端点**。水平线上，检查车辆从段外斜入时不足半像素的交点余量、沿端点缓慢漂入，以及临近端点朝外离开时的低置信度前框。侧边裁切车辆仍需观测到真实相交。若连续两帧在同一侧被裁切、可见框持续收窄、框顶与中心同向推进，两帧底边都越过至少 1/32 框高，则可以在车辆消失前确认。更大的稳定帧数和原有时限仍生效。
- **录像开头**。对片段第一帧已经出现、之后持续接近镜头的车辆，强置信观测覆盖相交前至少 0.5 秒、相交后至少 0.6 秒、合计至少 1.5 秒，且框宽和框高均增大至少 25% 时，结合中心和框顶运动确认。中途出现的车辆不能借用这条规则。
- **贴线后起步**。在至少 1 秒的连续强置信接近后，车辆过线但至少 400 毫秒仍停留在框投影尺寸的 1/32 内，才尝试[重新估时](src/engine/departure_time.mbt)。用相邻帧插值求出越过 1/16 和 1/8 的时刻 t1、t2，按匀速估计 `t1 − (t2 − t1)`。两次观测门槛的间隔至少 200 毫秒，估计必须晚于初触且早于 t1。运动反复或证据不足时沿用原时间。确认时限始终从实测相交时刻计算，估时不会延长等待期限。

只有发生估时的事件带有 `raw_contact_us`。工作台的事件详情显示两种时间，班次 CSV 末列保留初触时间，未估时则留空。去重以原始接触时刻为准。确认延迟按 `confirmed_pts_us − pts_us` 统计，估时后这个数值可能变小，即使确认帧没有提前。

### 两套检测器的复测结果

复用配置 13 的 22 段录像、每个模型 14,286 帧检测、338 次标注越线及 4 段车宽筛选设置。两版本的占用和被筛除的框数逐段一致，匹配容差仍为 ±500 毫秒。样本参与过规则设计，结果用于检查版本变化，尚未验证新机位的泛化效果。

| 模型 | 命中 | 误计 | 漏计 | 合并计算的 F1 | 越线和占用同时达标 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Tiny](verification/refine-tiny-v14.json) | 307 → 310 | 14 → 6 | 31 → 28 | 0.9317 → 0.9480 | 15 → 16 |
| [S](verification/refine-s-v14.json) | 310 → 313 | 6 → 3 | 28 → 25 | 0.9480 → 0.9572 | 16 → 17 |

两者均保留原有命中，各新增两次越线确认，另有一次通过重新估时匹配成功。MVI_40774 的端点误计消失，两模型都从未达标转为达标。夜景 MVI_40793 各找回一次侧边裁切越线。Tiny 在 MVI_39371 找回一次遮挡越线，S 在 MVI_40864 找回一次录像开头的越线。

在工作台「模型对比」点击「慢车估时复测」，选择「候选找回」。[MVI_40891 的 Tiny 报告](verification/refine-audit-v14.json)中，574–589 帧记录的首次碰线为 45.913751 秒，估计越线时刻为 46.306417 秒，标注为 46.533125 秒。偏差从提前 619 毫秒减至提前 227 毫秒。两版使用同一确认帧和确认框。轨迹编号由各版独立分配。该段仍有 2 次漏计。

**仍需处理的偏差**。MVI_39371 的 Tiny 消除 2 次误计、找回 1 次，计数 WAPE 从 11.11% 升至 14.81%。MVI_40742 两模型都从 1 次误计降到 0 次，但仍各漏计 3 次，WAPE 从 14.29% 升至 21.43%。这些场景中原先的误计抵消了部分漏计。两份汇总仍为 `passed: false`，不宜全量切换。两模型共同未通过的录像是 MVI_39501、MVI_40901、MVI_40891、MVI_40742 和 MVI_40793。

### 复现配置 14

先按[复现配置 12](#复现配置-12)准备检测记录和原始 XML。下例复用仓库内的配置 13 参数与基线结果，校验录制数据摘要、车宽配置及占用。逐段报告和候选配置写入 `--audit-dir`。退出码 3 表示仍有片段未通过。脚本运行错误或文件不一致会中止复现。

~~~sh
out=_build/validation-14
for model in tiny s; do
  python scripts/verify_passage.py --refine --archive _build/data/ua-detrac-orig.zip \
    --review-dir "_build/validation-10/final/review-$model" \
    --night-recordings _build/acceptance/ua-recordings --detector "yolox-$model" \
    --audit-dir "$out/$model" --output "$out/refine-$model-v14.json" \
    || test "$?" -eq 3 || exit 2
  cmp "$out/refine-$model-v14.json" "verification/refine-$model-v14.json" || exit 2
done
cmp "$out/tiny/MVI_40891.json" verification/refine-audit-v14.json || exit 2
_build/native/release/build/cmd/cmd.exe review-line \
  _build/validation-10/final/review-tiny/MVI_39501-labels.json > "$out/line-review.json" || exit 2
cmp "$out/line-review.json" verification/line-review-v14.json
~~~

无需下载录像即可运行 `python3 scripts/verify.py --bundle-schema 14 --suite recovery --output _build/recovery-14` 和 `python3 scripts/verify.py --bundle-schema 14 --suite bundle-switch --output _build/switch-14`。对照[故障恢复](verification/recovery-v14.json)和[版本回滚](verification/switch-v14.json)记录。

## 配置 13 的车宽筛选

固定机位中，近处的窄小目标有时会被检测为汽车。配置 13 可以根据检测框底边的高度设置最小车宽。默认关闭。需要统计自行车、摩托车等窄目标，或车辆经常被遮挡、贴边裁切时，先检查会漏掉哪些车。

### 用标注生成候选配置

按 [原生构建和回放](README.md#原生构建和回放)构建后，在仓库根目录运行以下命令。示例是 100 × 100 的合成画面，3 辆车各出现 3 帧，无需模型或数据集。

~~~sh
exe=_build/native/release/build/cmd/cmd.exe
"$exe" fit-width examples/width-tracks.json
"$exe" fit-width examples/width-tracks.json examples/width-base.json > _build/width-candidate.json
~~~

第一条命令输出标注摘要、样本数和建议门槛。示例在统计线处的最小车宽为 12 像素，画面底部为 24 像素。第二条命令读取配置 12–18，将配置 12 升为 13，配置 13 至 18 则保留原版本。它要求机位 ID 和水平线段与标注一致，保留线段方向、其他机位与区域规则。若已有车宽筛选，则替换该机位的设置。标注不足时退出码为 3，摘要中的 `width_filter` 为 `null`，指定基线时标准输出为空。输入无效返回 2。请将输出写到新文件，确认退出码为 0 后再用另一段录像运行 `audit`。

- [轨迹文件](examples/width-tracks.json)沿用 `annotate` 的格式。仅取底边中心落在水平线段的横向范围内、距线不超过画面高度 5% 的框，剔除距任一画面边缘不超过 1 像素的框。至少 3 条轨迹各有 3 个有效框才可估计。
- 对每条轨迹分别计算「框宽占画面宽度的比例 ÷ 底边纵坐标占画面高度的比例」的中位数。取这些中位数中最小值的 2/3 作为 `min_width_at_bottom`，`horizon_y` 固定为 0。长时间停留的车和短轨迹各贡献一个中位数。
- 手动设置时，`min_width_at_bottom` 取值为 (0, 1]，`horizon_y` 为从画面顶部向下量的比例，取值为 [0, 1)。设底边纵坐标比例为 y、地平线为 h，最小框宽为 `画面宽度 × min_width_at_bottom × max(0, y − h) / (1 − h)`。等于门槛的框保留。删除机位的 `width_filter` 字段即可关闭，不能写成 `null`。
- 输入校验和置信度过滤之后、跟踪之前执行筛选。规则影响该机位的所有类别、统计线和区域。所有框被排除的帧仍计入观测时间。`width_rejected` 按帧累计被排除的框数，同一辆车可以多次计入。机位视角、焦距或裁切范围变化后应重新标定。

### 22 段录像的结果

每个模型复用配置 12 的 14,286 帧检测记录（12.5 fps）和 338 次人工标注越线，保持评分门槛、排队区和统计线不变。4 段启用筛选，另 18 段作为对照。两模型都没有找回或丢失原来匹配的越线，逐段确认延迟 P95 也没有变化。

| 模型 | 命中 / 漏计 | 越线误计 | 越线与占用同时达标 | 空闲误报累计 | 占用漏报累计 |
| --- | --- | --- | --- | --- | --- |
| [YOLOX-Tiny](verification/width-tiny-v13.json) | 307 / 31 | 18 → 14 | 13 → 15 | 32.60 → 19.76 秒 | 29.76 → 30.04 秒 |
| [YOLOX-S](verification/width-s-v13.json) | 310 / 28 | 9 → 6 | 15 → 16 | 23.88 → 17.44 秒 | 14.16 → 14.44 秒 |

雨天用 MVI_40863 的 4 条轨迹（1,750 个框）估计，统计线处门槛为 115.09 像素。将相同参数用于 MVI_40864 后，两个模型各消除 3 次误计，Tiny 保留 15 次命中，S 保留 14 次命中且仍漏计 1 次。在工作台「模型对比」点「车宽筛选复测」可查看 [Tiny 的报告](verification/width-audit-v13.json)。2,238 个框被排除，空闲误报从 7.88 秒降到 1.68 秒，代价是占用漏报从 1.60 秒增加到 1.80 秒。

夜间用 MVI_40742 的 16 条轨迹（1,923 个框）估计，统计线处门槛为 62.60 像素。应用到 MVI_40743 后，Tiny 空闲误报从 7.20 秒降到 0.56 秒，占用漏报从 0.44 秒增加到 0.52 秒。S 在该段的两项时长不变。MVI_40742 仍有 3 次越线漏计。MVI_40901 的检测中断、MVI_40891 的时间偏差等问题仍需单独处理。

两组参数都在来源片段和另一段构图相近的录像上复测。配对依据是画面布局，未核实物理机位是否相同。曾试用 3/4 系数，两个模型在 MVI_40864 都丢失了约 18.22 秒处的一辆小车，因而改用 2/3。选片和调参看过目标片段，表中结果属于开发复测。实际接入应使用同一机位另外采集的录像评估，特别检查小车、遮挡和排队场景。

### 复现配置 13

先准备[配置 12 的检测记录](#复现配置-12)。脚本分别核对标注与检测记录的摘要，并逐段检查基线是否与配置 12 一致。两份总报告均有未通过的片段，预期退出码为 3。单段报告及其候选配置写入 `--audit-dir`，可以分别导入工作台和用于回放。

~~~sh
out=_build/validation-13
for model in tiny s; do
  python scripts/verify_passage.py --width --archive _build/data/ua-detrac-orig.zip \
    --review-dir "_build/validation-10/final/review-$model" \
    --night-recordings _build/acceptance/ua-recordings --detector "yolox-$model" \
    --audit-dir "$out/$model" --output "$out/width-$model-v13.json" \
    || test "$?" -eq 3 || exit 2
  cmp "$out/width-$model-v13.json" "verification/width-$model-v13.json" || exit 2
done
cmp "$out/tiny/MVI_40864.json" verification/width-audit-v13.json
~~~

不下载录像也可以验证配置切换和故障恢复。分别运行 `python3 scripts/verify.py --bundle-schema 13 --suite bundle-switch --output _build/switch-13` 和 `python3 scripts/verify.py --bundle-schema 13 --suite recovery --output _build/recovery-13`，与[切换记录](verification/switch-v13.json)和[恢复记录](verification/recovery-v13.json)对照。

## 配置 12 的慢车越线复测

适用于排队后缓慢起步、检测频率达到 10 fps 的车辆。在配置 11 文件中只将 `schema_version` 改为 12 即可试用。输入仍为 DetectionFrame v1。配置 1–11 的越线与占用规则保持原样。先用目标机位的录像执行 `audit`，确认计数和延迟都适合现场，再切换网关配置。

在原确认条件尚未满足时，[慢车规则](src/engine/passage_v12.mbt)按以下条件检查同一条连续轨迹。

- 从起点到实际碰线至少 1 秒。相邻观测间隔不超过 100 毫秒，检测分数至少 0.5，框未被画面裁切。弱框打断慢车证据，之后可在线前重新积累。
- 过线至少 400 毫秒，在目标侧连续观测至少 6 次。最后两帧均离开原有的线边缓冲区，最后两步同向推进。仍需满足配置中的稳定帧数、原有确认时限和有限线段范围。
- 按框在统计线法向上的投影尺寸计算，中心至少前进平均尺寸的 1/4，框顶和框底中心各前进至少 1/8。相对过线后第一次观测，中心还需前进至少 1/16，防止检测框一次跳变后的微小抖动触发事件。事件时间保留实际相交时刻。

### 两个模型的 22 段对照

[Tiny 逐段结果](verification/passage-tiny-v12.json)和 [S 逐段结果](verification/passage-s-v12.json)覆盖原有 6 段、追加 8 段与[夜景 8 段](verification/night-v10.json)。共 338 次参考越线。每个模型回放 14,286 帧，采样率为 12.5 fps。两版使用相同的整帧检测、统计线、忽略区和 480 毫秒排队区延续设置，44 组占用指标逐项一致。雨天片段参与了问题分析，夜景也已有历史越线结果，本轮验证的是这些片段上的版本变化。

| 模型 | 命中 11 → 12 | 误计 | 漏计 11 → 12 | 越线通过 11 → 12 | 联合通过 11 → 12 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Tiny | 304 → 307 | 18 → 18 | 34 → 31 | 13 → 14 | 12 → 13 |
| S | 308 → 310 | 9 → 9 | 30 → 28 | 15 → 15 | 15 → 15 |

两模型在 MVI_40891、MVI_40742 各找回 1 次，Tiny 还在 MVI_40773 找回 1 次。只有 Tiny 的 MVI_40773 从未通过变为通过，确认延迟 P95 由 404 毫秒升至 601 毫秒。这里的延迟按媒体时间计算，从相交时刻到确认帧。没有片段丢失原来命中的参考事件。仍有 9 段 Tiny 和 7 段 S 未联合通过，两份汇总均为 `passed: false`。

### 在工作台复核慢车

打开「模型对比」中的「慢车越线复测」或导入 [MVI_40891 的 Tiny 报告](verification/slow-audit-v12.json)。

- 选择「候选找回」。参考时刻 17.560 秒，检测轨迹在 17.315 秒越线，第 232 帧确认。原标注在约 0.31 秒内往返越线 3 次，另外 2 次仍按漏计处理。该段 F1 从 0.6667 升至 0.7500，低于 0.90。
- 选择「时间偏差复核」。第 574–589 帧对应的预测比 46.533 秒的标注早 619 毫秒，超过 ±500 毫秒的匹配容差，仍计 1 次误计和 1 次漏计。需结合录像判断是否为同一辆车。
- 另一段雨天录像 MVI_40901 的车辆在左侧边缘离场，参考框底越过统计线最远约 1 像素。两模型均未得到足够的离线距离，唯一一次参考越线仍未命中。

配置 12 的 `compare` 和 `audit` 报告增加 `timing_review`。同机位、会话、统计线和方向的未匹配预测及标注在 1 秒内互为唯一候选时才提示。下标 `missing_index` 和 `added_index` 从 0 开始，指向 `candidate.missing` 和 `candidate.added`。`offset_us` 为预测减标注，负数表示提前。复核记录不增加差异总数。

### 复现配置 12

先按[复现录像对照](#复现录像对照)生成两组日间检测记录，按[复现夜间评测](README.md#复现夜间评测)生成两组夜景检测记录。下面的脚本核对已有检测记录和标注，不再运行模型。使用分装数据时，`--archive` 可以直接指向测试集 XML 压缩包。

~~~sh
out=_build/validation-12
for model in tiny s; do
  python scripts/verify_passage.py --archive _build/data/ua-detrac-orig.zip \
    --review-dir "_build/validation-10/final/review-$model" \
    --night-recordings _build/acceptance/ua-recordings --detector "yolox-$model" \
    --audit-dir "$out/$model" --output "$out/passage-$model-v12.json" \
    || test "$?" -eq 3 || exit 2
  cmp "$out/passage-$model-v12.json" "verification/passage-$model-v12.json" || exit 2
done
cmp "$out/tiny/MVI_40891.json" verification/slow-audit-v12.json
~~~

退出码 3 表示有片段未通过，2 表示输入或执行错误。无需下载录像也可在原生构建后运行以下网关检查。[逐级切换与回滚](verification/switch-v12.json)保留了 24 条历史事件的 ID。[四路故障恢复](verification/recovery-v12.json)收到 24 个不同的事件回执，恢复后待投递清零。

~~~sh
python3 scripts/verify.py --bundle-schema 12 --output _build/replay-12
python3 scripts/verify.py --bundle-schema 12 --suite bundle-switch --output _build/switch-12
python3 scripts/verify.py --bundle-schema 12 --suite recovery --output _build/recovery-12
~~~

## 配置 11 的排队区复测

适用于停车等待也计入占用的区域。原有配置 1–10 继续沿用原算法。对同一机位，可以在一个区域使用 `queue`，在另一个区域保留 `motion`。同一区域两者互斥，未指定时沿用普通占用。直接用 MoonBit 构造 `RegionRule` 的调用方需新增 `queue: None` 或传入规则。旧 JSON 文件无需增加字段。

[示例配置](examples/queue-v11.json)的第一个区域使用以下设置。

~~~json
{
  "queue": {
    "hold_ms": 240,
    "exclude_centers_xyxy": [[0.05, 0.2, 0.18, 0.9]]
  }
}
~~~

- 区域按框底中心判定。忽略矩形按框的几何中心判定，坐标归一化，包含左上边界，排除右下边界。最多 16 个矩形，空数组表示全画面参与。现场应根据车道、路边停车位和遮挡物单独划定。忽略规则只影响指定区域，保留原检测记录和越线事件。
- `hold_ms` 为 0–500 的整数，0 表示仅启用忽略区。起始检测须满足模型最低分和 MBMOT 建轨阈值 0.25。至少连续 `max(2, stable_frames)` 次观测同类目标，框与初始框的交并比不低于 0.65，两个方向的中心偏移分别不超过两框较小宽、高的 1/8。符合位置条件的弱框可以延续证据。
- 短时丢失后，最多沿用已确认的稳定时长，且不超过 `hold_ms`。只有截止时间内完整的帧间区间才可延续。跟踪计数为零时按 1 辆估算，计入占用时长、车辆累计时长和峰值。已有车辆计数时不叠加。断流、跳号、分辨率变化或切换会话均清空状态。
- 通过 `check-queue` 或 `audit` 后再切换。沿线驶离的慢车也可能符合短时稳定条件，应重点检查空闲误报。

### 复测结果与限制

使用[配置 10 的同一批录像](#两个模型的-14-段对照)、同一份检测流、人工轨迹及阈值。每个模型共 8,702 个采样帧。对照保留 Urban1 运动过滤，候选在同一多边形改用排队占用，按 UA-DETRAC 的 `ignored_region` 标注设置忽略矩形，延续上限 480 毫秒。表中时长为各组汇总，单位为秒。逐段记录见 [Tiny](verification/queue-tiny-v11.json) 和 [S](verification/queue-s-v11.json)。

| 模型与片段 | 空闲误报 10 → 11 | 有车漏报 10 → 11 | 占用通过 10 → 11 | 联合通过 10 → 11 |
| --- | ---: | ---: | ---: | ---: |
| Tiny 原有 6 段 | 14.88 → 11.96 | 1.56 → 2.88 | 5 → 4 | 3 → 3 |
| S 原有 6 段 | 15.52 → 11.08 | 1.48 → 2.96 | 4 → 4 | 4 → 4 |
| Tiny 新增 8 段 | 5.84 → 8.76 | 233.76 → 21.16 | 2 → 7 | 1 → 6 |
| S 新增 8 段 | 5.60 → 8.36 | 237.44 → 6.04 | 2 → 8 | 1 → 6 |

这些片段已用于分析和比较参数。结果体现同批录像上的变化，缺少新机位的独立验证。原始检测框不做整帧剔除，脚本逐段核对检测摘要、配置 10 复测值、越线匹配与确认延迟。两种模型的越线结果均未改变。

1. 新增 8 段中，Tiny 仅移除运动过滤后漏报降至 30.20 秒。再加 240 毫秒延续和忽略区为 22.84 秒，480 毫秒为 21.16 秒。S 在这三种设置下均为 6.04 秒。两模型在新增片段中单独加入忽略区的汇总收益均为零。
2. 对全程空闲的 MVI_40902，Tiny 直接移除运动过滤会误报 40.08 秒。加入机位忽略区后降至 0.24 秒。把这一机位的设置用于另一机位可能屏蔽真实车辆。
3. [MVI_40904](verification/queue-audit-v11.json) 的 Tiny 漏报从 46.88 秒降至 4.88 秒，可在工作台点击「排队区漏报复测」查看。MVI_40901 仍漏报 8.72 秒，错误占比 16.34%。两种模型在 MVI_40901 和 MVI_40891 上仍未通过越线检查。原有片段中，MVI_39501 的 Tiny 占用错误占比升至 10.04%，超过 10% 门槛。

### 用两段录像检查排队区配置

在仓库根目录完成原生构建后，可使用内置样例验证。演示在第一个区域接受停车占用，第二个区域继续使用运动过滤。

~~~sh
exe=_build/native/release/build/cmd/cmd.exe
python3 scripts/acceptance.py --check --output _build/queue-demo
p=_build/queue-demo/pilot
"$exe" check-queue "$p/v10.json" examples/queue-v11.json \
  "$p/train.ndjson" "$p/train.json" "$p/day.ndjson" "$p/day.json"
~~~

上例返回 `decision=candidate`。将最后一对输入换成 `rain.ndjson` 和 `rain.json`，候选在空闲区域误报，返回 `review`、退出码 3、`candidate=null`。输入错误返回 2。两个会话必须来自同一机位，禁止重用相同的检测序列。只允许从配置 10 升至 11，或在配置 11 至 16 内使用相同版本，且只能改变被检查机位的目标区域占用规则。要同时升级越线和排队区规则，先用 `audit` 对比越线版本，再对同版本配置运行 `check-queue`。两段录像均检查完整候选，不根据第二段重选区域。

有改动的区域在两段录像中均须观测到空闲和有车，总错误时长严格下降，空闲误报占空闲时长的比例和有车漏报占有车时长的比例增幅分别不超过 2 个百分点。所有区域须通过既有检查。全程有车或全程空闲的单段对照只能用于诊断。命令不会更改运行中的网关。

### 复现排队区对照

先按[复现录像对照](#复现录像对照)生成两个模型的 `--review-dir`。然后执行以下命令。若使用分装数据，可将 `--archive` 换成测试 XML 压缩包。复测直接回放已有检测记录。

~~~sh
out=_build/validation-10/final
for model in tiny s; do
  python scripts/verify_queue.py --archive _build/data/ua-detrac-orig.zip \
    --review-dir "$out/review-$model" --detector "yolox-$model" \
    --audit-dir "$out/queue-$model" --output "$out/queue-$model.json" || test "$?" -eq 3 || exit 2
  cmp "$out/queue-$model.json" "verification/queue-$model-v11.json" || exit 2
done
~~~

两份报告均有未通过片段，正常评测退出码为 3。汇总中 `motion` 和 `presence` 来自配置 10 对照，`hold_only` 和 `masks_only` 分别只用延续或忽略区，`queue_240ms` 和 `queue` 同时启用两项，上限分别为 240 和 480 毫秒。目录中的 `MVI_*.json` 为配置 10 对照 11 的逐机位报告，`-bundle.json` 为对应的候选配置。

[配置切换](verification/switch-v11.json)从 1 逐级升至 11 再回滚到 1，保留了 21 条历史事件。[四路故障恢复](verification/recovery-v11.json)处理 8 个会话、196 帧与 16 次缺测。接收端保留 24 个不同回执，积压清零。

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
