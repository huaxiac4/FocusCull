#!/usr/bin/env python3
"""
汇总 Commons 下载元数据、Vision QC 结果、学术模糊数据集与合成连拍组元数据，
产出：
- datasets/manifest.json
- datasets/manifest.csv
- datasets/README.md
- datasets/ATTRIBUTION.md
"""

import argparse
import csv
import json
import os
from collections import Counter, defaultdict
from datetime import datetime, timezone

REPO_ROOT = "/Users/lee/.gemini/antigravity/scratch/FocusCull"
DATASETS_DIR = os.path.join(REPO_ROOT, "datasets")
META_DIR = os.path.join(DATASETS_DIR, "metadata")

# Qwen4 多模态视觉质检清洗规则（#50）
QWEN4_REJECT_PAGEIDS = {
    "18420219": "qwen4_vision:distant_silhouette",
    "194083183": "qwen4_vision:pet_hamster_soft",
    "33738897": "qwen4_vision:blur_false_negative_sharp_subject",
    "60345683": "qwen4_vision:blur_false_negative_sharp_subject",
    "6611071": "qwen4_vision:blur_false_negative_sharp_subject",
    "90835229": "qwen4_vision:blur_false_negative_sharp_subject",
}

QWEN4_CATEGORY_OVERRIDES = {
    "12873715": "wildlife",  # 绿蛇（非 bird）
    "142994918": "bird",     # 斑鸠
    "51606394": "other",     # 植物
    "59313787": "other",     # 植物
}

QWEN4_SOURCE_GROUP_OVERRIDES = {
    "115200406": "commons_blur_cats_scene_01",
    "115200409": "commons_blur_cats_scene_01",
    "115228008": "commons_blur_cats_scene_01",
}


def load_json(path: str, default):
    if not os.path.exists(path):
        return default
    with open(path, "r", encoding="utf-8") as f:
        return json.load(f)


def dir_size_bytes(path: str) -> int:
    total = 0
    for root, _, files in os.walk(path):
        for fn in files:
            fp = os.path.join(root, fn)
            if os.path.isfile(fp):
                total += os.path.getsize(fp)
    return total


