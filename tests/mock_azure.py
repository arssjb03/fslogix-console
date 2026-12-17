"""Stand-in for the Azure endpoints the collectors call: managed identity, Azure Files REST, Resource Graph, Graph and
Log Analytics. Log Analytics queries are run for real on the Kusto emulator. Used by run-tests.sh only."""
import datetime as dt, json, os, re, urllib.parse, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

KUSTO = os.environ.get("KUSTO", "http://localhost:8080")
NOW = dt.datetime.now(dt.timezone.utc)
DOM, OTHER = "S-1-5-21-111-222-333", "S-1-5-21-999-888-777"
iso = lambda mins: (NOW - dt.timedelta(minutes=mins)).strftime("%Y-%m-%dT%H:%M:%SZ")
sid = lambda i: f"{OTHER if i >= 90 else DOM}-{1000 + i}"
folder = lambda i: f"{sid(i)}_user{i}"
path = lambda i: f"{folder(i)}\\Profile_user{i}.VHDX"
FAIL = {"folder": None}

# user -> (client ip, opened minutes ago)
HANDLES = {1: ("10.0.0.1", 60), 2: ("10.0.0.2", 300), 3: ("10.0.0.2", 300), 4: ("10.0.0.4", 400), 5: ("10.0.0.3", 90), 6: ("10.0.0.1", 200),
           7: ("10.9.9.9", 30), 8: ("10.0.0.1", 100), 9: ("10.0.0.1", 3), 10: ("10.0.0.1", 5000),
           13: ("10.0.0.99", 60), 14: ("10.0.2.50", 60), 15: ("10.0.2.60", 120), 16: ("10.0.2.61", 30)}
FILES = {i: 10 for i in list(range(1, 17)) + [90, 91]}


