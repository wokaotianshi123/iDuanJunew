# -*- coding: utf-8 -*-
# 兼容层回归用最小 TVBox 方言 Python 蜘蛛（不联网）
import json


class Spider(object):
    def init(self, extend=""):
        self.extend = extend or ""

    def getName(self):
        return "演示 PY 源"

    def homeContent(self, filter):
        return {
            "class": [
                {"type_id": "1", "type_name": "电影"},
                {"type_id": "2", "type_name": "剧集"},
            ]
        }

    def homeVideoContent(self):
        return {"list": []}

    def categoryContent(self, tid, pg, filter, extend):
        rows = [
            {
                "vod_id": "2001",
                "vod_name": "演示影片甲",
                "vod_pic": "https://py.example.com/pic/2001.jpg",
                "vod_remarks": "共 1 集",
            }
        ]
        return {"list": rows, "page": int(pg), "pagecount": 1, "limit": "20", "total": 1}

    def detailContent(self, ids):
        return {
            "list": [
                {
                    "vod_id": ids[0],
                    "vod_name": "演示影片甲",
                    "vod_pic": "https://py.example.com/pic/2001.jpg",
                    "vod_content": "回归用例",
                    "vod_play_from": "pyline",
                    "vod_play_url": "正片$https://py.example.com/play/2001.m3u8",
                }
            ]
        }

    def playerContent(self, flag, id, vipFlags):
        return {"parse": 0, "playUrl": id, "header": {"Referer": "https://py.example.com/"}}

    def searchContent(self, key, quick, pg="1"):
        return {"list": [], "page": int(pg), "pagecount": 0}
