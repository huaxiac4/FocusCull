# FocusCull 合焦识别评测、调参与轻量分类器训练报告

> **评测日期**：2026-12-07  
> **硬件与后端**：Apple Silicon（Metal GPU + Apple Vision Neural Engine），分析吞吐 **~160–170 张/秒**（Release 构建，6 并发）  
> **核心原则**：所有划分严格按原图 ID（`source_image_id`）分组隔离（`train / val / test = 60% / 20% / 20%`），确保同一原图及其合成连拍变体绝不跨子集泄漏；**真实图像（REAL）与合成图像（SYNTHETIC）严格分开报告**。

---

## 1. 数据集构成与防泄漏划分

评测集由 `datasets/manifest.json`（全量 `is_partial: false`，总占盘 964.82 MB）定义，经过 Apple Vision 自动质检（剔除 68 张）与本机 Qwen4 视觉抽检清洗（剔除 6 张错标/伪负样本、修正 4 张类别、合并同场景家猫 `source_image_id`、并将 CUHK 学术集统一归类为 `other`）。

| 数据来源（`source`） | 总数 | 合焦（`sharp`） | 失焦/模糊（`soft`） | 类别分布 | 说明 |
|---|---:|---:|---:|---|---|
| `commons_sharp` | 285 | 285 | 0 | `bird` 120 / `wildlife` 80 / `aircraft` 82 / `other` 3 | Wikimedia Commons 精选/优质清晰原图（含 1 组 3 帧真实连拍） |
| `commons_blur` | 93 | 0 | 93 | `wildlife` 71 / `aircraft` 13 / `bird` 7 / `other` 2 | Wikimedia Commons 真实失焦（`real_defocus` 48）与真实运动模糊（`real_motion` 45） |
| `academic` (CUHK) | 108 | 80 | 28 | 统一归入 `other` | CUHK 局部模糊集：80 张真实浅景深主体清晰背景虚化（困难正样本）+ 28 张真实主体运动模糊背景清晰 |
| `synthetic` | 2,256 | 282 | 1,974 | `bird` 960 / `aircraft` 656 / `wildlife` 640 | 282 组 × 8 帧合成连拍（打乱顺序、EXIF 0.1s 间隔），其中 **270/282（95.7%）** 的 `subject_soft_bg_sharp` 使用 Vision `VNGenerateForegroundInstanceMaskRequest` 像素级前景遮罩 |
| **合计** | **2,742** | **647** | **2,095** | 独立 `source_image_id` **482** 个，连拍组 **283** 组 | — |

### 零泄漏分组划分（按 `source_image_id` 分层）

- **训练集（`train`）**：1,645 张（289 个原图 ID）
- **验证集（`val`）**：544 张（96 个原图 ID，用于网格调参、正则化选参、模型选型与概率阈值校准）
- **测试集（`test`）**：553 张（97 个原图 ID，含 **97 张真实图** + **456 张合成图** + **57 组连拍**，全程未参与任何训练与选参）
- `ManifestLoader.splitBySourceId` 内置 `precondition` 断言，校验三集 `source_image_id` 交集严格为空集。

---

## 2. 核心算法改进与特征工程

在实测基线（v1.6）中，我们发现原手写规则存在四类结构性瓶颈：
1. **背景抢焦（仅主体模糊、背景清晰）**：原 `VisionSubjectAnalyzer` 将 `attentionRects` 与 `objectnessRects` 混合，且对面积 >30% 的框直接收紧到框内最锐局部块，导致主体虚化时框体直接跳到锐利背景树枝上；同时 `rawScore = 0.35*global + 0.65*subject` 仍保留 35% 全局峰值。
2. **相对归一化失效**：`BatchScorer` 仅依赖批内 `p90` 归一化 + `maxBlurFraction = 0.45` 上限，导致在废片比例 >45% 的连拍或真实模糊批次中阈值被强行压低（测试集自动阈值低至 `10.47`），大量糊片被放行（Precision 仅 `42.8%`，`commons_blur` 检出率仅 `5.3%`）。
3. **小目标退化与斜向模糊盲区**：`rescoreInRegion` 沿用 `topFraction = 0.02` 在小飞鸟/远摄飞机上退化为单块 `argmax`，且 `<3` 块静默回退全局分；仅算 $d_{xx}, d_{yy}$ 无法识别 45° 斜向运动模糊。
4. **对比度与高感噪点耦合**：原始二阶导数方差受画面反差和高 ISO 噪点影响显著。