def kusto(kind, csl):
    req = urllib.request.Request(f"{KUSTO}/v1/rest/{kind}", json.dumps({"db": "NetDefaultDB", "csl": csl}).encode(), {"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(req, timeout=60))["Tables"][0]


def seed(hb_shift=0):
    """Agent rows exactly as FslxAgent writes them. hb_shift makes every heartbeat older (a delayed pipeline)."""
    hosts = {"vda1": ("10.0.0.1", 2, 1440), "vda2": ("10.0.0.2", 40, 1440), "vda4": ("10.0.0.4", 300, 1440)}
    hosts.update({f"vda{i}": (f"10.0.1.{i}", 3, 1440) for i in range(5, 25)})
    claims = [("vda1", 1, "Profile", 5), ("vda5", 6, "Profile", 60), ("vda1", 11, "Profile", 60), ("vda5", 2, "None", 0), ("vda6", 12, "None", 0)]
    hb, ct = [], []
    for h, (ip, age, boot) in hosts.items():
        run = f"{h}|b|1"
        hb.append(f"datetime({iso(age + hb_shift)}),'{run}','{h.upper()}.corp.example','{ip}',datetime({iso(boot)}),'0.5.0','img-1'")
        for ch, u, typ, free in claims:
            if ch == h:
                p = f"{folder(u)}/Profile_user{u}.VHDX" if typ != "None" else ""
                ct.append(f"datetime({iso(age + hb_shift)}),'{run}','{typ}','stweu','Profiles','{p}','{sid(u)}','CORP\\\\user{u}',3,'Active',datetime({iso(70)}),datetime({iso(60)}),long(1000),long({free * 10}),''")
    kusto("mgmt", ".set-or-replace FSLx_AgentHeartbeat_CL <| datatable(TimeGenerated:datetime,RunId:string,HostFqdn:string,HostIps:string,BootTime:datetime,AgentVersion:string,ImageVersion:string)[" + ",".join(hb) + "]")
    kusto("mgmt", ".set-or-replace FSLx_AgentContainer_CL <| datatable(TimeGenerated:datetime,RunId:string,ContainerType:string,StorageAccount:string,Share:string,RelPath:string,UserSid:string,UserName:string,WinSessionId:int,SessionState:string,LogonTime:datetime,AttachTime:datetime,VolumeSizeBytes:long,VolumeFreeBytes:long,FslxError:string)[" + ",".join(ct) + "]")
    kusto("mgmt", f".set-or-replace Event <| datatable(TimeGenerated:datetime,EventLog:string,EventLevelName:string,Computer:string,EventID:int,RenderedDescription:string)[datetime({iso(20)}),'Microsoft-FSLogix-Apps/Operational','Error','VDA5.corp.example',26,'Attach failed',datetime({iso(20)}),'System','Error','VDA6.corp.example',1,'other']")


class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def send(self, body, kind="application/json", code=200):
        data = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", kind); self.send_header("Content-Length", str(len(data))); self.end_headers(); self.wfile.write(data)

    def do_GET(self):
        u = urllib.parse.urlparse(self.path); q = urllib.parse.parse_qs(u.query)
        if u.path == "/token": return self.send({"access_token": "t", "expires_on": str(int(NOW.timestamp()) + 7200)})
        if u.path == "/seed": seed(int(q.get("shift", ["0"])[0])); return self.send({"ok": 1})
        if u.path == "/fail": FAIL["folder"] = q.get("user", [None])[0]; return self.send({"ok": 1})
        if u.path == "/lock": HANDLES[int(q["user"][0])] = (q["ip"][0], int(q["min"][0])); return self.send({"ok": 1})
        if u.path == "/drop": FILES.pop(int(q["user"][0]), None); return self.send({"ok": 1})
        parts = [urllib.parse.unquote(p) for p in u.path.strip("/").split("/")]   # files/<account>/<share>[/dir]
        assert self.headers.get("x-ms-file-request-intent") == "backup", "OAuth calls need backup intent"
        share = parts[2]; xml = '﻿<?xml version="1.0" encoding="utf-8"?><EnumerationResults><Entries>{}</Entries><NextMarker>{}</NextMarker></EnumerationResults>'
        if q.get("comp") == ["listhandles"]:
            if share != "profiles": return self.send(xml.format("", ""), "application/xml")
            keys = list(HANDLES); page = keys[5:] if "marker" in q else keys[:5]                                     # two pages
            rows = "".join(f"<Handle><HandleId>{i}</HandleId><Path>{path(i)}</Path><ClientIp>{HANDLES[i][0]}:51234</ClientIp><OpenTime>{(NOW - dt.timedelta(minutes=HANDLES[i][1])).strftime('%a, %d %b %Y %H:%M:%S GMT')}</OpenTime></Handle>" for i in page)
            return self.send(xml.format(rows, "" if "marker" in q else "p2"), "application/xml")
        if len(parts) == 3:
            names = [folder(i) for i in FILES] + ["_quarantine"] if share == "profiles" else [folder(1)]
            return self.send(xml.format("".join(f"<Directory><Name>{n}</Name></Directory>" for n in names), ""), "application/xml")
        n = re.search(r"user(\d+)$", parts[3]).group(1); i = int(n)
        if FAIL["folder"] == n: return self.send("<Error/>", "application/xml", 403)
        f = lambda name, size, age: f"<File><Name>{name}</Name><Properties><Content-Length>{size}</Content-Length><CreationTime>2025-01-01T00:00:00Z</CreationTime><LastWriteTime>{iso(age * 1440)}</LastWriteTime></Properties></File>"
        body = f(f"Profile_user{i}.VHDX", 30 * 2**30 if i == 8 else 5 * 2**30, 200 if i == 7 else 0) + (f("Profile_user9_old.VHD", 2**30, 10) if i == 9 else "") + f("notes.txt", 10, 1)
        return self.send(xml.format(body, ""), "application/xml")

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "ResourceGraph" in self.path:
            vm = lambda n, ip, p="running", c="CAT-1": {"host": n, "region": "westeurope", "power": p, "catalog": c, "ips": ip}
            return self.send({"data": [vm("vda1", "10.0.0.1"), vm("vda2", "10.0.0.2"), vm("vda3", "10.0.0.3"), vm("vda99", "10.0.0.99", "deallocated"), vm("vda50", "10.0.2.50", "running", "CAT-2")] + [vm(f"vda{i}", f"10.0.1.{i}") for i in range(5, 25)]})
        if "$batch" in self.path:
            out = []
            for r in body["requests"]:
                i = int(re.search(r"-(\d+)'", r["url"]).group(1)) - 1000
                if i == 4: out.append({"id": r["id"], "status": 429, "body": {}}); continue
                user = [] if i in (3, 90, 91) else [{"userPrincipalName": f"user{i}@corp.example", "displayName": f"User {i}", "accountEnabled": i != 2, "onPremisesSamAccountName": f"user{i}", "onPremisesDomainName": "corp.example"}]
                out.append({"id": r["id"], "status": 200, "body": {"value": user}})
            return self.send({"responses": out})
        t = kusto("query", body["query"])
        return self.send({"tables": [{"columns": [{"name": c["ColumnName"]} for c in t["Columns"]], "rows": t["Rows"]}]})


ThreadingHTTPServer(("0.0.0.0", 8099), H).serve_forever()
