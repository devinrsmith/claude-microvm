# Checks and normalises EGRESS_ENDPOINTS (README "User-defined endpoints"),
# a JSON list of credentialed endpoints for the sealed modes' proxy. Input:
# the file. Output: {"errors": [...]} naming every problem, or
# {"endpoints": [...]}, one normalised entry per endpoint, which the launcher
# turns into the proxy's config, the guest's env and git config, the session
# contract and the launch record.
#
#   --argjson reserved  the built-in endpoints' names (their prefixes)
#   --arg guest         where the guest reaches the proxy, <addr>:<port>
#
# What only the host can tell — a credential variable that is set, a key file
# that is readable — the launcher checks after this.

def fields: ["name", "upstream", "credential", "auth", "header", "rules", "tunnel", "git"];
def str: type == "string";
# A rule as the proxy reads it (microvm-policy proxy/rules.go): an optional
# uppercase method, whitespace, a clean absolute path below the root, an
# optional $ for that exact path.
def rule_re: "^(?:(?<m>[A-Z]+)[ \t]+)?(?<p>/[^ \t$%\\\\]+)(?<x>\\$?)$";
def upstream_re: "^https://(?<host>[a-z0-9]([a-z0-9.-]*[a-z0-9])?)(?<port>:[0-9]{1,5})?(?<base>(/[A-Za-z0-9._~-]+)*)$";

def rule_errors:
  if (str | not) then "rule \(tojson) must be a string"
  else ([capture(rule_re)] | .[0]) as $c
    | if $c == null then
        "rule \(tojson) must be an optional method (GET, POST, …) and a path starting with /, optionally ending in $"
      elif ($c.p[1:] | split("/") | any(. == "" or . == "." or . == ".." or (contains("*") and . != "*"))) then
        "rule \(tojson): the path must be clean (no //, trailing /, . or .. segment), and * a whole segment"
      else empty end
  end;

def upstream_errors:
  if (str | not) or (test(upstream_re) | not) then
    "upstream must be https://<host>[:<port>][/<base path>]: lowercase host, no trailing slash, query or user (got \(tojson))"
  elif (capture(upstream_re) | (.host | contains("..")) or (.base | split("/") | any(. == "." or . == ".."))) then
    "upstream \(tojson) has an empty host label or a . or .. segment"
  else empty end;

def credential_errors:
  if type != "object" or ((keys != ["env"]) and (keys != ["file"])) then
    "credential must be {\"env\": \"NAME\"} (a variable on the host) or {\"file\": \"/absolute/path\"} (a key file), got \(tojson)"
  elif has("env") then
    (if (.env | str) and (.env | test("^[A-Za-z_][A-Za-z0-9_]*$")) then empty else "credential.env must be a variable name, got \(.env | tojson)" end)
  else
    (if (.file | str) and (.file | startswith("/")) then empty else "credential.file must be an absolute path, got \(.file | tojson)" end)
  end;

def auth_errors:
  if type != "object" then "auth must be an object, {\"scheme\": \"bearer\"|\"basic\"|\"token\"[, \"user\": …]}, got \(tojson)"
  else
    ((keys - ["scheme", "user"])[] | "auth: unknown field \"\(.)\""),
    (if (.scheme | IN("bearer", "basic", "token")) then empty else "auth.scheme must be bearer, basic or token, got \(.scheme | tojson)" end),
    (if .scheme == "basic" then
       (if (.user | str) and .user != "" and (.user | test("[:\r\n]") | not) then empty
        else "auth.user is required with scheme basic: a user name without a colon (GitHub: x-access-token, Forgejo: the account name)" end)
     elif has("user") then "auth.user applies to scheme basic only"
     else empty end)
  end;

def entry_errors($reserved):
  if type != "object" then "must be an object, got \(tojson)"
  else
    ((keys - fields)[] | "unknown field \"\(.)\""),
    (.name as $n
      | if ($n | str | not) or ($n | test("^[a-z][a-z0-9-]*$") | not) then
          "name must be lowercase letters, digits and -, starting with a letter (got \($n | tojson))"
        elif any($reserved[]; . == $n) then
          "name \"\($n)\" is a built-in endpoint's (\($reserved | join(", ")))"
        else empty end),
    (.upstream | upstream_errors),
    (if has("credential") then (.credential | credential_errors) else "credential is required: {\"env\": \"NAME\"} or {\"file\": \"/absolute/path\"}" end),
    (if has("auth") and has("header") then
       "auth and header are exclusive: auth sends the credential in Authorization, header in a header of its own"
     elif has("header") then
       (if (.header | str) and (.header | test("^[a-z0-9][a-z0-9-]*$")) and .header != "authorization" then empty
        else "header must be a lowercase header name other than authorization (auth is for that), got \(.header | tojson)" end)
     elif has("auth") then (.auth | auth_errors)
     else empty end),
    (if (.rules | type) != "array" or (.rules | length) == 0 then
       "rules must be a non-empty list: an endpoint grants only what its rules name"
     else (.rules[] | rule_errors) end),
    (if has("tunnel") and (.tunnel | IN("closed", "open") | not) then "tunnel must be closed or open, got \(.tunnel | tojson)" else empty end),
    (if has("git") and (.git | type) != "boolean" then "git must be true or false, got \(.git | tojson)" else empty end)
  end;

def normalise($guest):
  (.upstream | capture(upstream_re)) as $u
  | (if has("header") then null else (.auth // {scheme: "bearer"}) end) as $auth
  | {name, upstream, credential,
     rules: [.rules[] | capture(rule_re) | (if .m then .m + " " else "" end) + .p + .x],
     origin: ("https://" + $u.host + ($u.port // "")),
     host: $u.host,
     base: $u.base,
     header: (if $auth == null then .header else "authorization" end),
     authScheme: ($auth.scheme // null),
     authUser: ($auth.user // null),
     # The proxy takes an origin; a base path becomes part of every rule, and
     # of the URL the guest is given, so both stay relative to the upstream.
     allowedPaths: [.rules[] | capture(rule_re) | (if .m then .m + " " else "" end) + $u.base + .p + .x],
     tunnel: (.tunnel // "closed"),
     git: (.git // false),
     var: ("EGRESS_ENDPOINT_" + (.name | ascii_upcase | gsub("-"; "_")) + "_URL"),
     url: ("http://" + $guest + "/" + .name + $u.base)};

if type != "array" then {errors: ["must be a JSON list of endpoints, got \(type)"]}
else
  ([to_entries[] | .key as $i | .value
     | ("[\($i)]" + (if (type == "object" and (.name | str)) then " \(.name)" else "" end)) as $w
     | entry_errors($reserved) | "\($w): \(.)"]
   + ([.[] | objects | .name | strings] | group_by(.) | map(select(length > 1) | "name \"\(.[0])\" is used \(length) times"))
   # git rewrites a URL by its longest matching prefix: two endpoints on one
   # host would leave the ssh forms to chance.
   + ([.[] | objects | select(.git == true) | .upstream | strings | [capture("^https://(?<h>[^/:]+)")] | .[0].h // empty]
      | group_by(.) | map(select(length > 1) | "git: true on \(length) endpoints for \(.[0]): its URLs can be rewritten to one of them only"))
  ) as $errors
  | if $errors != [] then {errors: $errors} else {endpoints: map(normalise($guest))} end
end
