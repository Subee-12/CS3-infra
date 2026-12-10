"""Tests for cs3-cost-saver with fake AWS clients (no AWS account or costs needed).
Run: python3 -m unittest -v   (in terraform/base/cost_saver)
"""
import datetime as dt
import json
import unittest

import handler as h

NOW = dt.datetime(2026, 12, 14, 18, 0, tzinfo=dt.timezone.utc)


class FakeEC2:
    def __init__(self, instances):
        self.instances = instances  # id -> {"state", "tags", "launched"}

    def describe_instances(self, Filters):
        states = next(f["Values"] for f in Filters if f["Name"] == "instance-state-name")
        need_key = next((f["Values"][0] for f in Filters if f["Name"] == "tag-key"), None)
        out = []
        for iid, i in self.instances.items():
            if i["tags"].get("cs3-workspace") != "true" or i["state"] not in states:
                continue
            if need_key and need_key not in i["tags"]:
                continue
            out.append({"InstanceId": iid, "LaunchTime": i.get("launched", NOW - dt.timedelta(days=1)),
                        "Tags": [{"Key": k, "Value": v} for k, v in i["tags"].items()]})
        return {"Reservations": [{"Instances": out}]}

    def stop_instances(self, InstanceIds):
        for i in InstanceIds: self.instances[i]["state"] = "stopped"

    def start_instances(self, InstanceIds):
        for i in InstanceIds: self.instances[i]["state"] = "running"

    def create_tags(self, Resources, Tags):
        for i in Resources:
            for t in Tags: self.instances[i]["tags"][t["Key"]] = t["Value"]

    def delete_tags(self, Resources, Tags):
        for i in Resources:
            for t in Tags: self.instances[i]["tags"].pop(t["Key"], None)


class FakeECS:
    def __init__(self, counts, missing=False):
        self.counts, self.missing = counts, missing

    def describe_services(self, cluster, services):
        if self.missing:
            raise RuntimeError("ClusterNotFoundException")
        return {"services": [{"serviceName": s, "status": "ACTIVE", "desiredCount": self.counts[s]}
                             for s in services if s in self.counts]}

    def update_service(self, cluster, service, desiredCount):
        self.counts[service] = desiredCount


class FakeSSM:
    def __init__(self): self.p = {}
    def get_parameter(self, Name):
        if Name not in self.p: raise KeyError(Name)
        return {"Parameter": {"Value": self.p[Name]}}
    def put_parameter(self, Name, Value, Type, Overwrite): self.p[Name] = Value


class FakeCW:
    def __init__(self, cpu): self.cpu = cpu  # id -> list of averages
    def get_metric_statistics(self, Dimensions, **_):
        iid = Dimensions[0]["Value"]
        return {"Datapoints": [{"Average": v} for v in self.cpu.get(iid, [])]}


def ws(state="running", **tags):
    return {"state": state, "tags": {"cs3-workspace": "true", **tags}}


class CostSaverTests(unittest.TestCase):
    def setUp(self):
        self.ec2 = FakeEC2({"i-hr": ws(), "i-dev": ws(), "i-other": {"state": "running", "tags": {}}})
        self.ecs = FakeECS({"cs3-frontend": 2, "cs3-api": 2, "cs3-guacamole": 1})
        self.ssm = FakeSSM()
        self.cw = FakeCW({})
        self.s = h.CostSaver(self.ec2, self.ecs, self.cw, self.ssm, now=lambda: NOW)

    def test_pause_stops_only_workspaces_and_scales_to_zero(self):
        r = self.s.pause("schedule")
        self.assertEqual(sorted(r["workspaces"]), ["i-dev", "i-hr"])
        self.assertEqual(self.ec2.instances["i-other"]["state"], "running")  # not ours: untouched
        self.assertEqual(set(self.ecs.counts.values()), {0})
        self.assertEqual(json.loads(self.ssm.p[h.PARAM_DESIRED])["cs3-frontend"], 2)

    def test_resume_restores_exactly_what_pause_stopped(self):
        self.ec2.instances["i-off"] = ws(state="stopped")  # stopped by a person: stays off
        self.s.pause("schedule")
        self.s.resume()
        self.assertEqual(self.ec2.instances["i-hr"]["state"], "running")
        self.assertNotIn("cs3-paused", self.ec2.instances["i-hr"]["tags"])
        self.assertEqual(self.ec2.instances["i-off"]["state"], "stopped")
        self.assertEqual(self.ecs.counts, {"cs3-frontend": 2, "cs3-api": 2, "cs3-guacamole": 1})

    def test_second_pause_keeps_the_saved_counts(self):
        self.s.pause("schedule"); self.s.pause("schedule")
        self.assertEqual(json.loads(self.ssm.p[h.PARAM_DESIRED])["cs3-api"], 2)

    def test_budget_pauses_and_blocks_resume(self):
        r = h.route({"Records": [{"Sns": {"Message": "Budget cs3-monthly at 80%"}}]}, self.s)
        self.assertTrue(r["budget_hold"])
        self.assertEqual(self.ec2.instances["i-hr"]["state"], "stopped")
        self.assertEqual(self.s.resume(), {"action": "resume", "blocked": "budget hold"})
        self.assertEqual(self.ec2.instances["i-hr"]["state"], "stopped")

    def test_idle_stops_only_quiet_workspaces(self):
        self.cw.cpu = {"i-hr": [0.5] * 12, "i-dev": [0.4] * 11 + [35.0]}
        r = self.s.idle()
        self.assertEqual(r["workspaces"], ["i-hr"])
        self.assertEqual(self.ec2.instances["i-dev"]["state"], "running")

    def test_idle_skips_new_workspaces(self):
        self.ec2.instances["i-hr"]["launched"] = NOW - dt.timedelta(minutes=10)
        self.cw.cpu = {"i-hr": [0.1] * 12}
        self.assertEqual(self.s.idle()["workspaces"], [])

    def test_idle_needs_enough_data(self):
        self.cw.cpu = {"i-hr": [0.1] * 3}
        self.assertEqual(self.s.idle()["workspaces"], [])

    def test_pause_works_when_portal_is_not_deployed(self):
        self.s.ecs = FakeECS({}, missing=True)
        r = self.s.pause("schedule")
        self.assertEqual(r["services"], {})
        self.assertEqual(len(r["workspaces"]), 2)

    def test_unknown_action_fails(self):
        with self.assertRaises(ValueError):
            h.route({"action": "delete-everything"}, self.s)


if __name__ == "__main__":
    unittest.main()
