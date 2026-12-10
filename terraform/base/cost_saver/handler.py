"""cs3-cost-saver: keeps the CS3 environment cheap without anyone having to remember it.

Actions (field "action" in the event):
  pause   - stop all running workspaces and scale the portal containers to 0
            (EventBridge Scheduler, weekdays 18:00)
  resume  - start what "pause" stopped and scale the containers back
            (EventBridge Scheduler, weekdays 08:00); skipped while the budget hold is on
  idle    - stop workspaces that did nothing for IDLE_MINUTES (EventBridge rule, every 30 min)
  budget  - an SNS message from AWS Budgets (80% used): pause everything and set the
            budget hold, so the morning "resume" does not start it again

Every action only touches resources with the tag cs3-workspace=true or the ECS services
listed in SERVICES. Set DRY_RUN=true to only log what would happen.
"""
import datetime as dt
import json
import os

CLUSTER = os.environ.get("CLUSTER", "cs3-ecs")
SERVICES = [s for s in os.environ.get("SERVICES", "cs3-frontend,cs3-api,cs3-guacamole").split(",") if s]
IDLE_MINUTES = int(os.environ.get("IDLE_MINUTES", "60"))
IDLE_CPU = float(os.environ.get("IDLE_CPU_PERCENT", "3"))
DRY_RUN = os.environ.get("DRY_RUN", "false").lower() == "true"
PARAM_DESIRED = "/cs3/cost/desired-counts"
PARAM_HOLD = "/cs3/cost/budget-hold"


def log(event, **fields):
    print(json.dumps({"event": event, "dry_run": DRY_RUN, **fields}))


class CostSaver:
    def __init__(self, ec2, ecs, cloudwatch, ssm, now=None):
        self.ec2, self.ecs, self.cw, self.ssm = ec2, ecs, cloudwatch, ssm
        self.now = now or (lambda: dt.datetime.now(dt.timezone.utc))

    # ---------- helpers ----------
    def workspaces(self, states, extra_filters=()):
        res = self.ec2.describe_instances(Filters=[
            {"Name": "tag:cs3-workspace", "Values": ["true"]},
            {"Name": "instance-state-name", "Values": list(states)},
            *extra_filters,
        ])
        return [i for r in res.get("Reservations", []) for i in r.get("Instances", [])]

    def get_param(self, name, default):
        try:
            return self.ssm.get_parameter(Name=name)["Parameter"]["Value"]
        except Exception:
            return default

    def put_param(self, name, value):
        if not DRY_RUN:
            self.ssm.put_parameter(Name=name, Value=value, Type="String", Overwrite=True)

    # ---------- actions ----------
    def pause(self, reason):
        ids = [i["InstanceId"] for i in self.workspaces(["running"])]
        if ids and not DRY_RUN:
            self.ec2.stop_instances(InstanceIds=ids)
            self.ec2.create_tags(Resources=ids, Tags=[{"Key": "cs3-paused", "Value": reason}])

        scaled = {}
        try:
            svcs = self.ecs.describe_services(cluster=CLUSTER, services=SERVICES).get("services", [])
        except Exception as e:  # runtime stack not deployed: nothing to scale
            log("ecs_skipped", error=type(e).__name__)
            svcs = []
        for s in svcs:
            if s.get("status") == "ACTIVE" and s.get("desiredCount", 0) > 0:
                scaled[s["serviceName"]] = s["desiredCount"]
                if not DRY_RUN:
                    self.ecs.update_service(cluster=CLUSTER, service=s["serviceName"], desiredCount=0)
        if scaled:  # only overwrite when something was running, so a second pause keeps the counts
            self.put_param(PARAM_DESIRED, json.dumps(scaled))

        log("paused", reason=reason, workspaces=ids, services=scaled)
        return {"action": "pause", "reason": reason, "workspaces": ids, "services": scaled}

    def resume(self):
        if self.get_param(PARAM_HOLD, "false") == "true":
            log("resume_blocked", reason="budget hold is on")
            return {"action": "resume", "blocked": "budget hold"}

        paused = self.workspaces(["stopped"], [{"Name": "tag-key", "Values": ["cs3-paused"]}])
        ids = [i["InstanceId"] for i in paused]
        if ids and not DRY_RUN:
            self.ec2.start_instances(InstanceIds=ids)
            self.ec2.delete_tags(Resources=ids, Tags=[{"Key": "cs3-paused"}])

        counts = json.loads(self.get_param(PARAM_DESIRED, "{}") or "{}")
        for name, n in counts.items():
            if not DRY_RUN:
                try:
                    self.ecs.update_service(cluster=CLUSTER, service=name, desiredCount=int(n))
                except Exception as e:
                    log("ecs_resume_failed", service=name, error=type(e).__name__)

        log("resumed", workspaces=ids, services=counts)
        return {"action": "resume", "workspaces": ids, "services": counts}

    def idle(self):
        now = self.now()
        start = now - dt.timedelta(minutes=IDLE_MINUTES)
        stopped = []
        for inst in self.workspaces(["running"]):
            launched = inst.get("LaunchTime")
            if launched and launched > start:
                continue  # new or just started (onboarding / morning resume): give it time
            stats = self.cw.get_metric_statistics(
                Namespace="AWS/EC2", MetricName="CPUUtilization",
                Dimensions=[{"Name": "InstanceId", "Value": inst["InstanceId"]}],
                StartTime=start, EndTime=now, Period=300, Statistics=["Average"])
            points = [p["Average"] for p in stats.get("Datapoints", [])]
            if len(points) < (IDLE_MINUTES // 5) - 2:
                continue  # not enough data: do not guess
            if max(points) < IDLE_CPU:
                stopped.append(inst["InstanceId"])
        if stopped and not DRY_RUN:
            self.ec2.stop_instances(InstanceIds=stopped)
            self.ec2.create_tags(Resources=stopped, Tags=[{"Key": "cs3-paused", "Value": "idle"}])
        log("idle_check", stopped=stopped, threshold_cpu=IDLE_CPU, minutes=IDLE_MINUTES)
        return {"action": "idle", "workspaces": stopped}

    def budget(self, message):
        self.put_param(PARAM_HOLD, "true")
        result = self.pause("budget")
        log("budget_hold_on", message=message[:200])
        return {**result, "budget_hold": True}


def route(event, saver):
    if "Records" in event:  # SNS from AWS Budgets
        return saver.budget(event["Records"][0].get("Sns", {}).get("Message", ""))
    action = event.get("action")
    if action == "pause":
        return saver.pause(event.get("reason", "schedule"))
    if action == "resume":
        return saver.resume()
    if action == "idle":
        return saver.idle()
    raise ValueError(f"unknown action: {action}")


def handler(event, _context):
    import boto3
    saver = CostSaver(boto3.client("ec2"), boto3.client("ecs"), boto3.client("cloudwatch"), boto3.client("ssm"))
    return route(event, saver)
