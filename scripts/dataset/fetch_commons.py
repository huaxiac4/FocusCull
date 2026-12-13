#!/usr/bin/env python3
"""
从 Wikimedia Commons 检索并下载 FocusCull 评测集图像：
1. 清晰原图（commons_sharp）：鸟类（飞鸟/猛禽/水鸟等）、野生动物/哺乳动物、航空器（飞行中/航展/直升机/军机/民航），
   优先 Featured pictures / Quality images / Valued images 分类。
2. 真实模糊负样本（commons_blur）：Erroneous focus adjustment、Out of focus、Blur from camera motion、Motion blur 等，
   自动排除 Panning / Quality images / Featured pictures 等“主体清晰背景摇拍”伪负样本。
3. 真实连拍组探索（commons_burst）：在飞鸟起飞/飞行序列分类中按“同作者 + 连号文件名 + EXIF 时间差 <= 1s”发现真实连拍序列。

严格遵守：
- User-Agent: FocusCullDatasetBot/1.0 (local research; contact: lee)
- 每次 HTTP 请求间隔 >= 1.05s，遇到 429/5xx 自动指数退避重试
- 仅收录 CC BY / CC BY-SA / CC0 / Public domain 协议图片
"""

import argparse
import html
import json
import os
import random
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime

USER_AGENT = "FocusCullDatasetBot/1.0 (local research; contact: lee)"
API_URL = "https://commons.wikimedia.org/w/api.php"
REPO_ROOT = "/Users/lee/.gemini/antigravity/scratch/FocusCull"
DATASETS_DIR = os.path.join(REPO_ROOT, "datasets")
META_DIR = os.path.join(DATASETS_DIR, "metadata")

LAST_REQ_TS = 0.0
MIN_INTERVAL = 1.05

# 标题/分类黑名单（避免标本、骨骼、插画、地图、机舱内部、模型玩具混入）
EXCLUDE_KEYWORDS = [
    "bone", "skull", "skeleton", "fossil", "taxidermy", "stuffed", "holotype",
    "illustration", "drawing", "painting", "diagram", "map", "chart", "stamp",
    "logo", "coat of arms", "flag", "coin", "statue", "sculpture", "monument",
    "egg", "nest_of", "footprint", "tracks", "scat", "droppings", "carcass",
    "dead ", "roadkill", "skin ", "pelt", "microscopic", "histology", "x-ray",
    "cockpit", "cabin", "interior", "seat", "lavatory", "passenger", "meal",
    "luggage", "terminal", "ticket", "model_aircraft", "scale_model", "toy",
    "lego", "simulator", "screenshot", "flightgear", "x-plane"
]

# 模糊负样本需排除的分类关键词（防止追焦摇拍清晰杰作被当成失焦负样本）
BLUR_EXCLUDE_CAT_KEYWORDS = [
    "featured pictures", "quality images", "valued images", "panning",
    "long exposure", "light trails", "star trails", "waterfalls",
    "intentionally blurred", "censored", "pixelated", "bokeh"
]

