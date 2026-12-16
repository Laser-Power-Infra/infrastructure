"""M15: create Cloudflare tunnel, routes, DNS, Access apps and service tokens (idempotent).

Settings and secrets come from the repo's .env (a variable set in the shell wins).
Secrets Cloudflare hands out (service tokens, tunnel token) are written back into .env.
Everything the script prints is appended to secrets/m15-run-log.txt (git-ignored).
"""
import datetime, json, os, re, sys, urllib.request, urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
ENV_FILE = os.path.join(HERE, "..", ".env")
LOG_FILE = os.path.join(HERE, "secrets", "m15-run-log.txt")


def read_env():
    if not os.path.exists(ENV_FILE):
        return {}
    pairs = (re.match(r"\s*([A-Za-z_]\w*)\s*=\s*(.*?)\s*$", l) for l in open(ENV_FILE, encoding="utf-8-sig"))
    return {m[1]: m[2].strip("\"'") for m in pairs if m}


DOTENV = read_env()


def env(key, default=""):
    return os.environ.get(key) or DOTENV.get(key, default)


def env_save(key, value):
    """Put a secret Cloudflare created into .env, replacing an old value. Never printed, so never logged."""
    if DOTENV.get(key) == value:
        return
    text = open(ENV_FILE, encoding="utf-8-sig", newline="").read() if os.path.exists(ENV_FILE) else ""
    nl = "\r\n" if "\r\n" in text else "\n"
    pat = re.compile(rf"^[ \t]*{key}[ \t]*=[^\r\n]*", re.M)
    if pat.search(text):
        text = pat.sub(lambda _: f"{key}={value}", text)
    else:
        text += ("" if not text or text.endswith("\n") else nl) + f"{key}={value}{nl}"
    open(ENV_FILE, "w", encoding="utf-8", newline="").write(text)
    DOTENV[key] = value


class Tee:  # everything printed (errors too) goes to the console and the run log
    def __init__(self, *streams): self.streams = streams
    def write(self, s):
        for st in self.streams: st.write(s)
    def flush(self):
        for st in self.streams: st.flush()


os.makedirs(os.path.dirname(LOG_FILE), exist_ok=True)
_log = open(LOG_FILE, "a", encoding="utf-8", buffering=1)
sys.stdout, sys.stderr = Tee(sys.__stdout__, _log), Tee(sys.__stderr__, _log)
print(f"\n===== run {datetime.datetime.now():%Y-%m-%d %H:%M:%S} =====")

TOKEN = env("CLOUDFLARE_TOKEN")
# Google login for staff on every app (Google redirect URI
# https://<team>.cloudflareaccess.com/cdn-cgi/access/callback). Required: without it the
# apps would silently fall back to the email code.
GOOGLE_ID, GOOGLE_SECRET = env("CF_GOOGLE_CLIENT_ID"), env("CF_GOOGLE_CLIENT_SECRET")
missing = [k for k, v in [("CLOUDFLARE_TOKEN", TOKEN), ("CF_GOOGLE_CLIENT_ID", GOOGLE_ID),
                          ("CF_GOOGLE_CLIENT_SECRET", GOOGLE_SECRET)] if not v]
if missing:
    sys.exit(f"not set (in {os.path.normpath(ENV_FILE)} or the shell): {', '.join(missing)}")
API = "https://api.cloudflare.com/client/v4"
ZONE_NAME = env("CF_ZONE", "gmdalui.co.in")
LOGIN_EMAIL_DOMAINS = env("CF_LOGIN_DOMAINS", "laserpowerinfra.com").split(",")
# Any email may log in (outside people with Gmail etc., not only @laserpowerinfra.com).
# Set CF_ALLOW_ANY_EMAIL=0 to go back to company emails only.
ALLOW_ANY_EMAIL = env("CF_ALLOW_ANY_EMAIL", "1") != "0"
SERVER = "192.168.1.190"
TUNNEL_NAME = "laser-office-server"
ROUTES = [  # subdomain, port, label
    ("portal", 7777, "Master Portal"),
    ("tender-exec", 3126, "Tender Executive Dashboard"),
    ("exim", 3995, "EXIM Dashboard"),
    ("enquiry", 4173, "Enquiry to Quotation"),
    ("bom", 4555, "BOM"),
    ("gmd-quotation", 4570, "GMD Quotation"),
    ("inspection", 5123, "Inspection Dashboard"),
    ("email-dash", 6002, "Email Dashboard"),
    ("invoice", 6004, "Invoice"),
    ("invoice-api", 6005, "Invoice Backend API (n8n callbacks)"),
    ("transport", 6010, "Transporter And Delivery Logs"),
    ("ceebuild", 6011, "CEEBUILD Item Dashboard"),
    ("sheets", 6321, "Sheet Automation UI"),
    ("notifier", 6025, "Notification Service API"),
    ("whatsapp", 6026, "WhatsApp (Evolution API + manager)"),
    ("project", 3070, "Project & Modification Dashboard (LASER/UIC)"),
    ("employee-master", 3140, "Employee Master Dashboard"),
    ("n8n", 5678, "n8n (editor: staff login; /webhook: public)"),
    ("sfg-api", 8090, "SFG API (public, no Cloudflare login)"),
]
# No Access app at all: anyone on the internet reaches these, so the service must check its own key.
PUBLIC_HOSTS = ("sfg-api",)
# Services listed here are bound to 127.0.0.1 only and reached via localhost. n8n is now bound to the server IP
# (N8N_BIND_ADDR in the n8n repo .env), so it goes through SERVER like the rest.
LOCALHOST_ONLY = ()
# Hostnames with their own Access app (staff + n8n service token), not in "Laser Office Dashboards".
WHATSAPP_HOSTS = ("notifier", "whatsapp")
# Invoice backend: own Access app (staff + n8n service token), replaces the old ngrok tunnel to :6005.
INVOICE_API_HOSTS = ("invoice-api",)
# One Cloudflare login covers all apps (team-domain session); n8n service tokens are unaffected.
SESSION = "168h"  # how long a login lasts before Cloudflare asks again (silent with Google if still signed in)


