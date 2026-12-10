"""CS3 HR portal API.

Sign-in is done by the ALB (Cognito). The ALB forwards the Cognito access token in
x-amzn-oidc-accesstoken; the API verifies it and reads the groups (RBAC).
"""
import base64
import hashlib
import hmac
import os
import re
import time
import uuid
import json
from urllib.parse import quote

import urllib.request
from functools import lru_cache

import boto3
import jwt
from cryptography.hazmat.primitives import padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from boto3.dynamodb.conditions import Attr
from flask import Flask, jsonify, request, abort

REGION = os.environ.get("AWS_REGION", "eu-central-1")
TABLE = os.environ["TABLE_NAME"]
USER_POOL_ID = os.environ["USER_POOL_ID"]
ONBOARDING_ARN = os.environ["ONBOARDING_ARN"]
OFFBOARDING_ARN = os.environ["OFFBOARDING_ARN"]
ISSUER = f"https://cognito-idp.{REGION}.amazonaws.com/{USER_POOL_ID}"
ALB_KEYS = f"https://public-keys.auth.elb.{REGION}.amazonaws.com"
EDIT_GROUPS = {"cs3-hr", "cs3-admins"}
ROLES = {"HR", "Developer"}

app = Flask(__name__)
table = boto3.resource("dynamodb", region_name=REGION).Table(TABLE)
sfn = boto3.client("stepfunctions", region_name=REGION)
ec2 = boto3.client("ec2", region_name=REGION)
ssm = boto3.client("ssm", region_name=REGION)
GUAC_KEY = bytes.fromhex(os.environ.get("GUAC_JSON_KEY", "00" * 16))
jwks = jwt.PyJWKClient(f"{ISSUER}/.well-known/jwks.json")


def log(event, **fields):
    """One JSON line per event -> CloudWatch Logs (easy to parse/filter)."""
    print(json.dumps({"ts": time.time(), "event": event, **fields}), flush=True)


@lru_cache(maxsize=16)
def alb_public_key(kid):
    with urllib.request.urlopen(f"{ALB_KEYS}/{kid}", timeout=5) as r:
        return r.read().decode()


def user_info(sub):
    """Verified user info (e-mail) from the ALB header x-amzn-oidc-data (signed by the ALB, ES256)."""
    data = request.headers.get("x-amzn-oidc-data")
    if not data:
        abort(401)
    try:
        kid = jwt.get_unverified_header(data)["kid"]
        info = jwt.decode(data, alb_public_key(kid), algorithms=["ES256"])
    except (jwt.PyJWTError, KeyError, OSError) as e:
        log("auth_failed", reason=f"oidc-data: {e}")
        abort(401)
    if info.get("sub") != sub:  # both headers must belong to the same user
        log("auth_failed", reason="sub mismatch")
        abort(401)
    return info


def current_user():
    token = request.headers.get("x-amzn-oidc-accesstoken")
    if not token:
        abort(401)
    try:
        key = jwks.get_signing_key_from_jwt(token).key
        claims = jwt.decode(token, key, algorithms=["RS256"], issuer=ISSUER,
                            options={"verify_aud": False})  # access tokens carry client_id, not aud
    except jwt.PyJWTError as e:
        log("auth_failed", reason=str(e))
        abort(401)
    info = user_info(claims.get("sub"))
    return {"user": info.get("email", "").lower(), "groups": claims.get("cognito:groups", [])}


def require_edit():
    me = current_user()
    if not EDIT_GROUPS & set(me["groups"]):
        log("access_denied", user=me["user"], path=request.path)
        abort(403)
    return me


def username_from_email(email):
    return re.sub(r"[^a-z0-9]", "", email.split("@")[0].lower())[:20]


@app.get("/api/health")
def health():
    return {"status": "ok"}


@app.get("/api/me")
def me():
    u = current_user()
    return {**u, "canEdit": bool(EDIT_GROUPS & set(u["groups"]))}


@app.get("/api/me/profile")
def my_profile():
    """P3-10: every employee may view their own record (matched on the verified e-mail)."""
    me = current_user()
    items = table.scan(FilterExpression=Attr("email").eq(me["user"])).get("Items", [])
    if not items:
        abort(404)
    p = items[0]
    return {k: p.get(k) for k in ("id", "name", "email", "department", "role", "status")}


@app.get("/api/employees")
def list_employees():
    require_edit()
    items = table.scan().get("Items", [])
    return jsonify(sorted(items, key=lambda i: i.get("name", "")))