def build_manifest(is_partial: bool = False):
    commons_state = load_json(os.path.join(META_DIR, "commons_state.json"), {"downloaded": {}})
    qc_list = load_json(os.path.join(META_DIR, "qc_results.json"), [])
    synth_list = load_json(os.path.join(META_DIR, "synthetics_meta.json"), [])
    academic_list = load_json(os.path.join(META_DIR, "academic_meta.json"), [])

    qc_by_id = {r["id"]: r for r in qc_list}
    items = []
    qc_rejected = []
    attribution_rows = []
    seen_attr_urls = set()

    # 1. Commons 真实样本（commons_sharp + commons_blur）
    qwen4_rejected_count = 0
    for rec in commons_state.get("downloaded", {}).values():
        item_id = rec["id"]
        pid = str(rec.get("pageid", ""))
        abs_path = os.path.join(REPO_ROOT, rec["path"])
        if not os.path.exists(abs_path):
            continue
        if pid in QWEN4_REJECT_PAGEIDS:
            qwen4_rejected_count += 1
            qc_rejected.append({
                "id": item_id,
                "source": rec["source"],
                "category": rec["category"],
                "reason": QWEN4_REJECT_PAGEIDS[pid],
            })
            continue
        qc = qc_by_id.get(item_id)
        if qc is not None and not qc.get("passed", True):
            qc_rejected.append({
                "id": item_id,
                "source": rec["source"],
                "category": rec["category"],
                "reason": qc.get("rejectReason", "unknown"),
            })
            continue

        width = qc["width"] if qc and qc.get("width") else rec.get("thumb_width") or rec.get("orig_width") or 0
        height = qc["height"] if qc and qc.get("height") else rec.get("thumb_height") or rec.get("orig_height") or 0
        fbytes = os.path.getsize(abs_path)
        final_cat = QWEN4_CATEGORY_OVERRIDES.get(pid, rec["category"])
        final_src_img_id = QWEN4_SOURCE_GROUP_OVERRIDES.get(pid, rec.get("source_image_id", item_id))

        entry = {
            "id": item_id,
            "path": rec["path"],
            "category": final_cat,
            "source": rec["source"],
            "label": rec["label"],
            "blur_type": rec.get("blur_type", "none"),
            "blur_strength": 0.0 if rec["label"] == "sharp" else None,
            "burst_id": rec.get("burst_id"),
            "burst_rank": None,
            "burst_size": None,
            "source_image_id": final_src_img_id,
            "width": width,
            "height": height,
            "file_bytes": fbytes,
            "exif_datetime": rec.get("exif_datetime") or None,
            "mask_method": None,
            "qc_passed": True,
            "license": rec.get("license", ""),
            "license_url": rec.get("license_url"),
            "author": rec.get("author", ""),
            "source_url": rec.get("source_url", ""),
            "commons_categories": rec.get("commons_categories", []),
        }
        items.append(entry)

        surl = rec.get("source_url", "")
        if surl and surl not in seen_attr_urls:
            seen_attr_urls.add(surl)
            attribution_rows.append({
                "id": item_id,
                "source": rec["source"],
                "category": rec["category"],
                "title": rec.get("title", ""),
                "author": rec.get("author", ""),
                "license": rec.get("license", ""),
                "license_url": rec.get("license_url", ""),
                "source_url": surl,
            })

    # 2. 学术真实模糊/清晰数据集（CUHK）
    for ac in academic_list:
        abs_path = os.path.join(REPO_ROOT, ac["path"])
        if not os.path.exists(abs_path):
            continue
        items.append({
            "id": ac["id"],
            "path": ac["path"],
            "category": "other",  # 按 Qwen4 复核意见（#50），学术集统一归入 other 避免污染鸟/动物/飞机分层评估
            "source": "academic",
            "label": ac["label"],
            "blur_type": ac.get("blur_type", "real_blur"),
            "blur_strength": ac.get("blur_strength"),
            "burst_id": None,
            "burst_rank": None,
            "burst_size": None,
            "source_image_id": ac.get("source_image_id", ac["id"]),
            "width": ac.get("width", 0),
            "height": ac.get("height", 0),
            "file_bytes": os.path.getsize(abs_path),
            "exif_datetime": None,
            "mask_method": ac.get("mask_method"),
            "qc_passed": True,
            "license": ac.get("license", "Academic research (CUHK Blur Detection Dataset, CVPR 2014)"),
            "license_url": ac.get("license_url", "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/"),
            "author": ac.get("author", "Jianping Shi, Li Xu, Jiaya Jia (CUHK)"),
            "source_url": ac.get("source_url", "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/"),
            "commons_categories": [],
        })

    # 3. 合成 8 帧连拍组（仅保留通过 QC 的原图对应的合成帧）
    valid_sharp_ids = {it["source_image_id"] for it in items if it["source"] == "commons_sharp"}
    for sf in synth_list:
        if sf["source_image_id"] not in valid_sharp_ids:
            continue
        abs_path = os.path.join(REPO_ROOT, sf["path"])
        if not os.path.exists(abs_path):
            continue
        items.append({
            "id": sf["id"],
            "path": sf["path"],
            "category": sf["category"],
            "source": "synthetic",
            "label": sf["label"],
            "blur_type": sf["blur_type"],
            "blur_strength": sf["blur_strength"],
            "burst_id": sf["burst_id"],
            "burst_rank": sf["burst_rank"],
            "burst_size": sf["burst_size"],
            "source_image_id": sf["source_image_id"],
            "width": sf["width"],
            "height": sf["height"],
            "file_bytes": os.path.getsize(abs_path),
            "exif_datetime": sf.get("exif_datetime"),
            "mask_method": sf.get("mask_method"),
            "qc_passed": True,
            "license": sf.get("license", ""),
            "license_url": sf.get("license_url"),
            "author": sf.get("author", ""),
            "source_url": sf.get("source_url", ""),
            "commons_categories": [],
        })

    items.sort(key=lambda x: (x["source"], x["category"], x["id"]))

    # 汇总统计
    by_source = Counter(it["source"] for it in items)
    by_category = Counter(it["category"] for it in items)
    by_label = Counter(it["label"] for it in items)
    by_source_cat = defaultdict(Counter)
    by_blur_type = Counter(it["blur_type"] for it in items)
    unique_source_ids = len({it["source_image_id"] for it in items})
    burst_ids = {it["burst_id"] for it in items if it["burst_id"]}
    for it in items:
        by_source_cat[it["source"]][it["category"]] += 1

    total_bytes = sum(it["file_bytes"] for it in items)
    disk_bytes = dir_size_bytes(DATASETS_DIR)

    manifest = {
        "schema_version": "1.0",
        "generated_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "is_partial": is_partial,
        "root_dir": "datasets",
        "counts": {
            "total_items": len(items),
            "unique_source_image_ids": unique_source_ids,
            "burst_groups": len(burst_ids),
            "by_source": dict(by_source),
            "by_category": dict(by_category),
            "by_label": dict(by_label),
            "by_source_and_category": {k: dict(v) for k, v in by_source_cat.items()},
            "by_blur_type": dict(by_blur_type),
            "qc_rejected_count": len(qc_rejected),
            "qwen4_rejected_count": qwen4_rejected_count,
            "manifest_files_mb": round(total_bytes / (1024 * 1024), 2),
            "datasets_dir_mb": round(disk_bytes / (1024 * 1024), 2),
        },
        "items": items,
    }

    manifest_path = os.path.join(DATASETS_DIR, "manifest.json")
    with open(manifest_path, "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)

    # 同步导出 manifest.csv
    csv_path = os.path.join(DATASETS_DIR, "manifest.csv")
    csv_fields = [
        "id", "path", "category", "source", "label", "blur_type", "blur_strength",
        "burst_id", "burst_rank", "burst_size", "source_image_id",
        "width", "height", "file_bytes", "exif_datetime", "mask_method",
        "license", "author", "source_url"
    ]
    with open(csv_path, "w", encoding="utf-8", newline="") as f:
        writer = csv.DictWriter(f, fieldnames=csv_fields)
        writer.writeheader()
        for it in items:
            writer.writerow({k: it.get(k, "") for k in csv_fields})

    # 写 datasets/ATTRIBUTION.md
    attr_path = os.path.join(DATASETS_DIR, "ATTRIBUTION.md")
    with open(attr_path, "w", encoding="utf-8") as f:
        f.write("# FocusCull 评测集署名与许可证清单\n\n")
        f.write("本评测集所有网络来源图像均采用自由许可证（CC BY / CC BY-SA / CC0 / Public domain）或公开学术研究数据集，仅用于本地算法评测与模型训练，不随代码仓库分发。\n\n")
        if academic_list:
            f.write("## 学术数据集\n\n")
            f.write("- **CUHK Blur Detection Dataset** — Jianping Shi, Li Xu, Jiaya Jia (CVPR 2014, *Discriminative Blur Detection Features*), http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/\n\n")
        f.write(f"## Wikimedia Commons 图像清单（共 {len(attribution_rows)} 张原图）\n\n")
        f.write("| ID | 来源 | 类别 | 作者 | 许可证 | 原页链接 |\n")
        f.write("|---|---|---|---|---|---|\n")
        for row in sorted(attribution_rows, key=lambda r: (r["source"], r["category"], r["id"])):
            author_clean = (row["author"] or "Unknown").replace("|", "/").replace("\n", " ")
            lic = row["license"]
            if row["license_url"]:
                lic = f"[{lic}]({row['license_url']})"
            f.write(f"| `{row['id']}` | {row['source']} | {row['category']} | {author_clean} | {lic} | [Commons]({row['source_url']}) |\n")

    print(f"Wrote {manifest_path} ({len(items)} items, {manifest['counts']['manifest_files_mb']} MB, is_partial={is_partial})")
    print("Summary counts:", json.dumps(manifest["counts"], ensure_ascii=False, indent=2))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--partial", action="store_true")
    args = parser.parse_args()
    build_manifest(is_partial=args.partial)


if __name__ == "__main__":
    main()
