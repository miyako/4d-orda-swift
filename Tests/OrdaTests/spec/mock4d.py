"""An in-memory stand-in for 4D's REST server, written from the public documentation.

It proves that clients agree with each other and with the documentation. It does NOT prove that they
agree with a real 4D server: run `python3 -m orda.probe` from orda-python for that.

    python3 mock4d.py [port] [--legacy]     --legacy: no $release, no JSON entity keys (before 21 R4)

It prints its address on the first line. Test controls, which a real server does not have:

    GET /mock/reset     fresh data, no sessions, two seats
    GET /mock/expire    forget every session, as after a timeout
    GET /mock/state     {"seats": logged-in sessions, "sets": entity sets held, "requests": count}
"""
import copy
import json
import re
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import unquote

def attr(name, type_, kind="storage", **more):
    return dict(name=name, type=type_, kind=kind, scope="public", **more)

CATALOG = {"dataClasses": [
    {"name": "Company", "collectionName": "CompanySelection", "key": [{"name": "ID"}], "attributes": [
        attr("ID", "long", identifying=True), attr("name", "string"),
        attr("staff", "EmployeeSelection", "relatedEntities", path="employer")]},
    {"name": "Employee", "collectionName": "EmployeeSelection", "key": [{"name": "ID"}], "attributes": [
        attr("ID", "long", identifying=True), attr("lastName", "string"), attr("email", "string"),
        attr("salary", "number"), attr("badge", "long64"), attr("hired", "date"), attr("photo", "image"),
        attr("employer", "Company", "relatedEntity", path="Company")]}]}

class Fault(Exception):
    def __init__(self, http, message="", code=0, status=None):
        body = {"__ERROR": [{"message": message, "componentSignature": "dbmg", "errCode": code}]} if message else {}
        if status:
            body["__STATUS"] = dict(status, success=False)
        self.http, self.body = http, body