SHARP_SEED_CATEGORIES = {
    "bird": [
        # 优先飞鸟、猛禽、水鸟的高质量分类
        ("Category:Featured pictures of birds", True),
        ("Category:Quality images of birds", True),
        ("Category:Featured pictures of Accipitriformes", False),
        ("Category:Featured pictures of Falconiformes", False),
        ("Category:Featured pictures of Strigiformes", False),
        ("Category:Featured pictures of Anseriformes", False),
        ("Category:Featured pictures of Charadriiformes", False),
        ("Category:Featured pictures of Pelecaniformes", False),
        ("Category:Featured pictures of Coraciiformes", False),
        ("Category:Featured pictures of Ciconiiformes", False),
        ("Category:Quality images of birds in flight", False),
        ("Category:Quality images of Accipitridae", False),
        ("Category:Quality images of Anatidae", False),
        ("Category:Quality images of Ardeidae", False),
        ("Category:Quality images of Laridae", False),
        ("Category:Quality images of Alcedinidae", False),
        ("Category:Featured pictures of birds in India", False),
        ("Category:Quality images of birds in India", False),
    ],
    "wildlife": [
        ("Category:Featured pictures of mammals", True),
        ("Category:Quality images of mammals", True),
        ("Category:Featured pictures of Carnivora", False),
        ("Category:Featured pictures of Artiodactyla", False),
        ("Category:Featured pictures of Perissodactyla", False),
        ("Category:Featured pictures of Proboscidea", False),
        ("Category:Featured pictures of Primates", False),
        ("Category:Featured pictures of Rodentia", False),
        ("Category:Featured pictures of Cetacea", False),
        ("Category:Featured pictures of reptiles", True),
        ("Category:Featured pictures of mammals by Charlesjsharp", False),
        ("Category:Quality images of mammals in Assam", False),
        ("Category:Valued images of mammals in Tanzania", False),
        ("Category:Valued images of mammals in India", False),
    ],
    "aircraft": [
        ("Category:Featured pictures of military airplanes", False),
        ("Category:Featured pictures of airplanes", True),
        ("Category:Featured pictures of helicopters", False),
        ("Category:Featured pictures of aircraft", True),
        ("Category:Featured pictures of military aircraft", True),
        ("Category:Quality images of aircraft", True),
        ("Category:Quality images of airplanes", False),
        ("Category:Quality images of helicopters", False),
        ("Category:Valued images of aircraft", False),
    ],
}

BLUR_SEED_CATEGORIES = [
    ("Category:Erroneous focus adjustment", "real_defocus", False),
    ("Category:Out of focus photographs", "real_defocus", True),
    ("Category:Blur from camera motion", "real_motion", True),
    ("Category:Aircraft with motion blur", "real_motion", True),
    ("Category:Birds with motion blur", "real_motion", False),
    ("Category:Animals with motion blur", "real_motion", False),
    ("Category:Automobiles with motion blur", "real_motion", False),
    ("Category:Motion blur in photography", "real_motion", False),
    ("Category:Blur", "real_blur", False),
    ("Category:Motion blur", "real_motion", False),
]

SEQUENCE_SEED_CATEGORIES = [
    "Category:Birds taking off",
    "Category:Birds landing",
    "Category:Sequence photographs of birds",
    "Category:Photo sequences",
    "Category:Image sequences",
    "Category:Chronophotography of birds",
    "Category:Aircraft taking off",
]


def polite_request(url: str, timeout: int = 25, max_retries: int = 4) -> tuple:
    global LAST_REQ_TS
    for attempt in range(max_retries):
        elapsed = time.time() - LAST_REQ_TS
        if elapsed < MIN_INTERVAL:
            time.sleep(MIN_INTERVAL - elapsed)
        LAST_REQ_TS = time.time()
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return resp.status, resp.read()
        except urllib.error.HTTPError as e:
            if e.code in (429, 500, 502, 503, 504) and attempt + 1 < max_retries:
                retry_after = e.headers.get("Retry-After") if e.headers else None
                wait_s = float(retry_after) if (retry_after and retry_after.isdigit()) else (3.0 * (attempt + 1))
                time.sleep(min(wait_s, 20.0))
                continue
            return e.code, b""
        except Exception:
            if attempt + 1 < max_retries:
                time.sleep(2.5 * (attempt + 1))
                continue
            return -1, b""
    return -1, b""


def api_get(params: dict) -> dict:
    q = dict(params)
    q["format"] = "json"
    url = f"{API_URL}?{urllib.parse.urlencode(q)}"
    status, body = polite_request(url)
    if status != 200 or not body:
        return {}
    try:
        return json.loads(body.decode("utf-8"))
    except Exception:
        return {}


def strip_html(raw: str) -> str:
    if not raw:
        return ""
    no_tags = re.sub(r"<[^>]+>", " ", raw)
    unescaped = html.unescape(no_tags)
    return re.sub(r"\s+", " ", unescaped).strip()


