"""Tests for scripts/agent-claim.sh.

A fake ``gh`` on PATH keeps the issue's comments, labels, and timeline in a
state file, applies the script's writes to it, and runs ``--jq`` filters
through the real ``jq``. The tests check the result line the script prints and
the state it leaves behind.

Run with: python3 -m unittest discover -s scripts -p 'test_*.py'
"""
import datetime
import json
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPTS_DIR = os.path.dirname(os.path.abspath(__file__))
CLAIM = os.path.join(SCRIPTS_DIR, "agent-claim.sh")
BASH = shutil.which("bash")
JQ = shutil.which("jq")

FAKE_GH = r'''#!/usr/bin/env python3
import json, os, subprocess, sys

path = os.environ["CLAIM_STATE"]
with open(path) as handle:
    state = json.load(handle)
fail = set(filter(None, os.environ.get("FAKE_GH_FAIL", "").split(",")))


def save():
    with open(path, "w") as handle:
        json.dump(state, handle)


def out(payload, rest):
    if "--jq" in rest:
        result = subprocess.run([os.environ["JQ"], "-r", rest[rest.index("--jq") + 1]],
                                input=json.dumps(payload), capture_output=True, text=True)
        if result.returncode != 0:
            sys.exit("jq failed: " + result.stderr)
        sys.stdout.write(result.stdout)
    else:
        sys.stdout.write(json.dumps(payload) + "\n")


args = sys.argv[1:]
if args[:2] == ["repo", "view"]:
    sys.stdout.write(state["repo"] + "\n")
    sys.exit(0)
if args[:2] == ["api", "user"]:
    out({"login": state["agent"]}, args)
    sys.exit(0)
if args[0] != "api":
    sys.exit("fake gh: unexpected call %r" % args)

method, fields, rest = "GET", {}, []
i = 1
while i < len(args):
    arg = args[i]
    if arg == "-X":
        method = args[i + 1]; i += 2; continue
    if arg in ("-f", "-F"):
        key, _, value = args[i + 1].partition("=")
        fields.setdefault(key, []).append(value); i += 2; continue
    if arg == "--paginate":
        i += 1; continue
    rest.append(arg); i += 1
endpoint = rest[0].split("?")[0]
prefix = "repos/%s/issues/" % state["repo"]
assert endpoint.startswith(prefix), endpoint
tail = endpoint[len(prefix):].split("/")
key = "%s %s" % (method, "/".join(["N" if p.isdigit() else p for p in tail]))
if key in fail:
    sys.exit("fake gh: %s failed on request" % key)

if tail[0] == "comments":
    comment = next(c for c in state["comments"] if c["id"] == int(tail[1]))
    if method == "PATCH":
        comment["body"] = fields["body"][0]
        state["timeline"].append({"event": "edited_comment", "id": comment["id"]})
        save()
    out(comment, rest)
elif len(tail) == 1:
    out({"number": int(tail[0]), "labels": [{"name": n} for n in state["labels"]]}, rest)
elif tail[1] == "comments":
    if method == "POST":
        comment = {"id": state["next_id"], "user": {"login": state["agent"]},
                   "body": fields["body"][0]}
        state["next_id"] += 1
        state["comments"].append(comment)
        state["timeline"].append({"event": "commented", "id": comment["id"]})
        save()
        out(comment, rest)
    else:
        out(state["comments"], rest)
elif tail[1] == "labels":
    if method == "POST":
        for name in fields["labels[]"]:
            if name not in state["labels"]:
                state["labels"].append(name)
                state["timeline"].append({"event": "labeled", "label": {"name": name}})
    elif method == "PUT":
        new = fields.get("labels[]", [])
        for name in new:
            if name not in state["labels"]:
                state["timeline"].append({"event": "labeled", "label": {"name": name}})
        for name in state["labels"]:
            if name not in new:
                state["timeline"].append({"event": "unlabeled", "label": {"name": name}})
        state["labels"] = list(new)
    elif method == "DELETE":
        state["labels"].remove(tail[2])
        state["timeline"].append({"event": "unlabeled", "label": {"name": tail[2]}})
    save()
    out([{"name": n} for n in state["labels"]], rest)
elif tail[1] == "timeline":
    # FAKE_GH_ON_TIMELINE=add:NAME or remove:NAME changes a label while the
    # timeline is read, as someone else would between the script's reads.
    change = os.environ.get("FAKE_GH_ON_TIMELINE", "")
    snapshot = list(state["timeline"])
    if change:
        action, _, name = change.partition(":")
        if action == "add":
            state["labels"].append(name)
            state["timeline"].append({"event": "labeled", "label": {"name": name}})
        else:
            state["labels"].remove(name)
            state["timeline"].append({"event": "unlabeled", "label": {"name": name}})
        save()
    out(snapshot, rest)
else:
    sys.exit("fake gh: unexpected endpoint %s" % endpoint)
'''


