#!/usr/bin/env python3
"""
下载 CUHK Blur Detection Dataset（CVPR 2014，公开学术直链，无需登录）。
若链接失败则记录状态并正常退出，不阻塞主流程。
"""

import json
import os
import urllib.error
import urllib.request
import zipfile

USER_AGENT = "FocusCullDatasetBot/1.0 (local research; contact: lee)"
REPO_ROOT = "/Users/lee/.gemini/antigravity/scratch/FocusCull"
RAW_DIR = os.path.join(REPO_ROOT, "datasets", "academic", "cuhk_raw")
META_DIR = os.path.join(REPO_ROOT, "datasets", "metadata")

URLS = {
    "BlurDatasetImage.zip": "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/data/BlurDatasetImage.zip",
    "BlurDatasetGT.zip": "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/data/BlurDatasetGT.zip",
}


def download_file(url: str, dst: str) -> tuple:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:
            total = 0
            with open(dst, "wb") as f:
                while True:
                    chunk = resp.read(256 * 1024)
                    if not chunk:
                        break
                    f.write(chunk)
                    total += len(chunk)
            return resp.status, total, None
    except urllib.error.HTTPError as e:
        return e.code, 0, str(e)
    except Exception as e:
        return -1, 0, str(e)


def main():
    os.makedirs(RAW_DIR, exist_ok=True)
    os.makedirs(META_DIR, exist_ok=True)
    status_report = {}

    for fname, url in URLS.items():
        zip_path = os.path.join(RAW_DIR, fname)
        if os.path.exists(zip_path) and os.path.getsize(zip_path) > 1_000_000:
            print(f"[CUHK] Already downloaded {fname} ({os.path.getsize(zip_path)} bytes)")
            status_report[fname] = {"status": 200, "bytes": os.path.getsize(zip_path), "cached": True}
        else:
            print(f"[CUHK] Downloading {url} ...", flush=True)
            st, nbytes, err = download_file(url, zip_path)
            status_report[fname] = {"status": st, "bytes": nbytes, "error": err}
            print(f"[CUHK] {fname}: status={st}, bytes={nbytes}, err={err}", flush=True)
            if st != 200 or nbytes < 100_000:
                if os.path.exists(zip_path):
                    os.remove(zip_path)
                continue

        extract_dir = os.path.join(RAW_DIR, os.path.splitext(fname)[0])
        if not os.path.exists(extract_dir):
            print(f"[CUHK] Extracting {fname} -> {extract_dir} ...", flush=True)
            with zipfile.ZipFile(zip_path, "r") as zf:
                zf.extractall(extract_dir)

    report_path = os.path.join(META_DIR, "cuhk_download_status.json")
    with open(report_path, "w", encoding="utf-8") as f:
        json.dump(status_report, f, ensure_ascii=False, indent=2)
    print("Saved CUHK download status ->", report_path)


if __name__ == "__main__":
    main()
