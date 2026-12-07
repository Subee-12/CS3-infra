"""Cognito CustomMessage trigger: personal welcome mail with a simple guide.

Cognito still creates and sends the temporary password ({####}); this function only
writes the text around it. The portal address comes from SSM (/cs3/portal-url),
which the runtime stack writes, so the mail always shows the current address.
"""
import html
import os

import boto3

ssm = boto3.client("ssm")
IT_CONTACT = os.environ.get("IT_CONTACT", "")


def portal_url():
    try:
        return ssm.get_parameter(Name="/cs3/portal-url")["Parameter"]["Value"]
    except Exception:  # runtime not deployed yet: the guide still works without a link
        return ""


def handler(event, _context):
    if event.get("triggerSource") != "CustomMessage_AdminCreateUser":
        return event

    meta = event["request"].get("clientMetadata") or {}
    name = html.escape(meta.get("name") or "colleague")
    role = html.escape(meta.get("role") or "employee")
    url = portal_url()
    link = f'<a href="{url}">{url}</a>' if url else "the address IT gives you"
    pw = event["request"]["codeParameter"]        # {####}  -> temporary password
    user = event["request"]["usernameParameter"]  # {username}

    event["response"]["emailSubject"] = "Welcome to Innovatech - your login details"
    event["response"]["emailMessage"] = f"""
<p>Hi {name},</p>
<p>Welcome to Innovatech! Your account as <b>{role}</b> is being prepared.
Your workspace is ready within about 10 minutes.</p>

<h3>Your login details</h3>
<p>Username: <b>{user}</b><br>
Temporary password: <b>{pw}</b></p>

<h3>Step 1 - Open the portal</h3>
<p>Open {link} in your browser (Chrome, Edge or Firefox).
The first time, your browser may show a security warning about the company certificate.
Click <i>Advanced</i> and then <i>Continue</i>.</p>

<h3>Step 2 - Log in</h3>
<p>Log in with your username and the temporary password above.</p>

<h3>Step 3 - Choose your own password</h3>
<p>The portal asks you to choose a new password: at least 12 characters, with a capital letter,
a number and a symbol. Remember it: you use it every day.</p>

<h3>Step 4 - Open your workspace</h3>
<p>Click <b>Open my workspace</b>. Your desktop with all your apps opens in the browser.
You do not need to install anything.</p>

<p>The temporary password is valid for 3 days.
Questions? Contact IT{": " + html.escape(IT_CONTACT) if IT_CONTACT else ""}.</p>
"""
    return event