def normalize_license(extmeta: dict) -> tuple:
    """
    校验并规范化许可证。只接受 CC BY / CC BY-SA / CC0 / Public domain。
    返回 (normalized_license, license_url) 或 (None, None)。
    """
    nonfree = strip_html(extmeta.get("NonFree", {}).get("value", "")).lower()
    if nonfree in ("true", "1", "yes"):
        return None, None

    short = strip_html(extmeta.get("LicenseShortName", {}).get("value", ""))
    usage = strip_html(extmeta.get("UsageTerms", {}).get("value", ""))
    lic_url = strip_html(extmeta.get("LicenseUrl", {}).get("value", ""))
    combined = f"{short} | {usage}".lower()

    # 严格排除 NC / ND / 非自由版权
    forbidden = ["nc", "noncommercial", "non-commercial", "nd", "noderivs", "no derivatives", "fair use", "copyrighted free use"]
    for bad in forbidden:
        if bad in combined and "public domain" not in combined:
            return None, None

    if "cc0" in combined or "cc-zero" in combined or "creative commons zero" in combined:
        return "CC0 1.0", lic_url or "https://creativecommons.org/publicdomain/zero/1.0/"
    if "public domain" in combined or short.lower().startswith("pd"):
        return "Public domain", lic_url or "https://creativecommons.org/publicdomain/mark/1.0/"
    if "cc by-sa" in combined or "cc-by-sa" in combined:
        return short or "CC BY-SA", lic_url
    if "cc by" in combined or "cc-by" in combined:
        return short or "CC BY", lic_url

    return None, None


def extract_exif_datetime(ii: dict) -> str:
    ext = ii.get("extmetadata", {})
    dt_raw = strip_html(ext.get("DateTimeOriginal", {}).get("value", ""))
    # 尝试从 EXIF metadata 列表读取精确原始标签
    for m in ii.get("metadata", []) or []:
        if m.get("name") == "DateTimeOriginal" and isinstance(m.get("value"), str):
            return m["value"].strip()
    # 清理 extmetadata 里可能附带的 HTML 说明
    match = re.search(r"(\d{4}[-:]\d{2}[-:]\d{2}\s+\d{2}:\d{2}:\d{2})", dt_raw)
    if match:
        return match.group(1).replace("-", ":", 2)
    return ""


def get_subcategories(cat_title: str, max_subcats: int = 20) -> list:
    res = api_get({
        "action": "query",
        "list": "categorymembers",
        "cmtitle": cat_title,
        "cmtype": "subcat",
        "cmlimit": str(min(max_subcats, 50)),
    })
    out = []
    for cm in res.get("query", {}).get("categorymembers", []):
        t = cm.get("title", "")
        tl = t.lower()
        if any(bad in tl for bad in EXCLUDE_KEYWORDS):
            continue
        out.append(t)
    return out[:max_subcats]


def fetch_category_files(cat_title: str, max_pages: int = 3) -> list:
    """批量拉取分类下的文件及 imageinfo（每页 50 条，减少请求次数）。"""
    items = []
    gcmcontinue = None
    for _ in range(max_pages):
        params = {
            "action": "query",
            "generator": "categorymembers",
            "gcmtitle": cat_title,
            "gcmtype": "file",
            "gcmlimit": "50",
            "prop": "imageinfo",
            "iiprop": "url|size|mime|extmetadata|metadata",
            "iiurlwidth": "1920",
            "iiurlheight": "1920",
        }
        if gcmcontinue:
            params["gcmcontinue"] = gcmcontinue
        res = api_get(params)
        pages = res.get("query", {}).get("pages", {})
        for page in pages.values():
            ii_list = page.get("imageinfo") or []
            if not ii_list:
                continue
            items.append({
                "pageid": page.get("pageid"),
                "title": page.get("title", ""),
                "source_category": cat_title,
                "imageinfo": ii_list[0],
            })
        cont = res.get("continue", {})
        gcmcontinue = cont.get("gcmcontinue")
        if not gcmcontinue:
            break
    return items


