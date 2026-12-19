"""Offline checks for a replacement app started by the macOS updater."""
import os
import pathlib
import subprocess
import unittest

LAUNCHER = (pathlib.Path(__file__).parents[1] / "bin/launch-codex-proxied.sh").read_text()
APP = "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"


def functions(start, end):
    return LAUNCHER[LAUNCHER.index(start + "() {"):LAUNCHER.index(end + "() {")]


class UpdateRecoveryTests(unittest.TestCase):
    def simulate(self, rows, *, build="2", answer="通过代理重启", scenario="ok"):
        # Exercise the real process-table parser and decision paths. No live
        # app, dialogs, signals or relay access are allowed in these tests.
        code = (functions("parse_pid", "parent_pid_for_pid") +
                functions("unproxied_update_pid", "quit_updated_app"))
        code = (code.replace("/bin/sleep ", ": ").replace(" 2>/dev/null", "")
                .replace("/usr/bin/osascript ", "dialog ")
                .replace('/bin/zsh "$SELF_PATH"', "launch"))
        harness = r'''
            set -u
            CHATGPT_BUNDLE_PREFIX="${CHATGPT_EXECUTABLE:h:h}/"
            CONFIG_PATH="config with spaces"
            installed_chatgpt_build() { print -r -- "$BUILD"; }
            all_bundle_processes() { print -r -- "$ROWS"; }
            process_identity_for_pid() { print "identity-$1-$epoch"; }
            log_warn() { :; }
            epoch=1
            dialog() {
              if [[ "$2" == "button returned"* ]]; then
                print -u2 "prompt"
                print -r -- "$ANSWER"
              else
                print -u2 "notice"
              fi
            }
            preflight() {
              [[ "$SCENARIO" == replace ]] && epoch=2
              [[ "$SCENARIO" != offline ]]
            }
            quit_updated_app() { print -u2 "quit $1"; }
            wait_clear() { [[ "$SCENARIO" != busy ]]; }
            launch() { print -u2 "launch $*"; }
            offer_update_recovery 1
        '''
        result = subprocess.run(
            ["/bin/zsh", "-f", "-c", code + harness], timeout=5, check=True,
            env=dict(os.environ, CHATGPT_EXECUTABLE=APP, BUILD=build,
                     ROWS=rows, ANSWER=answer, SCENARIO=scenario),
            capture_output=True, text=True)
        return result.stderr.splitlines()

    def test_no_dialog_on_ordinary_exit_or_ambiguous_relaunch(self):
        for rows in ("", "10\t" + APP + " --proxy-server=http://127.0.0.1:8888",
                     "10\t" + APP + "\n11\t" + APP, "10\t" + APP + "Helper"):
            with self.subTest(rows=rows):
                self.assertEqual(self.simulate(rows), [])
        self.assertEqual(self.simulate("10\t" + APP, build="1"), [])

    def test_confirmation_rechecks_session_and_never_forces_quit(self):
        rows = "10\t" + APP + "\n11\t" + APP + "Helper"
        for answer in ("稍后", ""):
            self.assertEqual(self.simulate(rows, answer=answer), ["prompt"])
        for scenario in ("replace", "offline"):
            self.assertEqual(self.simulate(rows, scenario=scenario), ["prompt", "notice"])
        self.assertEqual(self.simulate(rows, scenario="busy"), ["prompt", "quit 10", "notice"])
        self.assertEqual(self.simulate(rows), [
            "prompt", "quit 10", "launch --config config with spaces --launch-and-verify"])


if __name__ == "__main__":
    unittest.main()