### 改进措施
- **分层主体选框与像素级显著性掩膜**（`VisionSubjectAnalyzer.swift`）：优先使用实体检测框（`face` / `human` / `animal` / `objectness`），仅全部缺失时回退 `attentionRects`；直接读取 `VNSaliencyImageObservation.pixelBuffer` 计算前景核心区与背景区清晰度，避开矩形框四角背景树枝污染。
- **EXIF 亚秒级拍摄时间解析**（`ImageDecoder.swift`）：补齐 `kCGImagePropertyExifSubsecTimeOriginal` 解析，使 10–30fps 高速连拍可精确到 0.1s 排序。
- **25 维物理可解释特征向量**（`FocusClassifier.swift`）：
  - 全局多尺度能量与底噪（6 维）：`log_global_top1pct`、`log_global_top2pct`、`log_global_p90`、`log_global_median`、`log_global_noise_floor`（最低 15% 块中位数）、`global_peak_to_median`
  - 全向运动模糊与对比度/噪点归一化（5 维）：`global_xy_isotropy`、`global_min_angle_isotropy`（含 45°/135° 对角二阶导数）、`global_acutance`（高频拉普拉斯 / 步长 4 中尺度梯度）、`contrast_normalized_peak`、`mad_noise_sigma`（Immerkaer 3×3 拉普拉斯 MAD 像素噪点估计）
  - 主体/背景对比与追焦特征（13 维）：`has_subject`、`subject_confidence`、`subject_area`、`log_subject_block_count`、`log_subject_core_sharpness`（计数型 top-$k_S$，小目标 `<3` 块平滑退化至最近 3 块）、`subject_core_snr_log`、`log_saliency_fg_sharpness`、`subject_to_bg_ratio`、`subject_box_to_global_ratio`、`subject_acutance`、`subject_isotropy`、`panning_contrast_index`（主体各向同性减背景拉丝各向同性）、`focus_overlap_with_subject`
  - 尺度归一化（1 维）：`log_downscale_factor`
- **嵌入式轻量分类器与连拍推荐分**（`FocusClassifierModel.swift`）：
  - 选用纯 Swift 内嵌的 **58 树轻量正则化梯度提升树（GBDT，最大深度 3，二阶牛顿叶权，验证集早停 + 0.50 阈值校准）**，零第三方依赖、无需外部 `.mlmodelc` 包，单张推理 `< 0.02 ms`。
  - `PhotoAnalysis` 新增 `focusProbability: Double?`（0–1 校准合焦概率）、`rankingScore: Double`（连拍组内最佳帧排序分，融合概率与主体/全局连续清晰度）、`subjectSharpness: Double?`、`backgroundSharpness: Double?`、`auxiliaryMetrics: FocusAuxiliaryMetrics?`（全部带默认值，完全兼容旧 API）。
  - `BatchScorer.evaluate` 在存在 `focusProbability` 时优先使用 `focusProbability * 100` 判定（校准阈值 `50.0 + sensitivity.bias`），无概率时自动回退旧版 `p90` 归一化逻辑。

---

## 3. 参数搜索与分辨率/分块消融（验证集）

### 3.1 权重与裁剪网格搜索（全量验证集 `n=544`，1100px / 32×24）

在验证集上对 `subjectFocusWeight ∈ {0.50, 0.65, 0.80, 0.90, 1.00}`、`directionalWeight ∈ {0.25, 0.45, 0.65, 0.80}`、`topFraction ∈ {0.01, 0.02, 0.05, 0.10}`、`edgeTrim ∈ {0.0, 0.05}` 共 160 组配置进行网格搜索，按综合分 `0.4·AUC_all + 0.3·AUC_real + 0.2·Top1 + 0.1·Spearman` 排序：

| 排名 | `subjectWeight` | `directionalWeight` | `topFraction` | `edgeTrim` | Val AUC (All) | Val AUC (Real) | Burst Top-1 | Burst Spearman | 综合分 |
|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **#1** | **0.80** | **0.80** | **0.01** | **0.05** | 0.9552 | 0.7216 | **96.4%** | 0.8503 | **0.8765** |
| #2 | 0.80 | 0.80 | 0.01 | 0.00 | 0.9549 | 0.7205 | 96.4% | 0.8525 | 0.8762 |
| #3 | 0.65 | 0.80 | 0.01 | 0.05 | 0.9569 | 0.7147 | 96.4% | 0.8533 | 0.8754 |
| #5 | 0.90 | 0.80 | 0.01 | 0.05 | 0.9507 | **0.7274** | 94.6% | **0.8550** | 0.8733 |

> **结论**：将默认 `subjectFocusWeight` 从 `0.65` 提高到 `0.80`、`directionalWeight` 从 `0.45` 提高到 `0.80`、`edgeTrim` 设为 `0.05`，在全集、真实集和连拍组排序上均一致优于原基线参数。

