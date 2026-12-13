#!/usr/bin/env python3
"""
探测 Wikimedia Commons 候选分类、缩略图下载行为及公开学术模糊数据集链接状态。
严格遵守 User-Agent 声明与 >= 1.0s 请求间隔。
"""

import json
import os
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request

USER_AGENT = "FocusCullDatasetBot/1.0 (local research; contact: lee)"
API_URL = "https://commons.wikimedia.org/w/api.php"
OUT_DIR = "/Users/lee/.gemini/antigravity/scratch/FocusCull/datasets/metadata"

LAST_REQ_TIME = 0.0


def polite_get(url: str, timeout: int = 15, method: str = "GET", max_retries: int = 3):
    global LAST_REQ_TIME
    for attempt in range(max_retries):
        elapsed = time.time() - LAST_REQ_TIME
        if elapsed < 1.05:
            time.sleep(1.05 - elapsed)
        LAST_REQ_TIME = time.time()
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT}, method=method)
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                headers = dict(resp.headers.items())
                data = resp.read() if method == "GET" else b""
                return resp.status, headers, data
        except urllib.error.HTTPError as e:
            if e.code in (429, 500, 502, 503, 504) and attempt + 1 < max_retries:
                time.sleep(2.5 * (attempt + 1))
                continue
            return e.code, dict(e.headers.items()) if e.headers else {}, b""
        except Exception as e:
            if attempt + 1 < max_retries:
                time.sleep(2.0 * (attempt + 1))
                continue
            return -1, {"error": str(e)}, b""
    return -1, {}, b""


def commons_api(params: dict) -> dict:
    q = dict(params)
    q["format"] = "json"
    url = f"{API_URL}?{urllib.parse.urlencode(q)}"
    status, headers, data = polite_get(url)
    if status != 200 or not data:
        return {"_http_status": status, "_headers": headers}
    return json.loads(data.decode("utf-8"))


def search_categories(query: str, limit: int = 15):
    res = commons_api({
        "action": "query",
        "list": "search",
        "srnamespace": "14",  # Category
        "srsearch": query,
        "srlimit": str(limit),
    })
    titles = [item["title"] for item in res.get("query", {}).get("search", [])]
    if not titles:
        return []
    info = commons_api({
        "action": "query",
        "titles": "|".join(titles[:50]),
        "prop": "categoryinfo",
    })
    out = []
    for page in info.get("query", {}).get("pages", {}).values():
        ci = page.get("categoryinfo", {})
        out.append({
            "title": page.get("title"),
            "files": ci.get("files", 0),
            "subcats": ci.get("subcats", 0),
        })
    out.sort(key=lambda x: (x["files"], x["subcats"]), reverse=True)
    return out


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    report = {"commons_categories": {}, "thumb_test": {}, "academic_links": {}}

    queries = {
        "bird_featured": "Featured pictures of birds",
        "bird_quality": "Quality images of birds in flight",
        "wildlife_featured": "Featured pictures of mammals",
        "wildlife_quality": "Quality images of mammals",
        "aircraft_featured": "Featured pictures of aircraft",
        "aircraft_quality": "Quality images of aircraft in flight",
        "blur_focus": "Out of focus photographs",
        "blur_motion": "Motion blur",
        "blur_general": "Blurry photographs",
        "sequences": "Photo sequences birds",
    }

    for key, q in queries.items():
        cats = search_categories(q, limit=12)
        report["commons_categories"][key] = cats
        print(f"[{key}] top categories:")
        for c in cats[:5]:
            print(f"  - {c['title']} (files={c['files']}, subcats={c['subcats']})")

    # Test thumburl width=2000 vs 1920 on 1 sample file
    sample = commons_api({
        "action": "query",
        "generator": "categorymembers",
        "gcmtitle": "Category:Featured pictures of birds",
        "gcmtype": "file",
        "gcmlimit": "2",
        "prop": "imageinfo",
        "iiprop": "url|size|mime|extmetadata|metadata",
        "iiurlwidth": "2000",
    })
    pages = list(sample.get("query", {}).get("pages", {}).values())
    if pages:
        ii = pages[0].get("imageinfo", [{}])[0]
        thumb_url = ii.get("thumburl", "")
        st2000, h2000, d2000 = polite_get(thumb_url, timeout=20)
        report["thumb_test"]["width_2000"] = {
            "title": pages[0].get("title"),
            "thumburl": thumb_url,
            "status": st2000,
            "bytes": len(d2000),
            "thumbwidth": ii.get("thumbwidth"),
            "thumbheight": ii.get("thumbheight"),
        }
        print("Thumb 2000 test:", report["thumb_test"]["width_2000"])
        if st2000 != 200:
            sample1920 = commons_api({
                "action": "query",
                "titles": pages[0].get("title"),
                "prop": "imageinfo",
                "iiprop": "url|size",
                "iiurlwidth": "1920",
            })
            p1920 = list(sample1920.get("query", {}).get("pages", {}).values())[0]
            t1920 = p1920.get("imageinfo", [{}])[0].get("thumburl", "")
            st1920, _, d1920 = polite_get(t1920, timeout=20)
            report["thumb_test"]["width_1920"] = {
                "thumburl": t1920,
                "status": st1920,
                "bytes": len(d1920),
            }
            print("Thumb 1920 test:", report["thumb_test"]["width_1920"])

    # Check academic dataset links (HEAD first, fallback Range 0-63 if HEAD unsupported)
    academic_candidates = {
        "cuhk_images": "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/data/BlurDatasetImage.zip",
        "cuhk_gt": "http://www.cse.cuhk.edu.hk/~leojia/projects/dblurdetect/data/BlurDatasetGT.zip",
        "certh_http": "http://mklab.iti.gr/files/imageblur/CERTH_ImageBlurDataset.zip",
        "certh_https": "https://mklab.iti.gr/files/imageblur/CERTH_ImageBlurDataset.zip",
    }
    for name, url in academic_candidates.items():
        st, hdrs, _ = polite_get(url, timeout=12, method="HEAD")
        info = {
            "url": url,
            "status": st,
            "content_length": hdrs.get("Content-Length") or hdrs.get("content-length"),
            "content_type": hdrs.get("Content-Type") or hdrs.get("content-type"),
            "error": hdrs.get("error"),
        }
        report["academic_links"][name] = info
        print(f"Academic [{name}]:", info)

    out_path = os.path.join(OUT_DIR, "discovery_report.json")
    with open(out_path, "w", encoding="utf-8") as f:
        json.dump(report, f, ensure_ascii=False, indent=2)
    print("Saved discovery report to", out_path)


if __name__ == "__main__":
    main()