@app.post("/api/employees")
def create_employee():
    me = require_edit()
    data = request.get_json(force=True)
    name, email = data.get("name", "").strip(), data.get("email", "").strip().lower()
    department, role = data.get("department", "").strip(), data.get("role", "")
    if not name or "@" not in email or not department or role not in ROLES:
        abort(400, "name, email, department and role (HR or Developer) are required")
    emp = {"id": uuid.uuid4().hex[:8], "name": name, "email": email,
           "department": department, "role": role, "status": "Onboarding",
           "username": username_from_email(email)}
    table.put_item(Item=emp, ConditionExpression="attribute_not_exists(id)")
    sfn.start_execution(stateMachineArn=ONBOARDING_ARN, name=f"onboard-{emp['id']}", input=json.dumps(emp))
    log("employee_onboarding", by=me["user"], id=emp["id"], role=role)
    return jsonify(emp), 201


@app.post("/api/employees/<emp_id>/offboard")
def offboard_employee(emp_id):
    me = require_edit()
    emp = table.get_item(Key={"id": emp_id}).get("Item")
    if not emp:
        abort(404)
    if emp["status"] != "Active":
        abort(409, "only active employees can be offboarded")
    table.update_item(Key={"id": emp_id}, UpdateExpression="SET #s = :s",
                      ExpressionAttributeNames={"#s": "status"}, ExpressionAttributeValues={":s": "Offboarding"})
    sfn.start_execution(stateMachineArn=OFFBOARDING_ARN, name=f"offboard-{emp_id}",
                        input=json.dumps({"id": emp_id, "email": emp["email"], "username": emp["username"]}))
    log("employee_offboarding", by=me["user"], id=emp_id)
    return {"id": emp_id, "status": "Offboarding"}


def _has_param(name):
    try:
        ssm.get_parameter(Name=name)
        return True
    except Exception:
        return False


def guac_data(payload):
    """Guacamole encrypted JSON: HMAC-SHA256 signature + JSON, AES-128-CBC (zero IV), base64."""
    plain = json.dumps(payload).encode()
    signed = hmac.new(GUAC_KEY, plain, hashlib.sha256).digest() + plain
    padder = padding.PKCS7(128).padder()
    enc = Cipher(algorithms.AES(GUAC_KEY), modes.CBC(b"\0" * 16)).encryptor()
    data = enc.update(padder.update(signed) + padder.finalize()) + enc.finalize()
    return base64.b64encode(data).decode()


@app.get("/api/me/workspace")
def open_my_workspace():
    """Browser workspace: a short-lived Guacamole connection to the caller's OWN workspace only."""
    me = current_user()
    items = table.scan(FilterExpression=Attr("email").eq(me["user"])).get("Items", [])
    emp = items[0] if items else None
    if not emp or emp.get("status") != "Active" or not emp.get("instanceId"):
        log("workspace_denied", user=me["user"], reason="no active workspace")
        abort(409, "Your workspace is not ready yet. Try again in a few minutes.")

    res = ec2.describe_instances(InstanceIds=[emp["instanceId"]])["Reservations"]
    inst = res[0]["Instances"][0] if res else {}
    tags = {t["Key"]: t["Value"] for t in inst.get("Tags", [])}
    state = inst.get("State", {}).get("Name")
    if tags.get("Username") != emp["username"]:
        log("workspace_denied", user=me["user"], reason="instance not owned")
        abort(409, "Your workspace is not available. Contact IT.")
    if state == "stopped":  # paused by the cost saver (evening or idle): start it on demand
        hold = ssm.get_parameter(Name="/cs3/cost/budget-hold")["Parameter"]["Value"] if _has_param("/cs3/cost/budget-hold") else "false"
        if hold == "true":
            log("workspace_denied", user=me["user"], reason="budget hold")
            abort(409, "Workspaces are paused because the budget is reached. Contact IT.")
        ec2.start_instances(InstanceIds=[emp["instanceId"]])
        ec2.delete_tags(Resources=[emp["instanceId"]], Tags=[{"Key": "cs3-paused"}])
        log("workspace_started", user=me["user"], instance=emp["instanceId"])
        return {"starting": True, "message": "Your workspace is starting. Try again in about 2 minutes."}, 202
    if state != "running":
        log("workspace_denied", user=me["user"], reason=f"instance {state}")
        abort(409, "Your workspace is starting. Try again in a minute.")

    password = ssm.get_parameter(Name=f"/cs3/ws/{emp['username']}/password",
                                 WithDecryption=True)["Parameter"]["Value"]
    data = guac_data({
        "username": me["user"],
        "expires": int((time.time() + 120) * 1000),  # link only works for 2 minutes
        "connections": {
            "My workspace": {
                "protocol": "rdp",
                "parameters": {
                    "hostname": inst["PrivateIpAddress"], "port": "3389",
                    "username": emp["username"], "password": password,
                    "security": "any", "ignore-cert": "true",
                    "resize-method": "display-update", "server-layout": "en-us-qwerty",
                    "disable-copy": "false", "enable-drive": "false",
                },
            }
        },
    })
    log("workspace_opened", user=me["user"], instance=emp["instanceId"])
    return {"url": "/guacamole/?data=" + quote(data, safe="")}