def guess_blur_subject_category(title: str, cats_lower: str) -> str:
    txt = f"{title.lower()} | {cats_lower}"
    if any(k in txt for k in ["bird", "eagle", "gull", "duck", "swan", "pigeon", "owl", "sparrow", "heron", "hawk", "avian"]):
        return "bird"
    if any(k in txt for k in ["aircraft", "airplane", "aeroplane", "jet", "helicopter", "airliner", "aviation", "boeing", "airbus", "fighter"]):
        return "aircraft"
    if any(k in txt for k in ["mammal", "animal", "dog", "cat", "horse", "deer", "bear", "lion", "tiger", "fox", "squirrel", "monkey", "wildlife", "insect", "butterfly"]):
        return "wildlife"
    return "other"


def filter_candidate(raw_item: dict, mode: str, expected_cat: str, blur_type: str = "none") -> dict:
    title = raw_item["title"]
    ii = raw_item["imageinfo"]
    if ii.get("mime") != "image/jpeg":
        return None

    w = int(ii.get("width") or 0)
    h = int(ii.get("height") or 0)
    if mode == "sharp":
        if max(w, h) < 1400 or min(w, h) < 800:
            return None
    else:
        if max(w, h) < 800 or min(w, h) < 480:
            return None

    ext = ii.get("extmetadata", {})
    lic, lic_url = normalize_license(ext)
    if not lic:
        return None

    cats_raw = strip_html(ext.get("Categories", {}).get("value", ""))
    cats_list = [c.strip() for c in cats_raw.split("|") if c.strip()]
    cats_lower = " | ".join(cats_list).lower()
    title_lower = title.lower()

    if any(bad in title_lower or bad in cats_lower for bad in EXCLUDE_KEYWORDS):
        return None

    if mode == "blur":
        if any(bad in cats_lower or bad in title_lower for bad in BLUR_EXCLUDE_CAT_KEYWORDS):
            return None

    # 选择下载 URL：优先缩放后的 thumburl，若原图本身 <=2200px 且文件体积适中则可用 url
    dl_url = ii.get("thumburl") or ii.get("url")
    if not dl_url:
        return None
    # 如果返回的是未缩放原图且超过 3.8MB，跳过以控制总数据集大小在 1-2GB
    if "thumbnail_unscaled" in dl_url and int(ii.get("size") or 0) > 3_800_000:
        return None
    if dl_url == ii.get("url") and int(ii.get("size") or 0) > 3_800_000:
        return None

    author = strip_html(ext.get("Artist", {}).get("value", "")) or "Unknown author"
    if len(author) > 140:
        author = author[:137] + "..."

    exif_dt = extract_exif_datetime(ii)
    cat = expected_cat if mode == "sharp" else guess_blur_subject_category(title, cats_lower)

    return {
        "pageid": raw_item["pageid"],
        "title": title,
        "category": cat,
        "source": "commons_sharp" if mode == "sharp" else "commons_blur",
        "label": "sharp" if mode == "sharp" else "soft",
        "blur_type": "none" if mode == "sharp" else blur_type,
        "download_url": dl_url,
        "source_url": ii.get("descriptionurl") or f"https://commons.wikimedia.org/wiki/{urllib.parse.quote(title.replace(' ', '_'))}",
        "orig_width": w,
        "orig_height": h,
        "thumb_width": int(ii.get("thumbwidth") or w),
        "thumb_height": int(ii.get("thumbheight") or h),
        "author": author,
        "license": lic,
        "license_url": lic_url,
        "exif_datetime": exif_dt,
        "commons_categories": cats_list[:12],
        "seed_category": raw_item["source_category"],
    }


def load_state(state_path: str) -> dict:
    if os.path.exists(state_path):
        with open(state_path, "r", encoding="utf-8") as f:
            return json.load(f)
    return {"downloaded": {}, "failed_pageids": [], "real_bursts": []}


