#!/usr/bin/env python3
"""
根据 datasets/manifest.json 与各类元数据报告，自动生成中文 datasets/README.md。
"""

import json
import os

REPO_ROOT = "/Users/lee/.gemini/antigravity/scratch/FocusCull"
DATASETS_DIR = os.path.join(REPO_ROOT, "datasets")
META_DIR = os.path.join(DATASETS_DIR, "metadata")


def main():
    manifest = json.load(open(os.path.join(DATASETS_DIR, "manifest.json"), encoding="utf-8"))
    counts = manifest["counts"]
    by_src = counts.get("by_source", {})
    by_sc = counts.get("by_source_and_category", {})
    by_blur = counts.get("by_blur_type", {})

    qc_path = os.path.join(META_DIR, "qc_results.json")
    qc_list = json.load(open(qc_path, encoding="utf-8")) if os.path.exists(qc_path) else []
    qc_rej = [r for r in qc_list if not r.get("passed", True)]

    cuhk_meta = json.load(open(os.path.join(META_DIR, "academic_meta.json"), encoding="utf-8")) if os.path.exists(os.path.join(META_DIR, "academic_meta.json")) else []
    cuhk_soft = sum(1 for x in cuhk_meta if x["label"] == "soft")
    cuhk_sharp = sum(1 for x in cuhk_meta if x["label"] == "sharp")

    commons_state = json.load(open(os.path.join(META_DIR, "commons_state.json"), encoding="utf-8")) if os.path.exists(os.path.join(META_DIR, "commons_state.json")) else {}
    real_bursts = commons_state.get("real_bursts", [])

    synth_meta = json.load(open(os.path.join(META_DIR, "synthetics_meta.json"), encoding="utf-8")) if os.path.exists(os.path.join(META_DIR, "synthetics_meta.json")) else []
    fg_mask_cnt = sum(1 for x in synth_meta if x.get("blur_type") == "subject_soft_bg_sharp" and x.get("mask_method") == "vision_fg_mask")
    fg_total = sum(1 for x in synth_meta if x.get("blur_type") == "subject_soft_bg_sharp")

    lines = [
        "# FocusCull 合焦识别评测数据集（datasets/）",
        "",
        f"生成时间：`{manifest['generated_at']}`  |  Schema 版本：`{manifest['schema_version']}`  |  总样本数：**{counts['total_items']}**  |  独立原图 ID：**{counts['unique_source_image_ids']}**  |  总磁盘占用：**{counts['datasets_dir_mb']:.1f} MB**",
        "",
        "> 本目录已被 `.gitignore` 排除，不入 Git 仓库；所有构建脚本位于 `scripts/dataset/`，可完全复现。完整作者与自由协议清单见 [ATTRIBUTION.md](./ATTRIBUTION.md)。",
        "",
        "## 1. 数据集构成统计",
        "",
        "| 来源 (`source`) | `bird` | `wildlife` | `aircraft` | `other` | 合计 | 说明 |",
        "|---|---:|---:|---:|---:|---:|---|",
    ]

    desc_map = {
        "commons_sharp": "Wikimedia Commons Featured/Quality 清晰原图（`sharp`）",
        "commons_blur": "Wikimedia Commons 真实跑焦/运动模糊图（`soft`）",
        "academic": f"CUHK Blur Detection Dataset（`soft` 主体运动模糊 {cuhk_soft} + `sharp` 浅景深困难正样本 {cuhk_sharp}）",
        "synthetic": f"基于清晰原图合成的 8 帧连拍组（共 {counts['burst_groups']} 组，打乱顺序，EXIF 0.1s 间隔）",
    }

    for src in ["commons_sharp", "commons_blur", "academic", "synthetic"]:
        row = by_sc.get(src, {})
        b = row.get("bird", 0)
        w = row.get("wildlife", 0)
        a = row.get("aircraft", 0)
        o = row.get("other", 0)
        tot = by_src.get(src, 0)
        lines.append(f"| `{src}` | {b} | {w} | {a} | {o} | **{tot}** | {desc_map[src]} |")

    lines += [
        "",
        f"- **标签分布**：`sharp` = **{counts['by_label'].get('sharp', 0)}**，`soft` = **{counts['by_label'].get('soft', 0)}**",
        f"- **真实连拍组（Commons）**：{len(real_bursts)} 组（按同作者、连号文件名、EXIF 拍摄时间差 ≤ 1s 检索）",
        f"- **前景遮罩覆盖率（`subject_soft_bg_sharp`）**：**{fg_mask_cnt}/{fg_total}** 张采用 Apple Vision `VNGenerateForegroundInstanceMaskRequest` 像素级前景实例遮罩，其余自动回退至 `VNGenerateAttentionBasedSaliencyImageRequest` 羽化显著性遮罩。",
        "",
        "## 2. 模糊类型分布（`blur_type`）",
        "",
        "| `blur_type` | 样本数 | 标签 | 说明 |",
        "|---|---:|---|---|",
    ]

    bt_info = [
        ("none", "sharp", "清晰原图 / 合成连拍组第 1 名清晰基准帧 / CUHK 浅景深清晰主体"),
        ("defocus_light", "soft", "合成轻度散焦（`CIDiscBlur` r≈2.5–3.3px，组内 rank 2）"),
        ("high_iso_soft", "soft", "合成高 ISO 噪点 + 轻中度散焦（先散焦后叠加传感器噪点，组内 rank 3）"),
        ("camera_shake", "soft", "合成手抖（双小角度 `CIMotionBlur` 轨迹混合，组内 rank 4）"),
        ("subject_soft_bg_sharp", "soft", "**困难负样本**：仅主体模糊而背景保持清晰（Vision 前景实例遮罩，模拟跟焦失败/跑焦，组内 rank 5）"),
        ("defocus_medium", "soft", "合成中度散焦（`CIDiscBlur` r≈6.8–8.4px，组内 rank 6）"),
        ("motion_blur", "soft", "合成线性运动模糊（`CIMotionBlur` 随机角度 r≈11.5–16.5px，组内 rank 7）"),
        ("defocus_heavy", "soft", "合成重度散焦（`CIDiscBlur` r≈14.5–18.0px，组内 rank 8）"),
        ("real_defocus", "soft", "Wikimedia Commons 真实失焦/跑焦照片（如 `Category:Erroneous focus adjustment`）"),
        ("real_motion", "soft", "Wikimedia Commons 与 CUHK 真实运动模糊/主体动态模糊照片"),
        ("real_blur", "soft", "Wikimedia Commons 通用真实模糊照片"),
    ]
    for bt, lbl, desc in bt_info:
        if by_blur.get(bt, 0) > 0:
            lines.append(f"| `{bt}` | {by_blur[bt]} | `{lbl}` | {desc} |")

    lines += [
        "",
        "## 3. 质量把关与跳过/失败来源说明",
        "",
        f"- **批量视觉初筛（`qc_vision.swift` + 本机 `qwen4_vision` 多模态复核）**：共检查 {len(qc_list)} 张 Commons 原始下载图，Apple Vision 自动剔除 **{len(qc_rej)}** 张不合格样本（非摄影插画/雕像、类别不符、清晰原图实测偏糊、以及 `Category:Motion blur` 中的追焦摇拍清晰伪负样本）；本机 Qwen4 多模态抽检另剔除 **{counts.get('qwen4_rejected_count', 0)}** 张（远景剪影、宠物仓鼠失焦、4 张主体清晰的 `commons_blur` 伪负样本），并修正 4 张 `commons_blur` 主体类别、合并 3 张同场景连拍家猫的 `source_image_id`（`commons_blur_cats_scene_01`）防切分泄漏，且将 `academic` 类别统一归入 `other`。",
        "- **CUHK Blur Detection Dataset（CVPR 2014）**：直链下载成功（124.6 MB）。因 CUHK 原数据集为局部模糊分割任务且部分 GT 掩码存在极性反转，经 `process_cuhk.swift` 结合 Vision 前景遮罩对齐与人工复核后，剔除 10 张极性反转误标样本，保留 28 张真实主体运动模糊（背景清晰）`soft` 样本与 80 张真实浅景深（主体清晰背景虚化）`sharp` 困难正样本。",
        "- **CERTH Image Blur Dataset**：直链（`https://mklab.iti.gr/files/imageblur/CERTH_ImageBlurDataset.zip`）经探测可用（HTTP 200），但单压缩包高达 **4.02 GB**，超出本评测集 1–2 GB 总量约束，故跳过未下载。",
        "- **Kaggle Blur Dataset**：需要账号登录/API Token，按约定不绕过登录验证，已跳过。",
        "",
        "## 4. `manifest.json` 字段与防泄漏说明",
        "",
        "- `path`：相对于仓库根目录的图片路径（同步导出 `datasets/manifest.csv`）。",
        "- **`source_image_id`**：同一张清晰原图及其衍生的全部 8 帧合成图共享同一个 `source_image_id`。划分训练/验证/测试集时**必须按 `source_image_id` 分组切分**，严禁随机按帧切分导致数据泄漏。",
        "- `burst_id` / `burst_rank`（1=最清晰..8=最模糊）：用于评测连拍组 top-1 最佳帧命中率与组内 Spearman 排序相关性；每组 8 帧文件名按打乱后的时间顺序编号（不泄漏清晰度排名），EXIF `DateTimeOriginal` + `SubsecTimeOriginal` 写入 0.1s 间隔，组间间隔 60s。",
        "",
        "## 5. 复现命令",
        "",
        "```bash",
        "# 1. 拉取 Wikimedia Commons 图像（遵守 User-Agent 与 >=1.05s 间隔）",
        "python3 scripts/dataset/fetch_commons.py --bird 142 --wildlife 96 --aircraft 96 --blur 115 --search-bursts",
        "# 2. 拉取并筛选 CUHK 学术模糊数据集",
        "python3 scripts/dataset/fetch_academic_cuhk.py",
        "swift scripts/dataset/process_cuhk.swift",
        "# 3. Apple Vision 批量质量初筛",
        "python3 scripts/dataset/prepare_pipeline.py qc_inputs",
        "swift scripts/dataset/qc_vision.swift datasets/metadata/qc_candidates.json datasets/metadata/qc_results.json",
        "# 4. 合成 8 帧连拍组（含 Vision 前景实例遮罩）",
        "python3 scripts/dataset/prepare_pipeline.py synth_inputs",
        "swift scripts/dataset/generate_synthetics.swift datasets/metadata/sharp_for_synth.json datasets/metadata/synthetics_meta.json",
        "# 5. 生成最终 manifest.json / manifest.csv / ATTRIBUTION.md / README.md",
        "python3 scripts/dataset/build_manifest.py",
        "python3 scripts/dataset/generate_readme.py",
        "```",
        "",
    ]

    out_path = os.path.join(DATASETS_DIR, "README.md")
    with open(out_path, "w", encoding="utf-8") as f:
        f.write("\n".join(lines))
    print(f"Wrote {out_path}")


if __name__ == "__main__":
    main()