def cf(method, path, body=None):
    req = urllib.request.Request(API + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            d = json.load(r)
    except urllib.error.HTTPError as e:
        d = json.load(e)
    if not d.get("success"):
        sys.exit(f"FAILED {method} {path}: {d.get('errors')}")
    return d["result"]


zone = cf("GET", f"/zones?name={ZONE_NAME}")[0]
ZID, AID = zone["id"], zone["account"]["id"]
print("zone", ZID, "account", AID)

# 1. tunnel
tun = [t for t in cf("GET", f"/accounts/{AID}/cfd_tunnel?is_deleted=false&name={TUNNEL_NAME}")]
if tun:
    tun = tun[0]; print("tunnel exists", tun["id"])
else:
    tun = cf("POST", f"/accounts/{AID}/cfd_tunnel", {"name": TUNNEL_NAME, "config_src": "cloudflare"})
    print("tunnel created", tun["id"])
TID = tun["id"]
env_save("CF_TUNNEL_TOKEN", cf("GET", f"/accounts/{AID}/cfd_tunnel/{TID}/token"))
print("tunnel run-token in .env: CF_TUNNEL_TOKEN")

if not tun.get("conns_active_at") and tun.get("status") == "inactive":  # brand-new tunnel only
    cf("PUT", f"/accounts/{AID}/cfd_tunnel/{TID}/configurations", {"config": {"ingress": [{"service": "http_status:404"}]}})
    print("new tunnel blocked (404) until Access is ready")

# 3. DNS
target = f"{TID}.cfargotunnel.com"
for s, _, _ in ROUTES:
    name = f"{s}.{ZONE_NAME}"
    ex = cf("GET", f"/zones/{ZID}/dns_records?name={name}")
    rec = {"type": "CNAME", "name": name, "content": target, "proxied": True, "comment": "M15 tunnel"}
    if ex:
        if ex[0]["type"] != "CNAME" or ex[0]["content"] != target:
            if ex[0].get("comment") != "M15 tunnel":
                sys.exit(f"refusing to overwrite existing record {name} -> {ex[0]['content']}")
            cf("PUT", f"/zones/{ZID}/dns_records/{ex[0]['id']}", rec)
    else:
        cf("POST", f"/zones/{ZID}/dns_records", rec)
print("DNS CNAMEs ok ->", target)

# 4. service tokens: n8n reaches one protected app each (headers CF-Access-Client-Id / -Secret).
# Cloudflare shows a token's secret only at creation, so it goes straight into .env as CF_<KEY>_CLIENT_*.
def service_token(name, key):
    found = [t for t in cf("GET", f"/accounts/{AID}/access/service_tokens") if t["name"] == name]
    if found:
        print("service token exists", name, found[0]["client_id"])
        return found[0]
    t = cf("POST", f"/accounts/{AID}/access/service_tokens", {"name": name, "duration": "8760h"})
    env_save(f"CF_{key}_CLIENT_ID", t["client_id"])
    env_save(f"CF_{key}_CLIENT_SECRET", t["client_secret"])
    print("service token created", name, f"-> .env CF_{key}_CLIENT_ID / CF_{key}_CLIENT_SECRET")
    return t


st = service_token("n8n-claude-enquiry-api", "ENQUIRY")    # n8n / Claude -> Enquiry only
wa_st = service_token("n8n-whatsapp-notifier", "WHATSAPP")  # n8n -> WhatsApp notifier (Evolution sendText, notifier API)
cb_st = service_token("n8n-ceebuild-api", "CEEBUILD")       # n8n -> Ceebuild /api/n8n/* (PO mails read by n8n)
inv_st = service_token("n8n-invoice-api", "INVOICE")        # n8n -> Invoice backend (/agentError, /notfound, /excutedSucess)

# 5. Access apps (login: Google; any email unless CF_ALLOW_ANY_EMAIL=0)
# Google login (type "google"; staff_policy below decides which emails get in).
g_body = {"name": "Google", "type": "google", "config": {"client_id": GOOGLE_ID, "client_secret": GOOGLE_SECRET}}
g = [i for i in cf("GET", f"/accounts/{AID}/access/identity_providers") if i["type"] == "google"]
if g:
    cf("PUT", f"/accounts/{AID}/access/identity_providers/{g[0]['id']}", g_body); print("login method updated: Google")
    google_ids = [g[0]["id"]]
else:
    google_ids = [cf("POST", f"/accounts/{AID}/access/identity_providers", g_body)["id"]]
    print("created login method: Google")
if ALLOW_ANY_EMAIL:
    staff_policy = {"name": "Any email (company + external)", "decision": "allow", "include": [{"everyone": {}}]}
else:
    staff_policy = {"name": "Company email (" + ", ".join("@" + d for d in LOGIN_EMAIL_DOMAINS) + ")", "decision": "allow",
                    "include": [{"email_domain": {"domain": d}} for d in LOGIN_EMAIL_DOMAINS]}
apps = {a["name"]: a for a in cf("GET", f"/accounts/{AID}/access/apps")}


def upsert_app(name, hosts, policies):
    idp_ids = google_ids  # one login method -> auto-redirect straight to it, no chooser screen
    body = {"name": name, "type": "self_hosted", "domain": hosts[0],
            "destinations": [{"type": "public", "uri": h} for h in hosts],
            "session_duration": SESSION, "app_launcher_visible": True,
            "allowed_idps": idp_ids, "auto_redirect_to_identity": len(idp_ids) == 1,
            "policies": policies}
    if name in apps:
        cf("PUT", f"/accounts/{AID}/access/apps/{apps[name]['id']}", body); print("access app updated:", name)
    else:
        cf("POST", f"/accounts/{AID}/access/apps", body); print("access app created:", name)


upsert_app("Laser Office Dashboards",
           [f"{s}.{ZONE_NAME}" for s, _, _ in ROUTES if s != "enquiry" and s not in WHATSAPP_HOSTS + INVOICE_API_HOSTS + PUBLIC_HOSTS], [staff_policy])
upsert_app("Enquiry to Quotation", [f"enquiry.{ZONE_NAME}"],
           [staff_policy, {"name": "n8n / Claude service token", "decision": "non_identity",
                           "include": [{"service_token": {"token_id": st["id"]}}]}])

upsert_app("WhatsApp Notifier", [f"{s}.{ZONE_NAME}" for s in WHATSAPP_HOSTS],
           [staff_policy, {"name": "n8n WhatsApp service token", "decision": "non_identity",
                           "include": [{"service_token": {"token_id": wa_st["id"]}}]}])

upsert_app("Invoice Backend API", [f"{s}.{ZONE_NAME}" for s in INVOICE_API_HOSTS],
           [staff_policy, {"name": "n8n Invoice service token", "decision": "non_identity",
                           "include": [{"service_token": {"token_id": inv_st["id"]}}]}])

# Path app (more specific than the hostname app): only the n8n service token reaches /api/n8n.
# The dashboard checks its own x-api-key on these routes as well.
upsert_app("Ceebuild n8n API", [f"ceebuild.{ZONE_NAME}/api/n8n"],
           [{"name": "n8n Ceebuild service token", "decision": "non_identity",
             "include": [{"service_token": {"token_id": cb_st["id"]}}]}])

# Path app: outside services call n8n webhooks without a login; the editor stays behind the staff login.
upsert_app("n8n webhooks", [f"n8n.{ZONE_NAME}/webhook"],
           [{"name": "Public webhooks", "decision": "bypass", "include": [{"everyone": {}}]}])

# 6. ingress LAST: only after Access apps protect every hostname
ingress = [{"hostname": f"{s}.{ZONE_NAME}", "service": f"http://{'localhost' if s in LOCALHOST_ONLY else SERVER}:{p}",
            "originRequest": {}} for s, p, _ in ROUTES]
ingress.append({"service": "http_status:404"})
cf("PUT", f"/accounts/{AID}/cfd_tunnel/{TID}/configurations", {"config": {"ingress": ingress}})
print("ingress set:", len(ROUTES), "hostnames")


state = {"account_id": AID, "zone_id": ZID, "tunnel_id": TID, "tunnel_name": TUNNEL_NAME,
         "service_token_client_id": st["client_id"], "service_token_id": st["id"],
         "whatsapp_service_token_client_id": wa_st["client_id"], "whatsapp_service_token_id": wa_st["id"],
         "ceebuild_service_token_client_id": cb_st["client_id"], "ceebuild_service_token_id": cb_st["id"],
         "invoice_service_token_client_id": inv_st["client_id"], "invoice_service_token_id": inv_st["id"],
         "team_domain": cf("GET", f"/accounts/{AID}/access/organizations").get("auth_domain"),
         "routes": {f"https://{s}.{ZONE_NAME}": f"http://{'localhost' if s in LOCALHOST_ONLY else SERVER}:{p}  ({l})"
                    for s, p, l in ROUTES}}
print("state (no secrets):", json.dumps(state, indent=2))