def save_state(state_path: str, state: dict):
    os.makedirs(os.path.dirname(state_path), exist_ok=True)
    tmp = state_path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False, indent=2)
    os.replace(tmp, state_path)


def collect_sharp_pool(cat_key: str, needed: int, seen_pageids: set) -> list:
    pool = []
    expanded_cats = []
    for cat_title, should_expand in SHARP_SEED_CATEGORIES[cat_key]:
        expanded_cats.append(cat_title)
        if should_expand:
            subcats = get_subcategories(cat_title, max_subcats=14)
            expanded_cats.extend(subcats)

    # 去重保持顺序
    uniq_cats = list(dict.fromkeys(expanded_cats))
    for cat_title in uniq_cats:
        if len(pool) >= needed * 2:
            break
        raw_files = fetch_category_files(cat_title, max_pages=2)
        for rf in raw_files:
            pid = str(rf["pageid"])
            if pid in seen_pageids:
                continue
            cand = filter_candidate(rf, mode="sharp", expected_cat=cat_key)
            if cand:
                seen_pageids.add(pid)
                pool.append(cand)
    return pool


def collect_blur_pool(needed: int, seen_pageids: set) -> list:
    pool = []
    expanded = []
    for cat_title, btype, should_expand in BLUR_SEED_CATEGORIES:
        expanded.append((cat_title, btype))
        if should_expand:
            for sc in get_subcategories(cat_title, max_subcats=8):
                scl = sc.lower()
                if not any(bad in scl for bad in BLUR_EXCLUDE_CAT_KEYWORDS):
                    expanded.append((sc, btype))

    seen_cats = set()
    for cat_title, btype in expanded:
        if cat_title in seen_cats:
            continue
        seen_cats.add(cat_title)
        if len(pool) >= needed * 2:
            break
        raw_files = fetch_category_files(cat_title, max_pages=3)
        for rf in raw_files:
            pid = str(rf["pageid"])
            if pid in seen_pageids:
                continue
            cand = filter_candidate(rf, mode="blur", expected_cat="other", blur_type=btype)
            if cand:
                seen_pageids.add(pid)
                pool.append(cand)

    # 优先保留鸟/动物/飞机主题的真实模糊图，其余通用模糊图补齐
    priority = [c for c in pool if c["category"] in ("bird", "wildlife", "aircraft")]
    general = [c for c in pool if c["category"] == "other"]
    random.Random(42).shuffle(general)
    return priority + general


def parse_dt(dt_str: str):
    if not dt_str:
        return None
    for fmt in ("%Y:%m:%d %H:%M:%S", "%Y-%m-%d %H:%M:%S"):
        try:
            return datetime.strptime(dt_str[:19], fmt)
        except Exception:
            pass
    return None


def extract_seq_num(title: str) -> tuple:
    """提取文件名主干与末尾序号，用于发现连号连拍序列。"""
    stem = os.path.splitext(title.replace("File:", ""))[0]
    m = re.match(r"^(.*?)(\d{2,6})$", stem)
    if not m:
        return stem, None
    return m.group(1).strip(" _-"), int(m.group(2))


