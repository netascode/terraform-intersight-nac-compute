#!/usr/bin/env python3
# Copyright: (c) 2026, Morten Skriver <moskrive@cisco.com>

"""Set the admin power state of an Intersight server (compute.ServerSetting).

The CiscoDevNet/intersight provider has no resource for compute.ServerSetting, so the module calls this script
from a terraform_data local-exec provisioner. It sends PATCH /api/v1/compute/ServerSettings/<moid> with
{"AdminPowerState": <state>}; Intersight starts a power workflow and returns immediately.

The compute.ServerSetting is given with --moid, or looked up from the server with --server-moid. The lookup is done
here because the provider's intersight_compute_server_setting data source adds Server.Selector eq '' to its filter,
which matches no server.

With --server-moid, the script first reads the server profile assigned to the server, and does not send the power
operation while that profile is deploying or activating (ConfigContext.ConfigState Validating, Configuring,
Activating, ...). A power operation sent into a running activation stalls it: the activation reboots the server
itself, and a plan taken in that reboot window sees a transient power state. The script then prints why it skipped
and exits 0; the module creates the request again on every plan while the server differs from the desired state,
so the power state is reconciled on the first apply after the profile has settled. --ignore-profile-state sends
the operation regardless.

Credentials come from the same environment variables as the provider, so no secret is passed on the command line:
  INTERSIGHT_API_KEY       API key id
  INTERSIGHT_SECRET_KEY    secret key, either a path to the PEM file or the PEM contents
  INTERSIGHT_ENDPOINT_URL  endpoint (default https://intersight.com)

Requires the Python packages requests and cryptography.
"""
import argparse
import base64
import hashlib
import os
import sys
from datetime import datetime, timezone
from urllib.parse import urlparse

import requests
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, padding

STATES = ["PowerOn", "PowerOff", "Shutdown", "PowerCycle", "HardReset", "Reboot"]

# server.Profile ConfigContext.ConfigState / ConfigStateSummary values of a profile operation in progress. Failed,
# Associated, Assigned, Pending-changes and the like are settled: a power operation is safe, and is what brings a
# server back after a failed deploy.
BUSY_CONFIG_STATES = {
    "Preparing",
    "Validating",
    "Evaluating",
    "Analyzing",
    "Configuring",
    "Activating",
    "UnConfiguring",
}


class IntersightAuth(requests.auth.AuthBase):
    """HTTP signature auth (draft-cavage) as used by the Intersight API."""

    def __init__(self, key_id, key):
        self.key_id = key_id
        self.key = key

    def __call__(self, r):
        body = r.body or b""
        if isinstance(body, str):
            body = body.encode()
        digest = base64.b64encode(hashlib.sha256(body).digest()).decode()
        date = datetime.now(timezone.utc).strftime("%a, %d %b %Y %H:%M:%S GMT")
        parsed = urlparse(r.url)
        path = f"{parsed.path}?{parsed.query}" if parsed.query else parsed.path
        signing_string = (
            f"(request-target): {r.method.lower()} {path}\n"
            f"date: {date}\n"
            f"host: {parsed.netloc}\n"
            f"digest: SHA-256={digest}"
        )
        if isinstance(self.key, ec.EllipticCurvePrivateKey):
            signature = self.key.sign(signing_string.encode(), ec.ECDSA(hashes.SHA256()))
        else:
            signature = self.key.sign(signing_string.encode(), padding.PKCS1v15(), hashes.SHA256())
        r.headers.update(
            {
                "Date": date,
                "Host": parsed.netloc,
                "Digest": f"SHA-256={digest}",
                "Authorization": (
                    f'Signature keyId="{self.key_id}",algorithm="hs2019",'
                    f'headers="(request-target) date host digest",'
                    f'signature="{base64.b64encode(signature).decode()}"'
                ),
            }
        )
        return r


def load_auth():
    key_id = os.environ.get("INTERSIGHT_API_KEY")
    secret = os.environ.get("INTERSIGHT_SECRET_KEY")
    if not key_id or not secret:
        sys.exit("INTERSIGHT_API_KEY and INTERSIGHT_SECRET_KEY must be set")
    if os.path.isfile(secret):
        with open(secret, "rb") as f:
            pem = f.read().decode()
    else:
        pem = secret.replace("\\n", "\n")
    # Strip the PEM armor and decode, which also handles mismatched PKCS#1/PKCS#8 labels
    der = base64.b64decode("".join(line for line in pem.splitlines() if not line.startswith("-----")))
    return IntersightAuth(key_id, serialization.load_der_private_key(der, password=None))


def server_setting_moid(base, auth, server_moid):
    """Return the Moid of the server's compute.ServerSetting."""
    url = f"{base}/api/v1/compute/ServerSettings"
    params = {"$filter": f"Server.Moid eq '{server_moid}'", "$select": "Moid"}
    response = requests.get(url, auth=auth, params=params, timeout=60)
    if not response.ok:
        sys.exit(f"GET {url} failed: HTTP {response.status_code} {response.text}")
    results = response.json().get("Results") or []
    if not results:
        # Fail rather than report success: the apply fails, and the next apply retries
        sys.exit(f"No compute.ServerSetting found for server {server_moid}")
    return results[0]["Moid"]


def busy_profile(base, auth, server_moid):
    """Return (name, state) of the server profile assigned to the server while it has an operation in progress,
    or None when no profile is assigned or the profile has settled."""
    url = f"{base}/api/v1/server/Profiles"
    params = {
        "$filter": f"AssignedServer/Moid eq '{server_moid}'",
        "$select": "Name,ConfigContext",
    }
    response = requests.get(url, auth=auth, params=params, timeout=60)
    if not response.ok:
        # Fail rather than send the operation blind: the apply fails, and the next apply retries
        sys.exit(f"GET {url} failed: HTTP {response.status_code} {response.text}")
    for profile in response.json().get("Results") or []:
        context = profile.get("ConfigContext") or {}
        for state in (context.get("ConfigState"), context.get("ConfigStateSummary")):
            if state in BUSY_CONFIG_STATES:
                return profile.get("Name", ""), state
    return None


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--moid", help="Moid of the compute.ServerSetting (looked up from --server-moid if omitted)")
    parser.add_argument("--state", required=True, choices=STATES, help="AdminPowerState to set")
    parser.add_argument(
        "--server-moid",
        help="Moid of the server (compute.Blade / compute.RackUnit): skip while its server profile is busy",
    )
    parser.add_argument(
        "--ignore-profile-state",
        action="store_true",
        help="Send the operation even while the server profile is deploying or activating",
    )
    args = parser.parse_args()
    if not args.moid and not args.server_moid:
        parser.error("one of --moid or --server-moid is required")

    base = os.environ.get("INTERSIGHT_ENDPOINT_URL", "https://intersight.com").rstrip("/")
    auth = load_auth()
    if args.server_moid and not args.ignore_profile_state:
        busy = busy_profile(base, auth, args.server_moid)
        if busy:
            name, state = busy
            print(
                f"Skipped {args.state} for server {args.server_moid}: server profile {name} is {state}. "
                "The power state is reconciled on the next apply after the profile has settled."
            )
            return

    moid = args.moid or server_setting_moid(base, auth, args.server_moid)
    url = f"{base}/api/v1/compute/ServerSettings/{moid}"
    response = requests.patch(url, auth=auth, json={"AdminPowerState": args.state}, timeout=60)
    if not response.ok:
        sys.exit(f"PATCH {url} failed: HTTP {response.status_code} {response.text}")
    print(f"Sent {args.state} to compute.ServerSetting {moid}")


if __name__ == "__main__":
    main()
