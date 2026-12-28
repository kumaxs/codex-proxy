"""Guard live relay startup and process verification against observed regressions."""
import pathlib
import plistlib
import os
import socketserver
import tempfile
import threading
import subprocess
import unittest

ROOT = pathlib.Path(__file__).parents[1]
RELAY = (ROOT / "bin/start-relay.sh").read_text()
LAUNCHER = (ROOT / "bin/launch-codex-proxied.sh").read_text()
ANTIGRAVITY_LAUNCHER = (ROOT / "bin/launch-antigravity-proxied.sh").read_text()
ANTIGRAVITY_APP = (ROOT / "app/Antigravity-Proxy.js").read_text()
ANTIGRAVITY_BUILDER = (ROOT / "scripts/build-antigravity-app.sh").read_text()


class RelayRegressionTests(unittest.TestCase):
    def test_log_permission_octal_is_exact(self):
        self.assertIn("mode_decimal=$((8#$mode))", RELAY)
        self.assertIn("if (( mode_decimal != 8#600 )); then", RELAY)
        proc = subprocess.run(
            ["/bin/zsh", "-c",
             'set -u; for mode in 600 644 400; do '
             'mode_decimal=$((8#$mode)); '
             'if (( mode_decimal != 8#600 )); then print reject; else print accept; fi; '
             'done'],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(proc.stdout.splitlines(), ["accept", "reject", "reject"])

    def test_lsof_no_match_is_safe_under_zsh(self):
        self.assertIn('lsof -w -nP', RELAY)
        self.assertIn('if (( lsof_rc == 1 )) && [[ -z "$lsof_output" ]]; then', RELAY)
        self.assertNotIn('(( lsof_rc == 1 && -z "$lsof_output" ))', RELAY)
        proc = subprocess.run(
            ["/bin/zsh", "-c",
             'set -u; lsof_rc=1; lsof_output=""; '
             'if (( lsof_rc == 1 )) && [[ -z "$lsof_output" ]]; then '
             'print no-listener; else exit 7; fi'],
            capture_output=True, text=True, check=True,
        )
        self.assertEqual(proc.stdout.strip(), "no-listener")

    def test_healthy_relay_is_reused_without_a_restart(self):
        self.assertIn("RESTART_RELAY=0", RELAY)
        self.assertIn("--restart)", RELAY)
        self.assertIn(
            "job_loaded == 1 && ${#listener_pids[@]} == 1 && RESTART_RELAY == 0",
            RELAY,
        )
        self.assertIn(
            'if verify_active_relay; then\n    print "[INFO] Relay is healthy',
            RELAY,
        )
        self.assertLess(
            RELAY.index('if verify_active_relay; then\n    print "[INFO] Relay is healthy'),
            RELAY.index("if ! ensure_chatgpt_bundle_clear; then"),
        )
        self.assertIn('if ! /bin/launchctl kickstart -k "$SERVICE_TARGET"', RELAY)
        self.assertIn("for attempt in {1..60}; do", RELAY)
        self.assertIn("/bin/sleep 1", RELAY)

    def test_relay_raises_only_its_own_fd_limit(self):
        relay_worker = (ROOT / "bin/relay.sh").read_text()
        self.assertIn("ulimit -Sn 4096", relay_worker)
        self.assertIn("using the inherited limit", relay_worker)

    def test_build_verification_uses_existing_exact_env_check(self):
        self.assertIn(
            'command_has_exact_env "$env_command" "CODEX_PROXY_APP_BUILD" "$installed_build"',
            LAUNCHER,
        )
        self.assertNotIn("env_value", LAUNCHER)



class LocalHealthTests(unittest.TestCase):
    def test_start_relay_and_launcher_keep_remote_probes_opt_in(self):
        self.assertIn('"$HEALTH_SCRIPT" --config "$CONFIG_PATH" --local-only', RELAY)
        self.assertNotIn('"$HEALTH_SCRIPT" --config "$CONFIG_PATH" --http-only', RELAY)
        self.assertIn('if [[ "$full_diagnostics" == "true" ]]; then', LAUNCHER)
        self.assertIn('[[ "$installed_build" == "$LEGACY_PAGES_BUILD" ]]', LAUNCHER)
        self.assertNotIn('Pages adapter is unsupported on this ChatGPT build', LAUNCHER)
        self.assertIn('preflight) preflight true', LAUNCHER)
        self.assertNotIn('probe_websocket_upgrade "chatgpt.com root"',
                         (ROOT / "bin/proxy-health.sh").read_text())

    def test_modern_launch_does_not_depend_on_legacy_page_companion(self):
        launch = LAUNCHER[LAUNCHER.index("launch_chatgpt() {"):LAUNCHER.index("\npreflight() {")]
        for build in ("12776", "24141", "28661", "99999"):
            with self.subTest(build=build), tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
                root = pathlib.Path(tmp)
                bundle = root / "ChatGPT Test.app"
                app = bundle / "Contents/MacOS/ChatGPT"
                app.parent.mkdir(parents=True)
                app.touch(mode=0o700)
                (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable": app.name}))
                opener = root / "open"
                helper = root / "python3"
                for executable, marker in ((opener, "NATIVE"), (helper, "LEGACY")):
                    executable.write_text('#!/bin/sh\nprintf "%s\\n" "' + marker +
                                          '" "$@" "$HTTP_PROXY" "$HTTPS_PROXY" "${ALL_PROXY-unset}"\n')
                    executable.chmod(0o700)
                config = (ROOT / "lib/config.sh").read_text()
                native = config[config.index("codex_proxy_open_app() {"):].replace("/usr/bin/open", f'"{opener}"')
                log = root / "launch.log"
                env = {**os.environ, "ALL_PROXY": "unwanted", "TEST_BUILD": build, "CHATGPT_EXECUTABLE": str(app),
                       "CODEX_PROXY_MITMDUMP_PATH": str(root / "mitmdump"),
                       "SCRIPT_DIR": str(root), "CODEX_PROXY_RUNTIME_HOME": str(root),
                       "BROWSER_PROXY_URL": "http://127.0.0.1:29858",
                       "RELAY_URL": "http://127.0.0.1:29760",
                       "RELAY_CA": "/etc/ssl/cert.pem", "NO_PROXY_VALUE": "localhost,127.0.0.1,::1",
                       "LAUNCHER_LOG": str(log)}
                subprocess.run(["/bin/zsh", "-c",
                                'set -u; LEGACY_PAGES_BUILD=12776; CLEAR_PROXY_ENV_ARGS=(); '
                                'installed_chatgpt_build() { print -r -- "$TEST_BUILD"; };\n'
                                + native + "\n" + launch + '\nlaunch_chatgpt; wait'],
                               env=env, check=True, timeout=10)
                output = log.read_text()
                self.assertTrue(output.startswith("LEGACY\n" if build == "12776" else "NATIVE\n"), output)
                self.assertIn("--proxy-server=http://127.0.0.1:29858", output)
                self.assertIn("http://127.0.0.1:29760", output)
                if build != "12776":
                    args = output.splitlines()
                    self.assertIn("-W", args)
                    self.assertEqual(args[args.index("-a") + 1], str(bundle))
                    self.assertEqual(args[args.index("--args") + 1], "--proxy-server=http://127.0.0.1:29858")
                    for value in ("HTTP_PROXY=http://127.0.0.1:29760", "CODEX_APP_SERVER_FORCE_CLI=1",
                                  "CODEX_PROXY_APP_BUILD=" + build):
                        self.assertEqual(args[args.index(value) - 1], "--env")
                    self.assertEqual(args[-1], "unset")


    def test_local_checks_work_without_remote_http_and_reject_invalid_local_state(self):
        # Dummy listening sockets close immediately: TCP is available, HTTP is not.
        class CloseConnection(socketserver.BaseRequestHandler):
            def handle(self):
                pass

        with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
            root = pathlib.Path(tmp)
            for relative in ("mitmdump", "ChatGPT.app/Contents/MacOS/ChatGPT",
                             "ChatGPT.app/Contents/Resources/codex-cli/bin/codex"):
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
                path.chmod(0o700)
            ca = root / "mitmproxy/mitmproxy-ca-cert.pem"
            ca.parent.mkdir()
            cfg = root / "config.conf"
            with socketserver.TCPServer(("127.0.0.1", 0), CloseConnection) as upstream, \
                 socketserver.TCPServer(("127.0.0.1", 0), CloseConnection) as relay:
                for server in (upstream, relay):
                    threading.Thread(target=server.serve_forever, daemon=True).start()
                try:
                    cfg.write_text(f"UPSTREAM_PROXY_URL=http://127.0.0.1:{upstream.server_address[1]}\n"
                                   f"LISTEN_HOST=127.0.0.1\nLISTEN_PORT={relay.server_address[1]}\n"
                                   f"MITMDUMP_PATH={root / 'mitmdump'}\n"
                                   f"CHATGPT_APP_PATH={root / 'ChatGPT.app/Contents/MacOS/ChatGPT'}\n"
                                   "PASSTHROUGH_REGEX=\n")
                    cfg.chmod(0o600)
                    def run(mode):
                        return subprocess.run(
                            ["/bin/zsh", str(ROOT / "bin/proxy-health.sh"),
                             "--config", str(cfg), mode],
                            env={**os.environ, "CODEX_PROXY_HOME": str(root)},
                            capture_output=True, text=True, timeout=25)
                    ca.write_bytes(pathlib.Path("/etc/ssl/cert.pem").read_bytes())
                    local = run("--local-only")
                    self.assertEqual(local.returncode, 0, local.stderr)
                    remote = run("--http-only")
                    self.assertNotEqual(remote.returncode, 0, remote.stdout)
                    ca.write_text("not a certificate")
                    self.assertNotEqual(run("--local-only").returncode, 0)
                    ca.unlink()
                    self.assertNotEqual(run("--local-only").returncode, 0)
                    ca.write_bytes(pathlib.Path("/etc/ssl/cert.pem").read_bytes())
                    relay.shutdown()
                    relay.server_close()
                    result = run("--local-only")
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("not listening", result.stderr)
                finally:
                    upstream.shutdown()
                    relay.shutdown()

class AntigravityProxyRegressionTests(unittest.TestCase):
    def test_launcher_routes_browser_and_node_background_traffic(self):
        self.assertIn('codex_proxy_open_app "$APP_EXECUTABLE" launch', ANTIGRAVITY_LAUNCHER)
        self.assertNotIn('/usr/bin/nohup', ANTIGRAVITY_LAUNCHER)
        self.assertIn('"--proxy-server=$UPSTREAM_URL"', ANTIGRAVITY_LAUNCHER)
        self.assertIn('CODEX_PROXY_APP_BUILD="$APP_BUILD"', ANTIGRAVITY_LAUNCHER)
        self.assertIn('HTTP_PROXY="$RELAY_URL"', ANTIGRAVITY_LAUNCHER)
        self.assertIn('HTTPS_PROXY="$RELAY_URL"', ANTIGRAVITY_LAUNCHER)
        self.assertIn("NODE_USE_ENV_PROXY=1", ANTIGRAVITY_LAUNCHER)
        self.assertIn('NODE_EXTRA_CA_CERTS="$RELAY_CA"', ANTIGRAVITY_LAUNCHER)
        self.assertIn('NO_PROXY="$NO_PROXY_VALUE"', ANTIGRAVITY_LAUNCHER)

    def test_launcher_fails_closed_if_proxy_or_app_is_unavailable(self):
        self.assertIn("check_listeners || exit 1", ANTIGRAVITY_LAUNCHER)
        self.assertIn('if MAIN_PID="$(main_pid)"; then', ANTIGRAVITY_LAUNCHER)
        self.assertIn('[[ -x "$APP_EXECUTABLE" ]]', ANTIGRAVITY_LAUNCHER)
        self.assertIn("--status", ANTIGRAVITY_LAUNCHER)

    def test_language_server_must_keep_the_managed_proxy(self):
        start = ANTIGRAVITY_LAUNCHER.index("proxy_env_matches() {")
        end = ANTIGRAVITY_LAUNCHER.index("check_listeners() {")
        verify = ANTIGRAVITY_LAUNCHER[start:end].replace("/bin/ps ", "mock_ps ").replace(
            "/usr/bin/pgrep ", "mock_pgrep ")
        script = """
            set -u
            RELAY_URL=http://127.0.0.1:33452
            UPSTREAM_URL=http://127.0.0.1:33451
            NO_PROXY_VALUE=localhost,127.0.0.1,::1
            log_error() { print -u2 -- "$*"; }
            log_info() { print -- "$*"; }
            mock_pgrep() { [[ "$1 $2" == "-P 101" ]] && print 102; }
            mock_ps() {
                if [[ "$1" == -p ]]; then print -- "app --proxy-server=$UPSTREAM_URL"
                elif [[ "$3" == 101 ]]; then print -- "$MAIN_ENV"
                else print -- "$SERVER_ENV"; fi
            }
        """ + verify + '\nverify_running 101'
        managed = ("HTTP_PROXY=http://127.0.0.1:33452 HTTPS_PROXY=http://127.0.0.1:33452 "
                   "http_proxy=http://127.0.0.1:33452 https_proxy=http://127.0.0.1:33452 "
                   "NODE_USE_ENV_PROXY=1 NO_PROXY=localhost,127.0.0.1,::1 no_proxy=localhost,127.0.0.1,::1")
        for server in (managed, managed.replace("33452", "33451"),
                       managed + " ALL_PROXY=socks5://127.0.0.1:33453", managed + ",.example.org", ""):
            with self.subTest(server=server):
                result = subprocess.run(
                    ["/bin/zsh", "-c", script], capture_output=True, text=True,
                    env={**os.environ, "MAIN_ENV": managed, "SERVER_ENV": server})
                self.assertEqual(result.returncode, 0 if server == managed else 1, result.stderr)
                if server != managed:
                    self.assertIn("language_server PID 102", result.stderr)

    def test_antigravity_launcher_has_valid_zsh_syntax(self):
        subprocess.run(
            ["/bin/zsh", "-n", str(ROOT / "bin/launch-antigravity-proxied.sh")],
            capture_output=True, text=True, check=True,
        )

    def test_gui_wrapper_enables_shell_runner_and_pins_runtime_home(self):
        self.assertIn("shellRunner.includeStandardAdditions = true", ANTIGRAVITY_APP)
        self.assertIn("CODEX_PROXY_HOME=", ANTIGRAVITY_APP)
        self.assertIn("launch-antigravity-proxied.sh", ANTIGRAVITY_APP)

    def test_app_builder_syntax_and_replace_rollback_are_present(self):
        subprocess.run(
            ["/bin/zsh", "-n", str(ROOT / "scripts/build-antigravity-app.sh")],
            capture_output=True, text=True, check=True,
        )
        self.assertIn("--replace", ANTIGRAVITY_BUILDER)
        self.assertIn("failed to restore the previous app bundle", ANTIGRAVITY_BUILDER)


if __name__ == "__main__":
    unittest.main()