def discover_and_download_real_bursts(state: dict, max_groups: int = 8):
    """探索 Commons 上同作者、连号、拍摄时间相差 <= 1s 的真实连拍序列。"""
    if state.get("real_bursts_searched"):
        return
    print("=== Exploring Wikimedia Commons for genuine burst sequences ===")
    seen_pids = set(state["downloaded"].keys())
    candidates = []
    for cat in SEQUENCE_SEED_CATEGORIES:
        subcats = get_subcategories(cat, max_subcats=6)
        for target_cat in [cat] + subcats[:4]:
            raw_files = fetch_category_files(target_cat, max_pages=2)
            for rf in raw_files:
                pid = str(rf["pageid"])
                if pid in seen_pids:
                    continue
                cand = filter_candidate(rf, mode="sharp", expected_cat="other")
                if not cand:
                    continue
                dt = parse_dt(cand["exif_datetime"])
                prefix, seq_no = extract_seq_num(cand["title"])
                if dt and seq_no is not None and len(prefix) >= 3:
                    cand["_dt_obj"] = dt
                    cand["_prefix"] = prefix.lower()
                    cand["_seq_no"] = seq_no
                    cand["category"] = guess_blur_subject_category(
                        cand["title"], " | ".join(cand["commons_categories"]).lower()
                    )
                    seen_pids.add(pid)
                    candidates.append(cand)

    # 按 (author, prefix) 分组，找相邻时间差 <= 1s 且序号连续 >= 3 帧的序列
    by_group = {}
    for c in candidates:
        key = (c["author"], c["_prefix"])
        by_group.setdefault(key, []).append(c)

    found_groups = []
    for key, arr in by_group.items():
        if len(arr) < 3:
            continue
        arr.sort(key=lambda x: (x["_dt_obj"], x["_seq_no"]))
        cur = [arr[0]]
        for item in arr[1:]:
            dt_gap = abs((item["_dt_obj"] - cur[-1]["_dt_obj"]).total_seconds())
            seq_gap = abs(item["_seq_no"] - cur[-1]["_seq_no"])
            if dt_gap <= 1.0 and 1 <= seq_gap <= 5:
                cur.append(item)
            else:
                if len(cur) >= 3:
                    found_groups.append(cur[:8])
                cur = [item]
        if len(cur) >= 3:
            found_groups.append(cur[:8])

    print(f"Found {len(found_groups)} candidate real burst sequences on Commons")
    burst_idx = len(state.get("real_bursts", []))
    for grp in found_groups[:max_groups]:
        burst_idx += 1
        burst_id = f"commons_burst_{burst_idx:03d}"
        grp_cat = grp[0]["category"]
        out_subdir = os.path.join(DATASETS_DIR, "commons_sharp", grp_cat)
        os.makedirs(out_subdir, exist_ok=True)
        saved_ids = []
        for f_i, cand in enumerate(grp, start=1):
            pid = str(cand["pageid"])
            item_id = f"{burst_id}_f{f_i:02d}_{pid}"
            rel_path = f"datasets/commons_sharp/{grp_cat}/{item_id}.jpg"
            abs_path = os.path.join(REPO_ROOT, rel_path)
            st, img_bytes = polite_request(cand["download_url"], timeout=30)
            if st == 200 and len(img_bytes) > 15_000:
                with open(abs_path, "wb") as f:
                    f.write(img_bytes)
                rec = {k: v for k, v in cand.items() if not k.startswith("_")}
                rec["id"] = item_id
                rec["path"] = rel_path
                rec["file_bytes"] = len(img_bytes)
                rec["burst_id"] = burst_id
                rec["source_image_id"] = burst_id
                state["downloaded"][pid] = rec
                saved_ids.append(item_id)
        if len(saved_ids) >= 2:
            state.setdefault("real_bursts", []).append({
                "burst_id": burst_id,
                "category": grp_cat,
                "frame_ids": saved_ids,
            })
            print(f"  Downloaded real burst {burst_id} ({len(saved_ids)} frames, cat={grp_cat})")

    state["real_bursts_searched"] = True


