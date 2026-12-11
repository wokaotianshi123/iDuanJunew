# -*- coding: utf-8 -*-
"""探针用的演示蜘蛛：TVBox 方言，故意同时用到两类宿主能力。

1. `from base.spider import Spider` —— 证明 `shared/tvbox/py` 那套脚本库能在宿主里导入；
2. `_idj_host.call("http", …)` —— 证明「脚本 → 宿主」的同步回调通道真的通；
3. `self.getCache/setCache` —— 证明 `local.*` 这类带状态的 ABI 也能回。

它不是可用源（列表页是宿主喂的假 HTML），只用来当传输层回归。
"""

import json
import re

import _idj_host
from base.spider import Spider

_ITEM = re.compile(r'<a href="/v/(\d+)"[^>]*>([^<]+)</a>')


def _host(name, **args):
    reply = json.loads(_idj_host.call(name, json.dumps(args, ensure_ascii=False)))
    if reply.get("e") is not None:
        raise RuntimeError(reply["e"])
    return reply.get("v")


class Spider(Spider):
    siteKey = "py-demo"

    def getName(self):
        return "演示 PY 源"

    def init(self, extend=""):
        self.extend = extend
        return None

    def homeContent(self, filter):
        return {
            "class": [
                {"type_id": "1", "type_name": "电影"},
                {"type_id": "2", "type_name": "剧集"},
            ],
            "list": [],
        }

    def categoryContent(self, tid, pg, filter, extend):
        html = _host(
            "http",
            url="https://demo.example.com/list/%s/%s.html" % (tid, pg),
            method="GET",
            headers={"User-Agent": "idj-py-host"},
            timeout=8000,
            redirect=True,
            verify=False,
            out="text",
        )["body"]
        items = []
        for index, match in enumerate(_ITEM.finditer(html)):
            vod_id = "%s-%s" % (tid, match.group(1))
            items.append(
                {
                    "vod_id": vod_id,
                    "vod_name": match.group(2).strip(),
                    "vod_pic": "https://img.example.com/%s.jpg" % match.group(1),
                    "vod_remarks": "第 %s 集" % (index + 1),
                }
            )
        page = int(pg)
        self.setCache("last-page-%s" % tid, page)
        return {"list": items, "page": page, "pagecount": 3, "limit": 20, "total": 60}

    def detailContent(self, ids):
        vod_id = str(ids[0])
        tid, index = vod_id.split("-")
        html = _host(
            "http",
            url="https://demo.example.com/detail/%s.html" % index,
            method="GET",
            headers={},
            timeout=8000,
            redirect=True,
            verify=False,
            out="text",
        )["body"]
        title = re.search(r"<title>([^<]+)</title>", html)
        return {
            "list": [
                {
                    "vod_id": vod_id,
                    "vod_name": title.group(1).strip() if title else "示例影片",
                    "vod_year": "2026",
                    "vod_area": "内地",
                    "vod_remarks": "更新至 2 集",
                    "vod_play_from": "演示线路",
                    "vod_play_url": "第1集$%s-0#第2集$%s-1" % (vod_id, vod_id),
                }
            ],
            "page": 1,
            "pagecount": 1,
            "limit": 20,
            "total": 1,
        }

    def searchContent(self, key, quick, pg="1"):
        return {
            "list": [
                {
                    "vod_id": "1-search",
                    "vod_name": "搜索结果：%s" % key,
                    "vod_pic": "https://img.example.com/search.jpg",
                }
            ],
            "page": int(pg),
            "pagecount": 1,
            "limit": 20,
            "total": 1,
        }

    def playerContent(self, flag, play_id, vipFlags=None):
        self.setCache("last-play", play_id)
        return {
            "parse": 0,
            "playUrl": "https://cdn.example.com/%s/index.m3u8" % play_id,
            "header": {"Referer": "https://demo.example.com/"},
        }

    def homeVideoContent(self):
        return {"list": []}
