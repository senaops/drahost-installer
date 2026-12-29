#!/usr/bin/env python3
"""Local mock HTTP server for DraHost Installer tests.

Implements a stateful subset of:
  * Cloudflare API v4  (/user/tokens/verify, /zones, /zones/<id>/dns_records...)
  * Pterodactyl Application API (/api/application/locations, /nodes,
    /nodes/<id>/allocations, /nests, /nests/<id>/eggs)
  * Static/redirect routes for egg download-page simulations

Nothing here touches the network beyond 127.0.0.1. Tokens are never written to
the request log in clear text (only a SHA-256 prefix is recorded).

Usage: mock_server.py --config <config.json> --state-dir <dir>

Config JSON (all keys optional):
{
  "cloudflare": {
    "token": "...",
    "token_status": "active" | "disabled",
    "zones": [{"id": "zone-svk", "name": "svk.my.id", "status": "active"}],
    "records": [{"id": "rec-1", "zone_id": "zone-svk", "type": "A",
                 "name": "panel.svk.my.id", "content": "203.0.113.10",
                 "proxied": false, "ttl": 1}],
    "forbidden_paths": ["regex"]
  },
  "panel": {
    "token": "...",
    "max_per_page": 100,
    "locations": [], "nodes": [], "allocations": {}, "nests": [], "eggs": {},
    "forbidden_paths": ["regex"]
  },
  "static_routes": [
    {"method": "GET", "path_regex": "^/download/egg$", "status": 200,
     "content_type": "text/html", "body_file": "page.html"}
  ],
  "failures": [
    {"method": "POST", "path_regex": "nodes$", "status": 500,
     "body": {"errors": [{"detail": "boom"}]}, "times": 1}
  ]
}
"""
import argparse
import copy
import hashlib
import json
import os
import re
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlparse


def now_iso():
    import datetime
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def token_hash(value):
    if not value:
        return None
    return hashlib.sha256(value.encode("utf-8")).hexdigest()[:16]


class Store:
    def __init__(self, cfg, cfg_dir, state_dir):
        self.cfg = cfg
        self.cfg_dir = cfg_dir
        self.state_dir = state_dir
        self.lock = threading.Lock()
        cf = cfg.get("cloudflare", {})
        panel = cfg.get("panel", {})
        self.state = {
            "cloudflare": {
                "zones": copy.deepcopy(cf.get("zones", [])),
                "records": copy.deepcopy(cf.get("records", [])),
            },
            "panel": {
                "locations": copy.deepcopy(panel.get("locations", [])),
                "nodes": copy.deepcopy(panel.get("nodes", [])),
                "allocations": copy.deepcopy(panel.get("allocations", {})),
                "nests": copy.deepcopy(panel.get("nests", [])),
                "eggs": copy.deepcopy(panel.get("eggs", {})),
            },
            "counters": {},
        }
        self.failures = copy.deepcopy(cfg.get("failures", []))
        self._assign_default_zone_ids()

    def _assign_default_zone_ids(self):
        zones = self.state["cloudflare"]["zones"]
        default_zone = zones[0]["id"] if zones else "zone-default"
        for rec in self.state["cloudflare"]["records"]:
            rec.setdefault("zone_id", default_zone)

    def save(self):
        path = os.path.join(self.state_dir, "state.json")
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(self.state, fh, indent=2)
        os.replace(tmp, path)

    def next_id(self, kind, prefix):
        counters = self.state["counters"]
        counters[kind] = int(counters.get(kind, 0)) + 1
        return f"{prefix}-{counters[kind]}"


