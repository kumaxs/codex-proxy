"""Offline tests for menu-state attribution and the paired relay."""
import asyncio
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


def module(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "app" / (name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


status, link = module("status"), module("link")
PROFILE = dict(role="gateway", folder="test-link", label="link", peer="Peer", name="Mac",
               linkPort=33450, upnetPort=33451, client="100.64.0.1", server="100.64.0.2")
JOBS = {"link": 10, status.RELAY: 11}
LOCAL = "127.0.0.1"


def row(pid, name, src, dst=None):
    end, state = ("->" + dst, "ESTABLISHED") if dst else ("", "LISTEN")
    return f"p{pid}\nc{name}\nf12\nn{src}{end}\nTST={state}\nTQR=0\n"


class MenuTests(unittest.TestCase):
    def summary(self, raw, role="gateway", jobs=JOBS):
        paths = {21: "/Applications/Antigravity.app/Contents/Resources/bin/language_server",
                 22: "/Applications/Gemini.app/Contents/MacOS/Gemini"}
        with patch.object(status, "totals", return_value=""):
            return status.summarize(raw, paths, jobs, dict(PROFILE, role=role),
                                    33451 if role == "gateway" else 33450, 33452)

    def test_gateway_excludes_second_leg_and_inbound_socket(self):
        raw = row(10, "Python", "100.64.0.2:33450")
        raw += row(10, "Python", "100.64.0.2:33450", "100.64.0.1:40000")
        raw += row(10, "Python", LOCAL + ":40700", LOCAL + ":33451")
        raw += row(12, "Upnet", LOCAL + ":33451")
        raw += row(11, "Python", LOCAL + ":33452")
        raw += row(11, "Python", LOCAL + ":40701", LOCAL + ":33451")
        raw += row(21, "language_server", LOCAL + ":40702", LOCAL + ":33452")
        raw += row(28, "other", LOCAL + ":40703", LOCAL + ":33451")
        raw += row(28, "other", LOCAL + ":40704", LOCAL + ":33451").replace("ESTABLISHED", "CLOSE_WAIT")
        raw += row(29, "unrelated", LOCAL + ":40600", "192.0.2.1:33451")
        result = self.summary(raw)
        self.assertTrue(result["linked"] and result["relayOK"] and result["upstream"])
        self.assertEqual(result["linkCount"], 1)
        self.assertEqual({a["name"]: a["count"] for a in result["services"] if a["count"]},
                         {"Antigravity": 1, "other": 1})
        gemini = next(a for a in result["services"] if a["name"] == "Gemini")
        self.assertTrue(gemini["running"])
        self.assertEqual(gemini["count"], 0)

    def test_client_listener_ownership_and_mix(self):
        raw = row(10, "Python", LOCAL + ":33450")
        raw += row(10, "Python", "100.64.0.1:40000", "100.64.0.2:33450")
        raw += row(22, "Gemini", LOCAL + ":40700", LOCAL + ":33450")
        raw += row(22, "Gemini", LOCAL + ":40701", LOCAL + ":33452")
        result = self.summary(raw, "client")
        self.assertEqual(result["linkCount"], 1)
        self.assertTrue(result["upstream"])
        self.assertFalse(result["relayOK"])
        self.assertEqual(next(a for a in result["services"] if a["name"] == "Gemini")["ports"], "33450 / 33452")
        self.assertFalse(self.summary(raw, "client", {"link": 40})["upstream"])

    def test_role_restrictions(self):
        routes = link.routes(PROFILE)
        self.assertEqual(routes["client"][0], (LOCAL, 33450))
        self.assertEqual(routes["gateway"][1], PROFILE["client"])
        self.assertEqual(routes["gateway"][2], (LOCAL, 33451))
        for updates in (dict(server="0.0.0.0"), dict(client=PROFILE["server"]), dict(linkPort=0)):
            with self.assertRaises(ValueError):
                link.routes(dict(PROFILE, **updates))

    def test_health_requires_expected_response(self):
        with patch.object(status, "endpoints", return_value=("http://localhost:33451", 33451, 33452, {}, True)):
            with patch.object(status, "run", return_value="200"):
                with self.assertRaises(RuntimeError):
                    status.check()
            with patch.object(status, "run", return_value="204"):
                self.assertGreaterEqual(status.check(), 0)


class RelayTests(unittest.IsolatedAsyncioTestCase):
    async def test_forward_close_and_unapproved_peer(self):
        async def echo(reader, writer):
            data = await reader.read()
            writer.write(data.upper())
            await writer.drain()
            writer.close()

        server = await asyncio.start_server(echo, LOCAL, 0)
        async with server:
            for allowed in (LOCAL, "192.0.2.9"):
                route = (None, allowed, server.sockets[0].getsockname(), LOCAL)
                gateway = await asyncio.start_server(lambda r, w: link.accept(r, w, route), LOCAL, 0)
                async with gateway:
                    r, w = await asyncio.open_connection(*gateway.sockets[0].getsockname())
                    if allowed == LOCAL:
                        w.write(b"hello")
                        await w.drain()
                        w.write_eof()
                    expected = b"HELLO" if allowed == LOCAL else b""
                    self.assertEqual(await asyncio.wait_for(r.read(), 3), expected)
                    w.close()
                    await w.wait_closed()
                    if link.connections:
                        await asyncio.wait_for(asyncio.gather(*link.connections), 3)
                    self.assertEqual(link.stats["open"], 0)
        self.assertEqual(link.stats["rejected"], 1)

class RoutePolicyTests(unittest.TestCase):
    def test_client_background_policy_only_for_matching_full_passthrough(self):
        import json
        import subprocess
        import tempfile
        text = (ROOT / "bin/launch-antigravity-proxied.sh").read_text()
        policy = text[text.index("readonly PROFILE="):text.index("readonly UPSTREAM_HOST=")]
        with tempfile.TemporaryDirectory() as root:
            (Path(root) / "config").mkdir()
            for role, port, mode, direct in (("client", 33450, ".*:443$", True),
                                             ("client", 33451, ".*:443$", False),
                                             ("gateway", 33450, ".*:443$", False),
                                             ("client", 33450, "example", False)):
                (Path(root) / "config/route.json").write_text(json.dumps(dict(PROFILE, role=role)))
                url = f"http://127.0.0.1:{port}"
                output = subprocess.check_output(["/bin/zsh", "-c", policy + 'print -r -- "$RELAY_URL"'],
                    env={"CODEX_PROXY_RUNTIME_HOME": root, "CODEX_PROXY_PASSTHROUGH_REGEX": mode,
                         "UPSTREAM_URL": url, "CODEX_PROXY_RELAY_URL": "relay"}, text=True)
                self.assertEqual(output.strip(), url if direct else "relay")