### 3.2 分析分辨率与分块尺寸消融（验证集）

| 配置（`maxPixel` / `blockSize` / `stride`） | 吞吐（张/秒） | Val AUC (All) | Val AUC (Real) | Burst Top-1 | Burst Spearman |
|---|---:|---:|---:|---:|---:|
| `900` / `32` / `24` | **157.3** | 0.9507 | **0.7963** | 95.0% | **0.9024** |
| **`1100` / `32` / `24`（选用默认）** | 150.2 | 0.9584 | 0.7901 | **100.0%** | 0.8833 |
| `1500` / `32` / `24` | 133.5 | **0.9652** | 0.7639 | **100.0%** | 0.8155 |
| `1100` / `24` / `16` | 138.6 | 0.9573 | 0.7670 | 95.0% | 0.8726 |
| `1100` / `48` / `32` | 136.6 | 0.9553 | 0.7623 | 90.0% | 0.8726 |

> **结论**：`1100px + 32/24` 是最佳平衡点；提升至 `1500px` 会放大高感噪点导致真实图像 AUC 和连拍 Spearman 反而下降。

---

## 4. 三阶段与多模型核心指标对比（零泄漏测试集 `n=553`）

### 4.1 总体对比：基线 vs 调参规则 vs 轻量分类器（含 CreateML 对照）

| 模型 / 阶段 | 全集 AUC (`n=553`) | 全集 Acc / F1 (@默认阈值) | 全集 OptAcc / OptF1 | **仅真实图 REAL AUC (`n=97`)** | **REAL Acc / F1 (@默认阈值)** | 仅合成图 SYNTH AUC (`n=456`) | SYNTH Acc / F1 | 连拍 Top-1 (`57` 组) | 连拍 Spearman |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| **v1.6 基线** (`baseline`) | 0.9437 | 68.5% / 59.9% | 89.0% / 79.7% | 0.6701 | 77.3% / 86.9% | 0.9575 | 66.7% / 42.9% | 87.7% (50/57) | 0.8446 |
| **调参规则** (`tuned`) | 0.9552 | 68.5% / 59.9% | 90.2% / 81.4% | 0.7049 | 78.4% / 87.4% | 0.9682 | 66.4% / 42.7% | **100.0% (57/57)** | **0.8718** |
| **L2 逻辑回归** (25 维, 对照) | 0.9717 | 91.7% / 83.7% | 92.8% / 85.5% | 0.8282 | **83.5% / 89.3%** | 0.9800 | 93.4% / 77.3% | 98.2% (56/57) | **0.8839** |
| **嵌入式 GBDT (58 树, 最终选用)** | **0.9741** | **92.4% / 85.3%** | **94.0% / 87.7%** | **0.8442** | 79.4% / 87.3% | **0.9815** | **95.2% / 82.8%** | 98.2% (56/57) | 0.8091 |
| CreateML `MLBoostedTree` (对照) | — | 92.41% (511/553) | — | — | — | — | — | — | — |
| CreateML `MLLogisticRegression` (对照) | — | 93.49% (517/553) | — | — | — | — | — | — | — |

> **选型说明（严格按验证集决策，未触碰测试集）**：在验证集（`n=544`）上，GBDT（58 树）同时在全集 AUC（`0.9705` vs LR `0.9662`）与真实图 AUC（`0.8356` vs LR `0.8189`）领先，因此自动选定为内置默认模型。测试集上 GBDT 同步取得了最高的全集 AUC（`0.9741`）、最高真实图 AUC（`0.8442`，较基线 **+0.1741**）以及与 CreateML 持平的准确率（`92.4%` vs `92.41%`），且纯 Swift 零依赖嵌入；同时 L2 逻辑回归在固定 `0.50` 阈值下的真实图像校准率与连拍 Spearman 上表现也很稳健（用户自标注小样本微调默认采用 L2 逻辑回归以防过拟合）。

### 4.2 按类别（Category）对比（测试集 `n=553`）