def json_response(handler, status, payload, content_type="application/json"):
    body = b""
    if payload is not None:
        if isinstance(payload, (bytes, bytearray)):
            body = bytes(payload)
        elif isinstance(payload, str):
            body = payload.encode("utf-8")
        else:
            body = json.dumps(payload).encode("utf-8")
    handler.send_response(status)
    if payload is not None:
        handler.send_header("Content-Type", content_type)
    handler.send_header("Content-Length", str(len(body)))
    handler.end_headers()
    if body and handler.command != "HEAD":
        handler.wfile.write(body)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "DraHostMock/1.0"

    def log_message(self, fmt, *args):  # silence default stderr logging
        return

    # -- infrastructure ---------------------------------------------------
    @property
    def store(self):
        return self.server.store

    def _read_body(self):
        length = int(self.headers.get("Content-Length") or 0)
        if length <= 0:
            return b""
        return self.rfile.read(length)

    def _log_request(self, raw_body):
        auth = self.headers.get("Authorization") or ""
        token = auth.split(" ", 1)[1].strip() if " " in auth else ""
        parsed = urlparse(self.path)
        try:
            body_text = raw_body.decode("utf-8") if raw_body else ""
            body_json = json.loads(body_text) if body_text else None
        except Exception:
            body_json = None
        record = {
            "method": self.command,
            "path": unquote(parsed.path),
            "query": parsed.query,
            "url": self.path,
            "auth_present": bool(auth),
            "auth_scheme": auth.split(" ", 1)[0] if auth else "",
            "auth_sha256": token_hash(token),
            "body": body_json if body_json is not None else (body_text[:2000] if raw_body else ""),
        }
        with self.store.lock:
            with open(os.path.join(self.store.state_dir, "requests.jsonl"), "a", encoding="utf-8") as fh:
                fh.write(json.dumps(record) + "\n")

    def _handle(self):
        raw = self._read_body()
        self._log_request(raw)
        path = unquote(urlparse(self.path).path)
        query = parse_qs(urlparse(self.path).query)
        with self.store.lock:
            # Failure injection first.
            for failure in self.store.failures:
                if failure.get("method") and failure["method"] != self.command:
                    continue
                if failure.get("path_regex") and not re.search(failure["path_regex"], path):
                    continue
                times = failure.get("times")
                if times is not None:
                    if int(times) <= 0:
                        continue
                    failure["times"] = int(times) - 1
                json_response(self, int(failure.get("status", 500)),
                              failure.get("body", {"errors": [{"detail": "injected failure"}]}))
                return

            static_routes = self.store.cfg.get("static_routes", [])
            for route in static_routes:
                if route.get("method", "GET") != self.command:
                    continue
                if not re.search(route.get("path_regex", "."), path):
                    continue
                self._serve_static(route)
                return

            if path.startswith("/api/application"):
                self._handle_panel(path, query, raw)
            else:
                self._handle_cloudflare(path, query, raw)

    def _serve_static(self, route):
        status = int(route.get("status", 200))
        headers = route.get("headers", {})
        content_type = route.get("content_type", "text/html; charset=utf-8")
        body = route.get("body", "")
        if "body_file" in route:
            body_path = route["body_file"]
            if not os.path.isabs(body_path):
                body_path = os.path.join(self.store.cfg_dir, body_path)
            with open(body_path, "r", encoding="utf-8") as fh:
                body = fh.read()
        if body in (None, ""):
            self.send_response(status)
            for key, value in headers.items():
                self.send_header(key, value)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        payload = body.encode("utf-8") if isinstance(body, str) else body
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        for key, value in headers.items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(payload)

    def do_GET(self):
        self._handle()

    def do_POST(self):
        self._handle()

    def do_PUT(self):
        self._handle()

    def do_PATCH(self):
        self._handle()

    def do_DELETE(self):
        self._handle()

    def do_HEAD(self):
        self._handle()

    # -- Cloudflare -------------------------------------------------------
    def _cf_auth_ok(self):
        cf = self.store.cfg.get("cloudflare", {})
        expected = cf.get("token")
        if not expected:
            return True
        auth = self.headers.get("Authorization") or ""
        actual = auth.split(" ", 1)[1].strip() if auth.startswith("Bearer ") else ""
        return actual == expected

    def _cf_error(self, status, message, code=10000):
        json_response(self, status, {
            "success": False,
            "errors": [{"code": code, "message": message}],
            "messages": [],
            "result": None,
        })

    def _handle_cloudflare(self, path, query, raw):
        cf_cfg = self.store.cfg.get("cloudflare", {})
        if not self._cf_auth_ok():
            self._cf_error(401, "Invalid API Token", 10000)
            return
        for pattern in cf_cfg.get("forbidden_paths", []):
            if re.search(pattern, path):
                self._cf_error(403, "Authentication error: token lacks permission", 10000)
                return

        if path == "/user/tokens/verify" and self.command == "GET":
            status = cf_cfg.get("token_status", "active")
            json_response(self, 200, {
                "success": True,
                "errors": [],
                "messages": [],
                "result": {"id": "token-id-mock", "status": status,
                           "not_before": "2020-01-01T00:00:00Z",
                           "expires_on": "2099-01-01T00:00:00Z"},
            })
            return

        if path == "/zones" and self.command == "GET":
            zones = self.store.state["cloudflare"]["zones"]
            name = (query.get("name") or [None])[0]
            result = [z for z in zones if name is None or z.get("name") == name]
            self._paginate_cf(result)
            return

        m = re.fullmatch(r"/zones/([^/]+)/dns_records", path)
        if m:
            self._cf_dns_collection(m.group(1), query, raw)
            return

        m = re.fullmatch(r"/zones/([^/]+)/dns_records/([^/]+)", path)
        if m:
            self._cf_dns_item(m.group(1), m.group(2), raw)
            return

        self._cf_error(404, f"Not found: {self.command} {path}", 10000)

    def _paginate_cf(self, result):
        json_response(self, 200, {
            "success": True,
            "errors": [],
            "messages": [],
            "result": result,
            "result_info": {"page": 1, "per_page": 100, "count": len(result), "total_count": len(result)},
        })

    def _cf_zone(self, zone_id):
        for zone in self.store.state["cloudflare"]["zones"]:
            if zone.get("id") == zone_id:
                return zone
        return None

    def _cf_dns_collection(self, zone_id, query, raw):
        if self._cf_zone(zone_id) is None:
            self._cf_error(404, "Could not find zone", 7003)
            return
        records = self.store.state["cloudflare"]["records"]
        if self.command == "GET":
            name = (query.get("name") or [None])[0]
            rtype = (query.get("type") or [None])[0]
            result = [r for r in records if r.get("zone_id") == zone_id
                      and (name is None or r.get("name") == name)
                      and (rtype is None or r.get("type") == rtype.upper())]
            self._paginate_cf(result)
            return
        if self.command == "POST":
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:
                self._cf_error(400, "Invalid JSON body", 10000)
                return
            if not data.get("type") or not data.get("name") or data.get("content") is None:
                self._cf_error(400, "Missing required record fields", 10000)
                return
            rec = {
                "id": self.store.next_id("record", "rec"),
                "zone_id": zone_id,
                "type": str(data["type"]).upper(),
                "name": data["name"],
                "content": data["content"],
                "proxied": bool(data.get("proxied", False)),
                "ttl": int(data.get("ttl", 1)),
                "comment": data.get("comment"),
            }
            records.append(rec)
            self.store.save()
            json_response(self, 200, {"success": True, "errors": [], "messages": [], "result": rec})
            return
        self._cf_error(405, "Method not allowed")

    def _cf_dns_item(self, zone_id, record_id, raw):
        if self._cf_zone(zone_id) is None:
            self._cf_error(404, "Could not find zone", 7003)
            return
        records = self.store.state["cloudflare"]["records"]
        found = next((r for r in records if r.get("id") == record_id and r.get("zone_id") == zone_id), None)
        if found is None:
            self._cf_error(404, "Record not found", 81044)
            return
        if self.command == "PUT":
            try:
                data = json.loads(raw.decode("utf-8"))
            except Exception:
                self._cf_error(400, "Invalid JSON body", 10000)
                return
            for key in ("type", "name", "content", "proxied", "ttl", "comment"):
                if key in data:
                    if key == "type":
                        found[key] = str(data[key]).upper()
                    elif key == "proxied":
                        found[key] = bool(data[key])
                    elif key == "ttl":
                        found[key] = int(data[key])
                    else:
                        found[key] = data[key]
            self.store.save()
            json_response(self, 200, {"success": True, "errors": [], "messages": [], "result": found})
            return
        if self.command == "DELETE":
            records.remove(found)
            self.store.save()
            json_response(self, 200, {"success": True, "errors": [], "messages": [], "result": {"id": record_id}})
            return
        if self.command == "GET":
            json_response(self, 200, {"success": True, "errors": [], "messages": [], "result": found})
            return
        self._cf_error(405, "Method not allowed")

    # -- Pterodactyl Application API -------------------------------------
    def _panel_auth_ok(self):
        panel = self.store.cfg.get("panel", {})
        expected = panel.get("token")
        if not expected:
            return True
        auth = self.headers.get("Authorization") or ""
        actual = auth.split(" ", 1)[1].strip() if auth.startswith("Bearer ") else ""
        return actual == expected

    def _panel_error(self, status, detail, code="DisplayException"):
        json_response(self, status, {"errors": [{"code": code, "status": str(status), "detail": detail}]})

    def _handle_panel(self, path, query, raw):
        panel_cfg = self.store.cfg.get("panel", {})
        if not self._panel_auth_ok():
            self._panel_error(401, "Unauthenticated.", "401")
            return
        for pattern in panel_cfg.get("forbidden_paths", []):
            if re.search(pattern, path):
                self._panel_error(403, "This action is unauthorized.", "403")
                return
        body = None
        if raw:
            try:
                body = json.loads(raw.decode("utf-8"))
            except Exception:
                self._panel_error(400, "Malformed JSON body")
                return

        rel = path[len("/api/application"):] or "/"
        if rel == "/locations":
            self._panel_locations(query, body)
            return
        m = re.fullmatch(r"/nodes/([^/]+)/allocations", rel)
        if m:
            self._panel_allocations(m.group(1), query, body)
            return
        m = re.fullmatch(r"/nodes/([^/]+)", rel)
        if m:
            self._panel_node_item(m.group(1), body)
            return
        if rel == "/nodes":
            self._panel_nodes(query, body)
            return
        m = re.fullmatch(r"/nests/([^/]+)/eggs", rel)
        if m:
            self._panel_nest_eggs(m.group(1), query)
            return
        if rel == "/nests":
            self._panel_nests(query, body)
            return
        if rel == "/servers":
            json_response(self, 200, {"object": "list", "data": [], "meta": {"pagination": self._pagination(0, query)}})
            return
        self._panel_error(404, f"Not found: {self.command} {path}", "404")

    def _per_page(self, query):
        panel_cfg = self.store.cfg.get("panel", {})
        cap = int(panel_cfg.get("max_per_page", 100))
        try:
            requested = int((query.get("per_page") or [cap])[0])
        except ValueError:
            requested = cap
        return max(1, min(requested, cap))

    def _pagination(self, total, query):
        per_page = self._per_page(query)
        try:
            page = max(1, int((query.get("page") or ["1"])[0]))
        except ValueError:
            page = 1
        total_pages = max(1, (total + per_page - 1) // per_page)
        return {"current_page": page, "last_page": total_pages, "per_page": per_page,
                "total": total, "total_pages": total_pages, "from": 1 if total else None, "to": total or None}

    def _slice(self, items, query):
        per_page = self._per_page(query)
        try:
            page = max(1, int((query.get("page") or ["1"])[0]))
        except ValueError:
            page = 1
        start = (page - 1) * per_page
        return items[start:start + per_page]

    def _list_response(self, items, query, transform=lambda x: x):
        total = len(items)
        data = [transform(i) for i in self._slice(items, query)]
        json_response(self, 200, {"object": "list", "data": data, "meta": {"pagination": self._pagination(total, query)}})

    def _panel_locations(self, query, body):
        locations = self.store.state["panel"]["locations"]
        if self.command == "GET":
            self._list_response(locations, query,
                                lambda l: {"object": "location", "attributes": l})
            return
        if self.command == "POST":
            if not isinstance(body, dict) or not body.get("short"):
                self._panel_error(422, "The short field is required.")
                return
            if any(l["short"] == body["short"] for l in locations):
                self._panel_error(422, "The short has already been taken.")
                return
            loc = {
                "id": int(self.store.next_id("location_id", "10").split("-")[1]),
                "short": body["short"],
                "long": body.get("long") or body["short"],
            }
            locations.append(loc)
            self.store.save()
            json_response(self, 201, {"object": "location", "attributes": loc})
            return
        self._panel_error(405, "Method not allowed")

    def _panel_nodes(self, query, body):
        nodes = self.store.state["panel"]["nodes"]
        if self.command == "GET":
            self._list_response(nodes, query, lambda n: {"object": "node", "attributes": n})
            return
        if self.command == "POST":
            required = ["name", "fqdn", "location_id", "memory", "disk"]
            missing = [k for k in required if not isinstance(body, dict) or body.get(k) in (None, "")]
            if missing:
                self._panel_error(422, "Missing required fields: " + ", ".join(missing))
                return
            loc_id = int(body["location_id"])
            if not any(int(l["id"]) == loc_id for l in self.store.state["panel"]["locations"]):
                self._panel_error(422, "The selected location id is invalid.")
                return
            nid = int(self.store.next_id("node_id", "20").split("-")[1])
            node = {
                "id": nid,
                "uuid": str(uuid.UUID(int=nid + 1000000)),
                "name": body["name"],
                "description": body.get("description") or "",
                "location_id": loc_id,
                "public": bool(body.get("public", True)),
                "fqdn": body["fqdn"],
                "scheme": body.get("scheme", "https"),
                "behind_proxy": bool(body.get("behind_proxy", False)),
                "maintenance_mode": bool(body.get("maintenance_mode", False)),
                "memory": int(body["memory"]),
                "memory_overallocate": int(body.get("memory_overallocate", 0)),
                "disk": int(body["disk"]),
                "disk_overallocate": int(body.get("disk_overallocate", 0)),
                "upload_size": int(body.get("upload_size", 100)),
                "daemon_listen": int(body.get("daemon_listen", 8080)),
                "daemon_sftp": int(body.get("daemon_sftp", 2022)),
                "daemon_base": body.get("daemon_base", "/var/lib/pterodactyl/volumes"),
                "allocated_memory": 0,
                "allocated_disk": 0,
            }
            nodes.append(node)
            self.store.save()
            json_response(self, 201, {"object": "node", "attributes": node})
            return
        self._panel_error(405, "Method not allowed")

    def _panel_node_item(self, node_id, body):
        nodes = self.store.state["panel"]["nodes"]
        node = next((n for n in nodes if str(n["id"]) == str(node_id)), None)
        if node is None:
            self._panel_error(404, f"Node {node_id} not found")
            return
        if self.command == "GET":
            json_response(self, 200, {"object": "node", "attributes": node})
            return
        if self.command == "PATCH":
            for key, value in (body or {}).items():
                if key in ("id", "uuid", "allocated_memory", "allocated_disk"):
                    continue
                if key in ("public", "behind_proxy", "maintenance_mode"):
                    node[key] = bool(value)
                elif key in ("location_id", "memory", "memory_overallocate", "disk", "disk_overallocate",
                             "upload_size", "daemon_listen", "daemon_sftp"):
                    node[key] = int(value)
                else:
                    node[key] = value
            self.store.save()
            json_response(self, 200, {"object": "node", "attributes": node})
            return
        if self.command == "DELETE":
            nodes.remove(node)
            self.store.save()
            json_response(self, 204, None)
            return
        self._panel_error(405, "Method not allowed")

    def _panel_allocations(self, node_id, query, body):
        nodes = self.store.state["panel"]["nodes"]
        node = next((n for n in nodes if str(n["id"]) == str(node_id)), None)
        if node is None:
            self._panel_error(404, f"Node {node_id} not found")
            return
        allocations = self.store.state["panel"]["allocations"].setdefault(str(node_id), [])
        if self.command == "GET":
            self._list_response(allocations, query,
                                lambda a: {"object": "allocation", "attributes": a})
            return
        if self.command == "POST":
            if not isinstance(body, dict) or not body.get("ip") or not isinstance(body.get("ports"), list):
                self._panel_error(422, "The ip and ports fields are required.")
                return
            ip = str(body["ip"])
            alias = body.get("alias")
            ports = []
            try:
                for item in body["ports"]:
                    item = str(item)
                    if "-" in item:
                        a, b = item.split("-", 1)
                        ports.extend(range(int(a), int(b) + 1))
                    else:
                        ports.append(int(item))
            except Exception:
                self._panel_error(422, "Invalid port specification.")
                return
            if not ports or len(ports) > 1000:
                self._panel_error(422, "You may not create more than 1000 allocations at once.")
                return
            if any(p < 1024 or p > 65535 for p in ports):
                self._panel_error(422, "Invalid port: ports must be between 1024 and 65535.")
                return
            existing = {int(a["port"]) for a in allocations if a.get("ip") == ip}
            if any(p in existing for p in ports):
                self._panel_error(422, "The given ports are already allocated on this node.")
                return
            new_ids = []
            for p in ports:
                aid = int(self.store.next_id("allocation_id", "30").split("-")[1])
                allocations.append({
                    "id": aid, "ip": ip, "ip_alias": alias, "port": p,
                    "assigned": False, "node_id": int(node_id),
                })
                new_ids.append(aid)
            self.store.save()
            json_response(self, 204, None)
            return
        self._panel_error(405, "Method not allowed")

    def _panel_nests(self, query, body):
        nests = self.store.state["panel"]["nests"]
        if self.command == "GET":
            self._list_response(nests, query, lambda n: {"object": "nest", "attributes": n})
            return
        if self.command == "POST":
            nest = {
                "id": int(self.store.next_id("nest_id", "40").split("-")[1]),
                "name": (body or {}).get("name", "Unnamed"),
                "description": (body or {}).get("description", ""),
            }
            nests.append(nest)
            self.store.save()
            json_response(self, 201, {"object": "nest", "attributes": nest})
            return
        self._panel_error(405, "Method not allowed")

    def _panel_nest_eggs(self, nest_id, query):
        nests = self.store.state["panel"]["nests"]
        if not any(str(n["id"]) == str(nest_id) for n in nests):
            self._panel_error(404, f"Nest {nest_id} not found")
            return
        eggs = self.store.state["panel"]["eggs"].get(str(nest_id), [])
        self._list_response(eggs, query, lambda e: {"object": "egg", "attributes": e})


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True)
    parser.add_argument("--state-dir", required=True)
    args = parser.parse_args()

    with open(args.config, "r", encoding="utf-8") as fh:
        cfg = json.load(fh)
    os.makedirs(args.state_dir, exist_ok=True)
    store = Store(cfg, os.path.dirname(os.path.abspath(args.config)), args.state_dir)
    store.save()

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    httpd.store = store
    port = httpd.server_address[1]
    port_file = os.path.join(args.state_dir, "port")
    tmp = port_file + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write(str(port))
    os.replace(tmp, port_file)
    try:
        httpd.serve_forever(poll_interval=0.05)
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()