def download_group(pool: list, target_count: int, existing_count: int, state: dict, state_path: str, max_per_author: int = 18) -> int:
    author_counts = {}
    for rec in state["downloaded"].values():
        a = rec.get("author", "")
        author_counts[a] = author_counts.get(a, 0) + 1

    count = existing_count
    failed_set = set(state.get("failed_pageids", []))

    for cand in pool:
        if count >= target_count:
            break
        pid = str(cand["pageid"])
        if pid in state["downloaded"] or pid in failed_set:
            continue
        author = cand["author"]
        if cand["source"] == "commons_sharp" and author_counts.get(author, 0) >= max_per_author:
            continue

        src_dir = "commons_sharp" if cand["source"] == "commons_sharp" else "commons_blur"
        cat = cand["category"]
        prefix = f"{src_dir}_{cat}_{pid}" if cand["source"] == "commons_sharp" else f"commons_blur_{cat}_{pid}"
        rel_path = f"datasets/{src_dir}/{cat}/{prefix}.jpg"
        abs_path = os.path.join(REPO_ROOT, rel_path)
        os.makedirs(os.path.dirname(abs_path), exist_ok=True)

        st, img_bytes = polite_request(cand["download_url"], timeout=30)
        if st != 200 or len(img_bytes) < 15_000 or len(img_bytes) > 4_500_000:
            failed_set.add(pid)
            state["failed_pageids"] = list(failed_set)
            continue

        with open(abs_path, "wb") as f:
            f.write(img_bytes)

        rec = dict(cand)
        rec["id"] = prefix
        rec["path"] = rel_path
        rec["file_bytes"] = len(img_bytes)
        rec["burst_id"] = None
        rec["source_image_id"] = prefix
        state["downloaded"][pid] = rec
        author_counts[author] = author_counts.get(author, 0) + 1
        count += 1

        if count % 15 == 0:
            save_state(state_path, state)
            print(f"  [{cand['source']}:{cat}] downloaded {count}/{target_count}", flush=True)

    save_state(state_path, state)
    return count


def current_counts(state: dict) -> dict:
    counts = {"bird": 0, "wildlife": 0, "aircraft": 0, "blur": 0}
    for rec in state["downloaded"].values():
        if rec.get("burst_id"):
            continue
        if rec["source"] == "commons_sharp":
            c = rec["category"]
            if c in counts:
                counts[c] += 1
        elif rec["source"] == "commons_blur":
            counts["blur"] += 1
    return counts


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--bird", type=int, default=45)
    parser.add_argument("--wildlife", type=int, default=30)
    parser.add_argument("--aircraft", type=int, default=30)
    parser.add_argument("--blur", type=int, default=25)
    parser.add_argument("--search-bursts", action="store_true")
    args = parser.parse_args()

    os.makedirs(META_DIR, exist_ok=True)
    state_path = os.path.join(META_DIR, "commons_state.json")
    state = load_state(state_path)
    seen_pageids = set(state["downloaded"].keys()) | set(state.get("failed_pageids", []))

    cnts = current_counts(state)
    print("Initial counts:", cnts, flush=True)

    targets = {
        "bird": args.bird,
        "wildlife": args.wildlife,
        "aircraft": args.aircraft,
    }

    for cat_key, target_n in targets.items():
        have = cnts[cat_key]
        if have >= target_n:
            print(f"[{cat_key}] already has {have} >= {target_n}, skipping.")
            continue
        need = target_n - have
        print(f"Collecting candidate pool for sharp [{cat_key}], need {need} more...", flush=True)
        pool = collect_sharp_pool(cat_key, needed=need + 20, seen_pageids=seen_pageids)
        random.Random(100 + len(cat_key)).shuffle(pool)
        print(f"  Found {len(pool)} valid licensed candidates for [{cat_key}]", flush=True)
        final_n = download_group(pool, target_n, have, state, state_path, max_per_author=18)
        print(f"[{cat_key}] total downloaded: {final_n}/{target_n}", flush=True)

    cnts = current_counts(state)
    if cnts["blur"] < args.blur:
        need_blur = args.blur - cnts["blur"]
        print(f"Collecting candidate pool for real blur, need {need_blur} more...", flush=True)
        blur_pool = collect_blur_pool(needed=need_blur + 25, seen_pageids=seen_pageids)
        print(f"  Found {len(blur_pool)} valid licensed blur candidates", flush=True)
        final_blur = download_group(blur_pool, args.blur, cnts["blur"], state, state_path, max_per_author=25)
        print(f"[blur] total downloaded: {final_blur}/{args.blur}", flush=True)

    if args.search_bursts:
        discover_and_download_real_bursts(state, max_groups=8)
        save_state(state_path, state)

    final_cnts = current_counts(state)
    print("Final Commons counts:", final_cnts, "Total records:", len(state["downloaded"]), flush=True)


if __name__ == "__main__":
    main()
