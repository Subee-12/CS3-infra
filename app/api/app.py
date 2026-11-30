"""CS3 HR portal API.

Sign-in is done by the ALB (Cognito). The ALB forwards the Cognito access token in
x-amzn-oidc-accesstoken; the API verifies it and reads the groups (RBAC).
"""
import os
import re
import time
import uuid
import json

import urllib.request
from functools import lru_cache

import boto3
import jwt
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