class Store:
    def __init__(self, legacy=False, seats=2):
        self.legacy, self.seats = legacy, seats
        self.lock = threading.RLock()
        self.reset()

    def reset(self):
        self.sessions, self.sets, self.locks, self.files, self.log = {}, {}, {}, {}, []
        names = ["Smith", "O'Reilly", "Jones", 'Quote"d', "Élan", "Back\\"]
        self.data = {
            "Company": {str(i): {"ID": i, "name": n, "__STAMP": 1} for i, n in ((1, "Acme"), (2, "Globex"))},
            "Employee": {str(i): {"ID": i, "lastName": names[(i - 1) % 6], "email": "u%d@x.org" % i,
                                  "salary": 1000 * i, "badge": 9007199254740992 + i, "hired": "%d!2!2020" % i, "photo": None,
                                  "employer": str(1 + i % 2), "__STAMP": 1} for i in range(1, 26)}}

    # filter: comparisons joined left to right by AND / OR, as far as the tests need
    def match(self, cls, rec, text, params):
        tokens = re.split(r"\s+(AND|OR)\s+", text, flags=re.I)
        result = self.compare(cls, rec, tokens[0], params)
        for op, right in zip(tokens[1::2], tokens[2::2]):
            r = self.compare(cls, rec, right, params)
            result = (result and r) if op.upper() == "AND" else (result or r)
        return result

    def compare(self, cls, rec, text, params):
        m = re.fullmatch(r"\s*([\w.]+)\s*(===|==|!=|>=|<=|=|>|<|begin)\s*(.+?)\s*", text)
        if not m:
            raise Fault(500, "Syntax error in filter: " + text, 1400)
        left, op, right = self.value(cls, rec, m[1]), m[2], m[3]
        if re.fullmatch(r":\d+", right):
            if int(right[1:]) > len(params):
                raise Fault(500, "Missing parameter " + right, 1401)
            right = params[int(right[1:]) - 1]
        else:
            if right == "null":
                return (left is None) == (op != "!=")
            right = right.strip("'\"")
        left, right = self.iso(left), self.iso(right)
        if isinstance(left, (int, float)):
            right = right if isinstance(right, (int, float)) else float(right)
        elif isinstance(left, str):
            left, right = left.lower(), str(right).lower()
        if op in ("=", "==", "!=") and isinstance(right, str) and "@" in right:   # 4D's wildcard
            hit = re.fullmatch(".*".join(map(re.escape, right.split("@"))), left or "") is not None
            return hit if op != "!=" else not hit
        if left is None:
            return op == "!="
        return {"=": left == right, "==": left == right, "===": left == right, "!=": left != right,
                ">": left > right, "<": left < right, ">=": left >= right, "<=": left <= right,
                "begin": str(left).startswith(str(right))}[op]

    @staticmethod
    def iso(v):
        """Bring d!m!yyyy and ISO dates to one comparable form."""
        m = re.fullmatch(r"(\d+)!(\d+)!(\d+)", v) if isinstance(v, str) else None
        if m:
            return "%04d-%02d-%02d" % (int(m[3]), int(m[2]), int(m[1]))
        return v[:10] if isinstance(v, str) and re.match(r"\d{4}-\d\d-\d\dT", v) else v

    def value(self, cls, rec, path):
        head, _, rest = path.partition(".")
        a = self.attribute(cls, head)
        if a["kind"] == "relatedEntity" and rest:
            target = self.data[a["type"]].get(rec.get(head))
            return self.value(a["type"], target, rest) if target else None
        return rec.get(head)

    def attribute(self, cls, name):
        for d in CATALOG["dataClasses"]:
            if d["name"] == cls:
                for a in d["attributes"]:
                    if a["name"] == name:
                        return a
        raise Fault(500, "Unknown attribute %s in %s" % (name, cls), 1500)

    def render(self, cls, key, columns=()):
        rec = self.data[cls][key]
        out = {"__KEY": key, "__TIMESTAMP": "2026-01-01T00:00:00.000Z", "__STAMP": rec["__STAMP"]}
        names = [a["name"] for d in CATALOG["dataClasses"] if d["name"] == cls for a in d["attributes"]]
        for path in columns or names:
            head, _, rest = path.partition(".")
            a = self.attribute(cls, head)
            uri = "/rest/%s(%s)/%s" % (cls, key, head)
            if a["kind"] == "relatedEntities":
                if rest:
                    keys = [k for k, r in self.data["Employee"].items() if r[a["path"]] == key]
                    sel = [self.render("Employee", k, [] if rest == "*" else [rest]) for k in keys]
                    old = out.get(head, {}).get("__ENTITIES", [{}] * len(sel))
                    out[head] = {"__COUNT": len(sel), "__FIRST": 0, "__ENTITIES": [{**o, **s} for o, s in zip(old, sel)]}
                else:
                    out[head] = {"__deferred": {"uri": uri + "?$expand=" + head}}
            elif a["kind"] == "relatedEntity":
                target = rec[head]
                if target is None:
                    out[head] = None
                elif rest:
                    out[head] = {**out.get(head, {}), **self.render(a["type"], target, [] if rest == "*" else [rest])}
                else:
                    out[head] = {"__deferred": {"uri": "/rest/%s(%s)" % (a["type"], target), "__KEY": target}}
            elif a["type"] == "image" and rec[head]:
                out[head] = {"__deferred": {"uri": uri + "?$imageformat=best&$version=1&$expand=" + head, "image": True}}
            else:
                out[head] = rec[head]
        return out

    def save(self, cls, item, sid):
        item = dict(item)
        key, stamp = item.pop("__KEY", None), item.pop("__STAMP", None)
        for name in item:
            self.attribute(cls, name)
        if key is None:
            key = str(max(map(int, self.data[cls]), default=0) + 1)
            rec = {a["name"]: None for d in CATALOG["dataClasses"] if d["name"] == cls for a in d["attributes"]}
            rec.update(ID=int(key), __STAMP=0)
            rec.pop("staff", None)
        else:
            key = str(key)
            if key not in self.data[cls]:
                raise Fault(500, 'Cannot find entity with "%s" key in the "%s" dataclass' % (key, cls), 1542)
            self.check_lock(cls, key, sid)
            rec = dict(self.data[cls][key])
            if stamp is not None and stamp != rec["__STAMP"]:
                raise Fault(500, "Given stamp does not match current one", 1263,
                            {"status": 2, "statusText": "Stamp has changed"})
        for name, value in item.items():
            if isinstance(value, dict) and "__KEY" in value:
                value = str(value["__KEY"])
            elif isinstance(value, dict) and "ID" in value and name == "photo":
                value = self.files[value["ID"]]
            rec[name] = value
        rec["__STAMP"] += 1
        self.data[cls][key] = rec
        return dict(self.render(cls, key), uri="/rest/%s(%s)" % (cls, key), __STATUS={"success": True})

    def check_lock(self, cls, key, sid):
        if self.locks.get((cls, key), sid) != sid:
            raise Fault(200, status={"status": 3, "statusText": "Already Locked", "lockKindText": "Locked By Session"})