def iso(minutes):
    moment = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(minutes=minutes)
    return moment.strftime("%Y-%m-%dT%H:%M:%SZ")


@unittest.skipUnless(BASH, "bash is not installed")
@unittest.skipUnless(JQ, "jq is not installed")
class AgentClaimTestCase(unittest.TestCase):
    REPO = "ProjectFlora/Test"
    AGENT = "agent-user"
    ISSUE = 232

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        bin_dir = os.path.join(self.tmp.name, "bin")
        os.mkdir(bin_dir)
        fake_gh = os.path.join(bin_dir, "gh")
        with open(fake_gh, "w") as handle:
            handle.write(FAKE_GH)
        os.chmod(fake_gh, 0o755)
        self.bin_dir = bin_dir
        self.state_path = os.path.join(self.tmp.name, "state.json")
        self.write_state({"repo": self.REPO, "agent": self.AGENT, "next_id": 100,
                          "comments": [], "labels": ["agent-in-progress"], "timeline": []})

    # --- helpers ---------------------------------------------------------
    def write_state(self, state):
        with open(self.state_path, "w") as handle:
            json.dump(state, handle)

    def state(self):
        with open(self.state_path) as handle:
            return json.load(handle)

    def add_comment(self, body, login=None):
        state = self.state()
        comment = {"id": state["next_id"], "user": {"login": login or self.AGENT}, "body": body}
        state["next_id"] += 1
        state["comments"].append(comment)
        state["timeline"].append({"event": "commented", "id": comment["id"]})
        self.write_state(state)
        return comment["id"]

    def add_label_event(self, name, present=True):
        state = self.state()
        state["timeline"].append({"event": "labeled", "label": {"name": name}})
        if present and name not in state["labels"]:
            state["labels"].append(name)
        self.write_state(state)

    def set_labels(self, names):
        state = self.state()
        state["labels"] = list(names)
        self.write_state(state)

    def body(self, comment_id):
        return next(c["body"] for c in self.state()["comments"] if c["id"] == comment_id)

    def won_claim(self, minutes=120, phase="plan"):
        return self.add_comment("<!-- agent-workflow:claim-won phase=%s flow=split run=r until=%s -->\nnote"
                                % (phase, iso(minutes)))

    def run_claim(self, *args, fail="", on_timeline=""):
        env = dict(os.environ, PATH=self.bin_dir + os.pathsep + os.environ["PATH"],
                   CLAIM_STATE=self.state_path, JQ=JQ, FAKE_GH_FAIL=fail,
                   FAKE_GH_ON_TIMELINE=on_timeline)
        return subprocess.run([BASH, CLAIM] + [str(a) for a in args], env=env,
                              capture_output=True, text=True, timeout=30)

    def result(self, *args, **kwargs):
        run = self.run_claim(*args, **kwargs)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        return run.stdout.strip()

    # --- claim -----------------------------------------------------------
    def test_first_claim_wins_and_is_not_marked(self):
        line = self.result("claim", self.ISSUE, "--phase", "plan", "--flow", "split", "--note", "Order: default")
        word, cid = line.split()
        self.assertEqual(word, "won")
        body = self.body(int(cid))
        self.assertTrue(body.startswith("<!-- agent-workflow:claim phase=plan flow=split run="), body)
        self.assertIn("\nOrder: default", body)

    def test_later_claim_loses_to_an_active_claim_and_withdraws(self):
        self.add_comment("<!-- agent-workflow:claim phase=plan flow=split run=a until=%s -->" % iso(60))
        word, cid = self.result("claim", self.ISSUE, "--phase", "plan", "--flow", "split").split()
        self.assertEqual(word, "lost")
        self.assertTrue(self.body(int(cid)).startswith("<!-- agent-workflow:claim-withdrawn -->"))

    def test_expired_released_withdrawn_and_foreign_claims_do_not_block(self):
        self.add_comment("<!-- agent-workflow:claim-won phase=plan flow=split run=a until=%s -->" % iso(-5))
        self.add_comment("<!-- agent-workflow:claim-released next-label=agent-plan-review -->")
        self.add_comment("<!-- agent-workflow:claim-withdrawn -->")
        self.add_comment("<!-- agent-workflow:claim phase=plan flow=split run=x until=%s -->" % iso(60),
                         login="someone-else")
        self.assertEqual(self.result("claim", self.ISSUE, "--phase", "pr", "--flow", "split").split()[0], "won")

    def test_active_won_claim_blocks(self):
        self.won_claim()
        self.assertEqual(self.result("claim", self.ISSUE, "--phase", "pr", "--flow", "split").split()[0], "lost")

    # --- won / renew / withdraw -------------------------------------------
    def test_won_marks_the_claim_and_keeps_fields(self):
        cid = int(self.result("claim", self.ISSUE, "--phase", "implement", "--flow", "split").split()[1])
        before = self.body(cid)
        self.assertEqual(self.result("won", self.ISSUE, cid), "ok")
        after = self.body(cid)
        self.assertEqual(after, before.replace("agent-workflow:claim ", "agent-workflow:claim-won ", 1))

    def test_won_on_an_expired_claim_writes_nothing(self):
        cid = self.add_comment("<!-- agent-workflow:claim phase=plan flow=split run=a until=%s -->" % iso(-1))
        before = self.body(cid)
        self.assertEqual(self.result("won", self.ISSUE, cid), "expired")
        self.assertEqual(self.body(cid), before)

    def test_renew_moves_until_and_phase(self):
        cid = self.won_claim(minutes=10)
        line = self.result("renew", self.ISSUE, cid, "--phase", "implement")
        word, new_until = line.split()
        self.assertEqual(word, "ok")
        self.assertGreater(new_until, iso(100))
        self.assertIn("claim-won phase=implement flow=split run=r until=%s -->" % new_until, self.body(cid))

    def test_renew_never_revives_an_expired_claim(self):
        cid = self.won_claim(minutes=-1)
        self.assertEqual(self.result("renew", self.ISSUE, cid), "expired")

    def test_withdraw(self):
        cid = int(self.result("claim", self.ISSUE, "--phase", "plan", "--flow", "split").split()[1])
        self.assertEqual(self.result("withdraw", self.ISSUE, cid), "ok")
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-withdrawn -->"))

    def test_withdraw_refuses_a_won_claim(self):
        cid = self.won_claim()
        self.assertNotEqual(self.run_claim("withdraw", self.ISSUE, cid).returncode, 0)

    # --- handoff ------------------------------------------------------------
    def test_handoff_sets_the_label_then_releases(self):
        cid = self.won_claim()
        pause = self.add_comment("<!-- agent-workflow:needs-input phase=plan step=2 resume-label=agent-plan -->")
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-needs-input", "--after", pause),
                         "done agent-needs-input")
        state = self.state()
        self.assertEqual(state["labels"], ["agent-needs-input"])
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-released next-label=agent-needs-input -->"))
        events = [e["event"] for e in state["timeline"]]
        # The label is written before the claim is released.
        self.assertLess(events.index("labeled"), max(i for i, e in enumerate(events) if e == "edited_comment"))

    def test_handoff_stops_with_less_than_30_minutes_left(self):
        cid = self.won_claim(minutes=20)
        plan = self.add_comment("<!-- agent-workflow:plan flow=split -->")
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan), "stop")
        self.assertEqual(self.state()["labels"], ["agent-in-progress"])
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-won "))

    def test_handoff_does_not_overwrite_an_owner_label_change(self):
        cid = self.won_claim()
        plan = self.add_comment("<!-- agent-workflow:plan flow=split -->")
        self.add_label_event("agent-implement")
        self.set_labels(["agent-implement"])
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan),
                         "moved agent-implement")
        self.assertEqual(self.state()["labels"], ["agent-implement"])
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-released next-label=agent-implement -->"))

    def test_handoff_sees_a_settled_handoff_on_the_timeline(self):
        # The owner moved past the handoff and back to agent-in-progress.
        cid = self.won_claim()
        pause = self.add_comment("<!-- agent-workflow:needs-input phase=pr step=6 resume-label=agent-in-progress -->")
        self.add_label_event("agent-needs-input", present=False)
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-needs-input", "--after", pause),
                         "moved agent-in-progress")
        self.assertEqual(self.state()["labels"], ["agent-in-progress"])

    def test_handoff_with_the_anchor_missing_is_unknown(self):
        cid = self.won_claim()
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-done", "--after", 999), "unknown")
        self.assertEqual(self.state()["labels"], ["agent-in-progress"])
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-won "))

    def test_handoff_with_an_unreadable_timeline_is_unknown(self):
        cid = self.won_claim()
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-done", "--after", cid,
                                     fail="GET N/timeline"), "unknown")
        self.assertEqual(self.state()["labels"], ["agent-in-progress"])

    def test_final_report_anchors_on_the_claim(self):
        cid = self.won_claim(phase="pr")
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-done", "--after", cid),
                         "done agent-done")

    def test_waited_release_keeps_the_label(self):
        cid = self.won_claim(phase="pr", minutes=5)
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-in-progress", "--after", cid, "--waited"),
                         "done agent-in-progress")
        self.assertTrue(self.body(cid).startswith(
            "<!-- agent-workflow:claim-released next-label=agent-in-progress outcome=waited -->"))
        self.assertEqual(self.state()["labels"], ["agent-in-progress"])

    def test_handoff_refuses_an_unmarked_claim(self):
        cid = int(self.result("claim", self.ISSUE, "--phase", "plan", "--flow", "split").split()[1])
        run = self.run_claim("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", cid)
        self.assertNotEqual(run.returncode, 0)

    def test_failed_label_write_leaves_everything_unchanged(self):
        # The label change is a single write: if it fails, the issue keeps
        # agent-in-progress alone, the claim stays won, and a later run can
        # finish the same handoff.
        cid = self.won_claim()
        plan = self.add_comment("<!-- agent-workflow:plan flow=split -->")
        run = self.run_claim("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan,
                             fail="PUT N/labels")
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(self.state()["labels"], ["agent-in-progress"])
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-won "))
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan),
                         "done agent-plan-review")
        self.assertEqual(self.state()["labels"], ["agent-plan-review"])

    def test_handoff_keeps_unrelated_labels(self):
        self.set_labels(["enhancement", "agent-in-progress", "area:apple"])
        cid = self.won_claim()
        pause = self.add_comment("<!-- agent-workflow:needs-input phase=plan step=2 resume-label=agent-plan -->")
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-needs-input", "--after", pause),
                         "done agent-needs-input")
        self.assertEqual(sorted(self.state()["labels"]), ["agent-needs-input", "area:apple", "enhancement"])

    def test_handoff_keeps_a_label_added_during_the_timeline_read(self):
        cid = self.won_claim()
        pause = self.add_comment("<!-- agent-workflow:needs-input phase=plan step=2 resume-label=agent-plan -->")
        run = self.run_claim("handoff", self.ISSUE, cid, "--label", "agent-needs-input", "--after", pause,
                             on_timeline="add:bug")
        self.assertEqual(run.stdout.strip(), "done agent-needs-input", run.stderr)
        self.assertEqual(sorted(self.state()["labels"]), ["agent-needs-input", "bug"])

    def test_handoff_keeps_a_label_removed_during_the_timeline_read(self):
        self.set_labels(["agent-in-progress", "bug"])
        cid = self.won_claim()
        pause = self.add_comment("<!-- agent-workflow:needs-input phase=plan step=2 resume-label=agent-plan -->")
        run = self.run_claim("handoff", self.ISSUE, cid, "--label", "agent-needs-input", "--after", pause,
                             on_timeline="remove:bug")
        self.assertEqual(run.stdout.strip(), "done agent-needs-input", run.stderr)
        self.assertEqual(self.state()["labels"], ["agent-needs-input"])

    def test_handoff_sees_an_owner_move_during_the_timeline_read(self):
        cid = self.won_claim()
        plan = self.add_comment("<!-- agent-workflow:plan flow=split -->")
        run = self.run_claim("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan,
                             on_timeline="remove:agent-in-progress")
        self.assertEqual(run.stdout.strip(), "moved none", run.stderr)
        self.assertEqual(self.state()["labels"], [])
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-released next-label=none -->"))

    def test_handoff_sees_an_approval_added_during_the_timeline_read(self):
        # The owner adds agent-implement before removing agent-in-progress:
        # the fresh labels already show the approval, so nothing is written.
        cid = self.won_claim()
        plan = self.add_comment("<!-- agent-workflow:plan flow=split -->")
        run = self.run_claim("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan,
                             on_timeline="add:agent-implement")
        self.assertEqual(run.stdout.strip(), "moved agent-implement", run.stderr)
        self.assertEqual(sorted(self.state()["labels"]), ["agent-implement", "agent-in-progress"])
        self.assertNotIn("agent-plan-review", [e.get("label", {}).get("name") for e in self.state()["timeline"]])
        self.assertTrue(self.body(cid).startswith("<!-- agent-workflow:claim-released next-label=agent-implement -->"))

    def test_handoff_sees_a_second_workflow_label_before_reading_the_timeline(self):
        self.set_labels(["agent-in-progress", "agent-implement"])
        cid = self.won_claim()
        plan = self.add_comment("<!-- agent-workflow:plan flow=split -->")
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan),
                         "moved agent-implement")

    def test_agent_pr_label_does_not_count_as_moved(self):
        self.set_labels(["agent-in-progress", "agent-pr"])
        cid = self.won_claim()
        plan = self.add_comment("<!-- agent-workflow:plan flow=split -->")
        self.assertEqual(self.result("handoff", self.ISSUE, cid, "--label", "agent-plan-review", "--after", plan),
                         "done agent-plan-review")

    def test_renew_hours_with_a_leading_zero_is_decimal(self):
        cid = self.won_claim(minutes=10)
        word, new_until = self.result("renew", self.ISSUE, cid, "--hours", "08").split()
        self.assertEqual(word, "ok")
        self.assertGreater(new_until, iso(7 * 60 + 50))
        self.assertIn("until=%s -->" % new_until, self.body(cid))

    def test_repeated_won_on_an_expired_won_claim(self):
        cid = self.won_claim(minutes=-1)
        self.assertEqual(self.result("won", self.ISSUE, cid), "expired")

    def test_repeated_won_on_an_active_won_claim(self):
        cid = self.won_claim()
        self.assertEqual(self.result("won", self.ISSUE, cid), "ok")

    def test_renew_with_hours_covers_a_long_action(self):
        cid = self.won_claim(minutes=10)
        word, new_until = self.result("renew", self.ISSUE, cid, "--hours", "5").split()
        self.assertEqual(word, "ok")
        self.assertGreater(new_until, iso(4 * 60 + 50))
        self.assertLess(new_until, iso(5 * 60 + 10))

    def test_renew_with_hours_never_revives_an_expired_claim(self):
        cid = self.won_claim(minutes=-1)
        self.assertEqual(self.result("renew", self.ISSUE, cid, "--hours", "5"), "expired")

    def test_bad_hours_is_refused(self):
        cid = self.won_claim()
        for value in ("0", "00", "25", "two", "100", ""):
            self.assertNotEqual(self.run_claim("renew", self.ISSUE, cid, "--hours", value).returncode, 0, value)

    def test_missing_option_value_exits(self):
        for args in (("claim", self.ISSUE, "--phase"), ("claim", self.ISSUE, "--phase", "plan", "--flow"),
                     ("renew", self.ISSUE, 100, "--hours")):
            run = self.run_claim(*args)
            self.assertNotEqual(run.returncode, 0, args)
            self.assertIn("needs a value", run.stderr)


if __name__ == "__main__":
    unittest.main()
