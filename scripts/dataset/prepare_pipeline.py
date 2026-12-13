#!/usr/bin/env python3
"""
辅助脚本：
- mode=qc_inputs: 从 commons_state.json 导出 qc_vision.swift 所需的候选列表
- mode=synth_inputs: 根据 qc_results.json 导出通过质检的 commons_sharp 列表供 generate_synthetics.swift 使用
"""

import argparse
import json
import os

REPO_ROOT = "/Users/lee/.gemini/antigravity/scratch/FocusCull"
META_DIR = os.path.join(REPO_ROOT, "datasets", "metadata")

# Qwen4 多模态视觉抽检剔除的 pageid 列表（#50）
QWEN4_REJECT_PAGEIDS = {
    "18420219",   # commons_sharp_bird_18420219 远景剪影
    "194083183",  # commons_sharp_wildlife_194083183 宠物仓鼠且失焦
    "33738897",   # commons_blur 主体清晰伪负样本
    "60345683",   # commons_blur 主体清晰伪负样本
    "6611071",    # commons_blur 主体清晰伪负样本
    "90835229",   # commons_blur 主体清晰伪负样本
}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("mode", choices=["qc_inputs", "synth_inputs"])
    args = parser.parse_args()

    state_path = os.path.join(META_DIR, "commons_state.json")
    with open(state_path, "r", encoding="utf-8") as f:
        state = json.load(f)

    if args.mode == "qc_inputs":
        out = []
        for rec in state.get("downloaded", {}).values():
            abs_p = os.path.join(REPO_ROOT, rec["path"])
            if not os.path.exists(abs_p):
                continue
            out.append({
                "id": rec["id"],
                "path": rec["path"],
                "expectedCategory": rec["category"],
                "expectedLabel": rec["label"],
                "source": rec["source"],
                "title": rec.get("title", ""),
                "seedCategory": rec.get("seed_category", ""),
            })
        out.sort(key=lambda x: x["id"])
        out_path = os.path.join(META_DIR, "qc_candidates.json")
        with open(out_path, "w", encoding="utf-8") as f:
            json.dump(out, f, ensure_ascii=False, indent=2)
        print(f"Exported {len(out)} QC candidates -> {out_path}")

    elif args.mode == "synth_inputs":
        qc_path = os.path.join(META_DIR, "qc_results.json")
        qc_by_id = {}
        if os.path.exists(qc_path):
            with open(qc_path, "r", encoding="utf-8") as f:
                for r in json.load(f):
                    qc_by_id[r["id"]] = r

        out = []
        for rec in state.get("downloaded", {}).values():
            if rec["source"] != "commons_sharp":
                continue
            if str(rec.get("pageid", "")) in QWEN4_REJECT_PAGEIDS:
                continue
            # 真实连拍组单帧不作为合成母图，避免混合
            if rec.get("burst_id"):
                continue
            abs_p = os.path.join(REPO_ROOT, rec["path"])
            if not os.path.exists(abs_p):
                continue
            qc = qc_by_id.get(rec["id"])
            if qc is not None and not qc.get("passed", True):
                continue
            out.append({
                "id": rec["id"],
                "path": rec["path"],
                "category": rec["category"],
                "license": rec.get("license", ""),
                "license_url": rec.get("license_url"),
                "author": rec.get("author", ""),
                "source_url": rec.get("source_url", ""),
            })
        out.sort(key=lambda x: x["id"])
        out_path = os.path.join(META_DIR, "sharp_for_synth.json")
        with open(out_path, "w", encoding="utf-8") as f:
            json.dump(out, f, ensure_ascii=False, indent=2)
        print(f"Exported {len(out)} passed sharp originals -> {out_path}")


if __name__ == "__main__":
    main()