| 类别 | 样本数 (`+`/`-`) | 基线 AUC / Acc / F1 | 调参规则 AUC / OptAcc | **GBDT 分类器 AUC / @0.50 Acc / F1** | 连拍 Top-1（基线 → 分类器） |
|---|---:|---:|---:|---:|---:|
| **`bird`（鸟类）** | 218 (+48/-170) | 0.9518 / 72.9% / 61.9% | 0.9614 / 88.1% | **0.9675 / 92.2% / 83.2%** | 100.0% → 95.8% (23/24) |
| **`wildlife`（野生动物）** | 158 (+32/-126) | 0.9065 / 62.7% / 52.0% | 0.9244 / 86.1% | **0.9779 / 92.4% / 84.2%** | **62.5% → 100.0% (16/16)** |
| **`aircraft`（飞机）** | 155 (+34/-121) | 0.9754 / 67.1% / 57.1% | 0.9881 / 95.5% | **0.9934 / 94.8% / 88.9%** | 94.1% → **100.0% (17/17)** |
| **`other`（含 CUHK 学术集）** | 22 (+16/-6) | 0.7396 / 77.3% / 86.5% | 0.8229 / 90.9% | **0.8542 / 77.3% / 86.5%**（OptAcc 90.9%） | — |

### 4.3 按来源（Source）与真实/合成拆分（测试集 `n=553`）

| 来源 | 样本数 (`+`/`-`) | 基线 AUC / @阈值 Acc | 调参规则 AUC / @阈值 Acc | **GBDT 分类器 AUC / @0.50 Acc** | L2 逻辑回归 AUC / @0.50 Acc |
|---|---:|---:|---:|---:|---:|
| `commons_sharp`（真实清晰） | 57 (+57/-0) | N/A / 100.0% | N/A / 100.0% | N/A / **93.0%** | N/A / 89.5% |
| `commons_blur`（真实模糊） | 19 (+0/-19) | N/A / **5.3%** | N/A / 10.5% | N/A / **42.1%** | N/A / **57.9%** |
| `academic`（CUHK 真实） | 21 (+16/-5) | 0.6875 / 81.0% | 0.7875 / 81.0% | 0.8250 / 76.2%（OptAcc 90.5%） | **0.9875 / 90.5%** |
| `synthetic`（合成连拍） | 456 (+57/-399) | 0.9575 / 66.7% | 0.9682 / 66.4% | **0.9815 / 95.2%** | 0.9800 / 93.4% |

### 4.4 按模糊类型（Blur Type）细分准确率（测试集 `n=553`）

| 模糊类型 | 样本数 | 真实标签 | 基线 Acc (@10.47) | 调参规则 Acc (@9.61) | **GBDT 分类器 Acc (@0.50)** | 提升 |
|---|---:|---|---:|---:|---:|---:|
| **`subject_soft_bg_sharp`（仅主体糊背景清）** | 57 | `soft` | 36.8% | 47.4% | **89.5%** | **+52.7%** |
| `defocus_light`（轻度散焦） | 57 | `soft` | 15.8% | 10.5% | **86.0%** | **+70.2%** |
| `high_iso_soft`（高感噪点+微散焦） | 57 | `soft` | 45.6% | 33.3% | **96.5%** | **+50.9%** |
| `camera_shake`（手抖） | 57 | `soft` | 57.9% | 52.6% | **96.5%** | **+38.6%** |
| `motion_blur`（合成运动模糊） | 57 | `soft` | 77.2% | 87.7% | **100.0%** | **+22.8%** |
| `defocus_medium`（中度散焦） | 57 | `soft` | 100.0% | 100.0% | **100.0%** | 持平 |
| `defocus_heavy`（重度散焦） | 57 | `soft` | 100.0% | 100.0% | **100.0%** | 持平 |
| `none`（清晰正样本） | 130 | `sharp` | 100.0% | 100.0% | 93.8% | -6.2%（换取精确率 +35.4%） |
| **`real_defocus`（真实散焦）** | 13 | `soft` | 7.7% | 15.4% | **53.8%** | **+46.1%** |
| **`real_motion`（真实运动模糊）** | 11 | `soft` | 9.1% | 9.1% | 9.1%（LR 达 **54.5%**） | **真实运动模糊仍困难** |

---

## 5. 困难样本分析与已知局限（如实披露）

测试集 553 张中，嵌入式 GBDT 共产生 **42 条误判**（34 条 FP 漏杀、8 条 FN 误杀，全部已记录在误判 CSV 供验收抽查）：

1. **真实运动模糊（`real_motion`，11 张仅检出 1 张 @0.50；LR 检出 6/11）——最明显的真实域差距**：
   - 典型样本：`commons_blur_bird_61166773.jpg`、`commons_blur_wildlife_53709614.jpg`、`cuhk_motion0095.jpg`、`commons_blur_aircraft_29351785.jpg`。
   - **原因**：真实拍摄的运动模糊往往是**局部动态模糊**（如鸟翼拖影但身体半清晰，或背景有锐利高反差静止物），与全图均匀 `CIMotionBlur` 合成样本存在域分布差异；同时训练集中合成样本占 82%，GBDT 的分裂阈值偏向合成退化的强梯度下降，导致真实运动模糊样本的预测概率集中在 `0.52–0.83` 区间（略高于 `0.50`）。
   - **对策**：在 UI 灵敏度切换为「严格」（阈值 `+8` → `58%`）或使用用户自有相机标注重新微调后可明显改善。
