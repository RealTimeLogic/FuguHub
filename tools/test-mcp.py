"""Exercise the full and core cms.zip deployments with Mako on loopback."""

from concurrent.futures import ThreadPoolExecutor
import http.client
import json
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
VERSION = "2026-07-28"
PREFIX = "io.modelcontextprotocol/"
HOST = "127.0.0.1"


class PackagedMcp(unittest.TestCase):
    def start(self, package, mount):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        stage = Path(temp.name)
        shutil.copyfile(ROOT / package / "cms.zip", stage / "cms.zip")
        with socket.socket() as sock:
            sock.bind((HOST, 0))
            self.port = sock.getsockname()[1]
        (stage / "mako.conf").write_text(
            f"host='{HOST}'\nport={self.port}\nsslport=0\nhome='./'\n", encoding="ascii"
        )
        self.path = f"/{mount}/mcp/" if mount else "/mcp/"
        self.token = secrets.token_hex(24)
        process = subprocess.Popen(
            ["mako", "-c", "mako.conf", f"-l{mount}::cms.zip",
             "-credentials", "tester:" + secrets.token_hex(12), "-token", self.token],
            cwd=stage, creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        self.addCleanup(process.wait, timeout=10)
        self.addCleanup(process.terminate)
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and process.poll() is None:
            try:
                with socket.create_connection((HOST, self.port), timeout=1):
                    return
            except OSError:
                time.sleep(0.1)
        self.fail(f"Mako failed to start for {package}")

    def request(self, verb, expected, headers, body=None):
        conn = http.client.HTTPConnection(HOST, self.port, timeout=10)
        try:
            conn.request(verb, self.path, body, headers)
            response = conn.getresponse()
            data = response.read()
            self.assertEqual(response.status, expected, data[:300])
            self.assertIsNone(response.getheader("Mcp-Session-Id"))
            return json.loads(data) if data else None
        finally:
            conn.close()

    def rpc(self, method, params=None, *, version=VERSION, headers=None, error=None):
        fields = dict(params or {})
        fields["_meta"] = {
            PREFIX + "protocolVersion": version,
            PREFIX + "clientCapabilities": {},
            PREFIX + "clientInfo": {"name": "FuguHub tests", "version": "1"},
        }
        request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": fields}
        http = {
            "Authorization": "Bearer " + self.token,
            "Accept": "application/json, text/event-stream",
            "Content-Type": "application/json",
            "MCP-Protocol-Version": version,
            "Mcp-Method": method,
        }
        if method in ("tools/call", "prompts/get", "resources/read"):
            http["Mcp-Name"] = fields["uri" if method == "resources/read" else "name"]
        http.update(headers or {})
        message = self.request("POST", error[0] if error else 200, http, json.dumps(request))
        if error:
            self.assertEqual(message["error"]["code"], error[1])
            return
        self.assertEqual(message["id"], 1)
        result = message["result"]
        self.assertEqual(result["resultType"], "complete")
        self.assertEqual(result["_meta"][PREFIX + "serverInfo"]["name"], "FuguHub")
        return result

    def check_deployment(self):
        # Every call uses a new connection. Tools work even before discovery.
        tool = {"name": "getCapabilities", "arguments": {}}
        caps = self.rpc("tools/call", tool)["structuredContent"]
        self.assertEqual(caps["cms"]["mcpProtocolVersion"], VERSION)
        self.assertEqual(caps["cms"]["mcpApiVersion"], "0.8.0")
        self.assertEqual(caps["runtime"]["mcpPath"], self.path)
        self.assertNotIn("sessions", caps["limits"])
        self.assertEqual(self.rpc("server/discover")["supportedVersions"], [VERSION])
        names = {t["name"] for t in self.rpc("tools/list")["tools"]}
        self.assertTrue({"createContent", "getCapabilities", "readRuntimeTrace"} <= names)
        instructions = self.rpc("resources/read", {"uri": "fuguhub://instructions"})
        self.assertIn(VERSION, instructions["contents"][0]["text"])
        self.assertTrue(self.rpc("prompts/list")["prompts"])

        self.rpc("initialize", error=(404, -32601))
        self.rpc("tools/list", version="2025-11-25", error=(400, -32022))
        self.rpc("tools/call", tool, headers={"Mcp-Name": "wrong"}, error=(400, -32020))
        self.rpc("tools/list", headers={"Authorization": "Bearer wrong"}, error=(403, -32001))
        self.rpc("tools/list", headers={"Origin": "https://example.org"}, error=(403, -32001))
        self.request("OPTIONS", 204, {"Origin": "http://localhost:6274"})
        for verb in ("GET", "DELETE"):
            self.request(verb, 405, {"Authorization": "Bearer " + self.token})

    def call(self, name, **args):
        result = self.rpc("tools/call", {"name": name, "arguments": args})
        self.assertFalse(result.get("isError"), result.get("content"))
        return result["structuredContent"]

    def test_menu_and_redirects(self):
        self.start("deploy-core", "site")
        for path in ("one/", "sub/one/"):
            self.call("createContent", type="post", path="/" + path, title=path,
                      bodyHtml="<p>Article</p>", publish=True)
            self.call("setRedirect", fromPath="/from/" + path, toPath="/blog/" + path)
        self.call("setRedirect", fromPath="/fixed/", toPath="/blog/other/")
        item = self.call("createMenuItem", label="Article", url="/blog/one/", hidden=True)
        self.assertTrue(item["hidden"])

        for base in ("/blog/sub/", "/", "/blog/"):
            self.call("updateSettings", blogBasePath=base)
            targets = {r["from_path"]: r["to_path"] for r in self.call("listRedirects")["redirects"]}
            self.assertEqual(targets["/from/one/"], base + "one/")
            self.assertEqual(targets["/from/sub/one/"], base + "sub/one/")
            self.assertEqual(targets["/fixed/"], "/blog/other/")
            menus = self.call("listMenus")["menus"]
            entry = next(i for menu in menus for i in menu["items"] if i["id"] == item["id"])
            self.assertEqual(entry["url"], base + "one/")
        self.assertFalse(self.call("updateMenuItem", id=item["id"], hidden=False)["hidden"])

    def test_content_reads(self):
        self.start("deploy-core", "site")

        call = self.call

        def page(path, headers=None):
            conn = http.client.HTTPConnection(HOST, self.port, timeout=10)
            try:
                conn.request("GET", "/site/" + path, headers=headers or {})
                resp = conn.getresponse()
                return resp.status, resp.headers, resp.read()
            finally:
                conn.close()

        for name in ("A_", "AX", "last"):
            item = call("createContent", type="page", title=name,
                        path=f"/samples/{name}/", bodyHtml="<p>Content</p>", publish=True)
            if name == "A_":
                first_id = item["id"]
        args = dict(sort="path", direction="asc", pathPrefix="/samples/", limit=1)
        first = call("listContent", **args)
        second = call("listContent", **args, cursor=first["nextCursor"])
        self.assertEqual(first["items"][0]["title"], "AX")
        self.assertEqual(second["items"][0]["title"], "A_")
        batch = call("getContentBatch", ids=[first_id, first_id], paths=["/samples/A_/"])
        self.assertEqual((batch["requested"], batch["found"], batch["missing"]), (3, 1, 0))
        self.assertNotIn("bodyHtml", batch["items"][0])
        self.assertEqual(call("getContentDependencies", id=first_id)["childContent"], [])

        status, headers, _ = page("samples/A_/")
        self.assertEqual(status, 200)
        tag = headers["ETag"]
        self.assertTrue(tag)
        self.assertEqual(page("samples/A_/", {"If-None-Match": "bad" + tag})[0], 200)
        self.assertEqual(page("samples/A_/", {"If-None-Match": '"old", ' + tag[2:]})[0], 304)
        self.assertEqual(page("absent/", {"If-None-Match": "*"})[0], 404)
        self.assertNotIn("Content-Encoding", page("samples/A_/", {"Accept-Encoding": "deflate;Q=0"})[1])

        call("createContent", type="post", path="/annual/", title="Annual report",
             terms=[dict(type="category", name="Archive year", slug="2048")],
             bodyHtml="<p>Annual</p>", publish=True)
        status, _, body = page("blog/category/2048/")
        self.assertEqual(status, 200)
        self.assertIn(b"Annual report", body)

        call("createContent", type="page", path="/private-request/", title="Isolation",
             renderMode="lsp", publish=True,
             bodyHtml='<?lsp marker = request:header("X-Marker"); ba.sleep(15); response:write(marker) ?>')

        def verify(i):
            marker = "request-%03d-end" % i
            status, _, body = page("private-request/", {"X-Marker": marker})
            self.assertEqual(status, 200)
            self.assertIn(marker.encode(), body)
        with ThreadPoolExecutor(6) as workers:
            list(workers.map(verify, range(18)))

    def test_full(self):
        self.start("deploy", "")
        self.check_deployment()

    def test_core(self):
        self.start("deploy-core", "site")
        self.check_deployment()


if __name__ == "__main__":
    unittest.main(verbosity=2)