def make_handler(store):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        wbufsize = -1       # send headers and body together
        disable_nagle_algorithm = True

        def log_message(self, *args):
            pass

        def handle_any(self):
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            path, _, qs = self.path.partition("?")
            with store.lock:
                store.log.append(self.command + " " + unquote(self.path))
                self.sid = dict(c.strip().split("=", 1) for c in self.headers.get("Cookie", "").split(";")
                                if "=" in c).get("4DSID_Mock")
                if path.startswith("/mock/"):
                    return self.control(path[6:])
                fresh = self.sid not in store.sessions
                if fresh:
                    self.sid = uuid.uuid4().hex
                    store.sessions[self.sid] = False     # guest
                try:
                    if not path.startswith("/rest/"):
                        raise Fault(404)
                    q = {}
                    for pair in filter(None, qs.split("&")):
                        k, _, v = pair.partition("=")
                        v = unquote(v)
                        q[k] = v[1:-1] if len(v) > 1 and v[0] == v[-1] and v[0] in "'\"" else v
                    status, out = 200, self.route([unquote(p) for p in path[6:].strip("/").split("/")], q, body)
                except Fault as f:
                    status, out = f.http, f.body
            data = out if isinstance(out, bytes) else json.dumps(out).encode()
            self.send_response(status)
            if fresh:
                self.send_header("Set-Cookie", "4DSID_Mock=%s; Path=/; HttpOnly" % self.sid)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def control(self, name):
            store.log.pop()
            if name == "reset":
                store.reset()
            elif name == "expire":
                store.sessions.clear()
            data = json.dumps({"seats": sum(store.sessions.values()), "sets": len(store.sets),
                               "requests": len(store.log)}).encode()
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = do_POST = handle_any

        def route(self, p, q, body):
            if p == ["$catalog", "$all"]:
                return CATALOG if store.legacy else dict(CATALOG, properties={"supportJSONEntityKey": True})
            if p == ["$catalog", "authentify"]:
                cred = json.loads(body)[0]
                if cred.get("password") != "123":
                    return {"result": "Wrong password"}
                if sum(store.sessions.values()) >= store.seats and not store.sessions[self.sid]:
                    raise Fault(402)
                store.sessions[self.sid] = True
                return {"result": ""}
            if p == ["$infos"]:
                store.sessions.pop(self.sid)
                return {}
            if not store.sessions[self.sid]:
                raise Fault(401)
            if p == ["$catalog", "echo"]:
                return {"result": json.loads(body)}
            if p == ["$upload"]:
                fid = uuid.uuid4().hex.upper()
                store.files[fid] = body.decode("latin-1")
                return {"ID": fid}
            m = re.fullmatch(r"(\w+)(?:\[(.*)\]|\((.*)\))?", p[0], re.S)
            if not m or m[1] not in store.data:
                raise Fault(404, "Unknown dataclass", 1501)
            cls, key = m[1], m[2] if m[2] is not None else m[3]
            if m[2] is not None:
                if store.legacy:
                    raise Fault(404)
                key = re.sub(r"\\u([0-9A-F]{4})", lambda e: chr(int(e[1], 16)), key)
            return self.entity(cls, key, p[1:], q) if key is not None else self.selection(cls, p[1:], q, body)

        def entity(self, cls, key, rest, q):
            if key not in store.data[cls]:
                raise Fault(404, "Cannot find entity", 1542)
            if rest == ["photo"]:
                return store.data[cls][key]["photo"].encode("latin-1")
            if rest == ["describe"] and self.command == "POST":
                return {"result": "%s %s" % (cls, key)}
            if "$lock" in q:
                store.check_lock(cls, key, self.sid)
                if q["$lock"] == "true":
                    store.locks[cls, key] = self.sid
                else:
                    store.locks.pop((cls, key), None)
                return {"result": True, "__STATUS": {"success": True}}
            if q.get("$method") == "delete" and self.command == "POST":
                store.check_lock(cls, key, self.sid)
                del store.data[cls][key]
                return {"ok": True}
            return dict(store.render(cls, key, self.columns(q)), __entityModel=cls)

        @staticmethod
        def columns(q):
            return q["$attributes"].split(",") if "$attributes" in q else []

        def selection(self, cls, rest, q, body):
            if rest == ["$entityset", "$release"] and self.command == "POST":
                if store.legacy:
                    raise Fault(404)
                for sid in json.loads(body):
                    store.sets.pop(sid, None)
                return {"ok": True}
            if q.get("$method") == "update":
                items = json.loads(body)
                before = copy.deepcopy(store.data[cls])
                out = []
                for item in items if isinstance(items, list) else [items]:
                    try:
                        out.append(store.save(cls, item, self.sid))
                    except Fault as f:
                        if q.get("$atomic") == "true":
                            store.data[cls] = before
                            # as documented: a success flag with an error beside it
                            raise Fault(200, f.body["__ERROR"][0]["message"], f.body["__ERROR"][0]["errCode"])
                        raise
                return {"__ENTITIES": out} if isinstance(items, list) else out[0]
            if len(rest) == 3 and rest[1] == "$entityset":      # {class}/{function}/$entityset/{id}
                rest, on_set = rest[:1], rest[2]
                if on_set not in store.sets:
                    raise Fault(404, "Entity set not found", 1600)
                keys = list(store.sets[on_set])
            elif rest[:1] == ["$entityset"]:
                if rest[1] not in store.sets:
                    raise Fault(404, "Entity set not found", 1600)
                if q.get("$method") == "release":
                    del store.sets[rest[1]]
                    return {"ok": True}
                keys = list(store.sets[rest[1]])
                if "$logicOperator" in q:
                    if q["$otherCollection"] not in store.sets:
                        raise Fault(404, "Entity set not found", 1600)
                    other, op = store.sets[q["$otherCollection"]], q["$logicOperator"].upper()
                    if op == "INTERSECT":
                        return bool(set(keys) & set(other))
                    keys = {"AND": [k for k in keys if k in other], "EXCEPT": [k for k in keys if k not in other],
                            "OR": keys + [k for k in other if k not in keys]}[op]
                if q.get("$clean") == "true":
                    keys = [k for k in keys if k in store.data[cls]]
            else:
                keys = list(store.data[cls])
            if "$filter" in q:
                text = q["$filter"]
                text = re.sub(r"\\u([0-9a-fA-F]{4})", lambda m: chr(int(m[1], 16)), text)
                params = json.loads(q.get("$params", "[]"))
                keys = [k for k in keys if store.match(cls, store.data[cls][k], text, params)]
            if q.get("$method") == "delete" and self.command == "POST":
                for k in keys:
                    store.check_lock(cls, k, self.sid)
                for k in keys:
                    del store.data[cls][k]
                return {"ok": True}
            for part in reversed([o for o in q.get("$orderby", "").split(",") if o.strip()]):
                name, _, way = part.strip().partition(" ")
                keys.sort(key=lambda k: store.value(cls, store.data[cls][k], name), reverse=way.strip().lower() == "desc")
            if rest and not rest[0].startswith("$"):
                if self.command == "POST" and rest == ["headcount"]:
                    return {"result": len(keys)}
                values = [store.value(cls, store.data[cls][k], rest[0]) for k in keys]
                if q.get("$distinct") == "true":
                    return sorted(set(values))[:int(q.get("$top", 100))]
                f = q.get("$compute")
                if f:
                    return {"sum": sum, "count": len, "min": min, "max": max,
                            "average": lambda v: sum(v) / len(v)}[f](values)
                raise Fault(404)
            first, top = int(q.get("$skip", 0)), int(q.get("$top", 100))
            page = [store.render(cls, k, self.columns(q)) if k in store.data[cls] else None
                    for k in keys[first:first + top]]
            out = {"__entityModel": cls, "__COUNT": len(keys), "__SENT": len(page), "__FIRST": first, "__ENTITIES": page}
            if q.get("$queryplan") == "true":
                out["__queryPlan"] = {"item": "%s.%s" % (cls, q["$filter"])}
            if q.get("$querypath") == "true":
                out["__queryPath"] = {"steps": [{"description": q["$filter"], "time": 0, "recordsfounds": len(keys)}]}
            if q.get("$method") == "entityset":
                sid = uuid.uuid4().hex.upper()
                store.sets[sid] = keys
                out["__ENTITYSET"] = "/rest/%s/$entityset/%s" % (cls, sid)
            return out

    return Handler


class Server(ThreadingHTTPServer):
    request_queue_size = 128        # the default, 5, refuses some of many simultaneous clients on macOS


def serve(port=0, **options):
    store = Store(**options)
    server = Server(("127.0.0.1", port), make_handler(store))
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, store


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    server, _ = serve(int(args[0]) if args else 8111, legacy="--legacy" in sys.argv)
    print("mock 4D on http://127.0.0.1:%d" % server.server_port, flush=True)
    threading.Event().wait()