2. **真实散焦中背景/局部微锐（`real_defocus`，7/13 检出）**：
   - 典型样本：`commons_blur_wildlife_59365765.jpg`、`commons_blur_wildlife_69596374.jpg`。部分真实失焦野生动物照片前景草叶或镜头边缘处于焦平面内，若 Vision 显著性框覆盖了焦平面局部，容易给出偏高分数。
3. **极轻度合成散焦（`defocus_light`，8 条 FP）与少数主体遮罩边界（`subject_soft_bg_sharp`，6 条 FP）**：
   - 超高锐度的精选飞鸟/飞机原图施加极轻散焦后，局部拉普拉斯能量仍高于普通清晰图；少数复杂背景下的 `subject_soft_bg_sharp` 因 Vision 显著性图未能完全分离前景轮廓导致漏判。
4. **低反差/极小目标清晰原图误杀（8 条 FN，实际仅 4 张原图）**：
   - `commons_sharp_bird_110212481`、`bird_44037431`、`bird_4608035`、`aircraft_2110142`（每张原图与其 rank-1 合成清晰帧各计 1 次）。多为雾天/低对比度或极小远摄目标，绝对二阶导数偏低，但在连拍组内 `rankingScore` 仍能正确排在同组第一（测试集连拍 Top-1 仍达 `98.2%`）。
5. **已知局限**：
   - 数据集中真实模糊样本绝对数量仍偏少（`commons_blur` 93 张 + CUHK `soft` 28 张 = 121 张，测试集仅 24 张），且真实多帧连拍组仅 1 组（3 帧），因此连拍排序指标主要反映合成退化序列上的能力。
   - 不同相机机身、镜头锐度、机内锐化与 RAW 解码引擎会带来系统性分布偏移，通用预训练权重只能作为良好起点，**最可靠的最终标定仍是用摄影师本人拍摄并打标的照片微调**。

---

## 6. 复现评测命令

> 注意：因 macOS 终端沙盒会拦截 Apple Vision ANE / IOSurface 服务，复现完整 Vision+Metal 评测请在普通终端（非沙盒环境）执行。

```bash
# 1. 编译 Release 版评测工具
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift build -c release --disable-sandbox --scratch-path .build/trainer --product focuscull-bench

# 2. 一键复现三阶段同测试集对比（baseline vs tuned vs classifier）并导出误判清单
.build/trainer/release/focuscull-bench compare \
  --manifest datasets/manifest.json \
  --split test \
  --errors /tmp/focuscull_errors_test.csv \
  --concurrency 6

# 3. 导出全量 2,742 张特征 CSV 并重新训练（含 CreateML 对照）
.build/trainer/release/focuscull-bench eval \
  --manifest datasets/manifest.json \
  --mode tuned \
  --split all \
  --csv /tmp/focuscull_features.csv

.build/trainer/release/focuscull-bench train \
  --manifest datasets/manifest.json \
  --csv /tmp/focuscull_features.csv \
  --compare-createml \
  --write-swift Sources/FocusCullCore/FocusClassifierModel.swift

# 4. 运行核心单元测试（全部 37 项）
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --disable-sandbox --scratch-path .build/trainer
```

---

## 7. 如何用用户自己标注的照片重新训练

摄影师在 FocusCull 中打开自己的照片文件夹，用键盘快速按 **`P`（留用 = 合焦正样本）** 和 **`X`（剔除 = 失焦负样本）** 标注 **100–200 张**（最少 20 张）代表性照片后，FocusCull 会自动将标记持久化到 `~/Library/Application Support/FocusCull/marks/<文件夹哈希>.json`。执行以下命令即可基于自己的机身、镜头与选片标准重新训练并更新嵌入式分类器：

```bash
# 1. 查看最新保存的文件夹标记文件
ls -lt ~/Library/Application\ Support/FocusCull/marks/

# 2. 使用自己的照片目录与对应 marks.json 重新训练（自动留出测试集验证并写入 Swift 模型源码）
.build/trainer/release/focuscull-bench train-user \
  --folder "/path/to/your/photos" \
  --marks "$HOME/Library/Application Support/FocusCull/marks/<你的哈希>.json" \
  --write-swift Sources/FocusCullCore/FocusClassifierModel.swift

# 3. 重新打包应用，新权重即刻生效
./scripts/build_app.sh
```
