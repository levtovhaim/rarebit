# NetworkPolicy, read offline (ADR 0174): whether a connection is allowed, and each policy as one line of text.
# deploy/test/render.sh loads it (jq -L deploy/test 'include "netpol"; ...') on the app namespace's policies.
#
# An endpoint is a pod, {"ns": <namespace>, "labels": {...}}, or an address outside every pod, {"ip": "a.b.c.d"}.
# A pod is never matched by an ipBlock: what an ipBlock does to a pod's own address is left to each network plugin
# (the Kubernetes docs), so no path here relies on it.

# sel_match($labels): a LabelSelector (.) matches these labels. An empty selector matches every set.
def sel_match($labels):
  ((.matchLabels // {}) | to_entries | all(.value == $labels[.key])) and
  ((.matchExpressions // []) | all(
    .key as $k | .values as $vs |
    if .operator == "In" then ($labels | has($k)) and (($vs // []) | any(. == $labels[$k]))
    elif .operator == "NotIn" then (($labels | has($k)) | not) or (($vs // []) | any(. == $labels[$k]) | not)
    elif .operator == "Exists" then $labels | has($k)
    elif .operator == "DoesNotExist" then $labels | has($k) | not
    else false end));

def ip_number: split(".") | map(tonumber) | .[0] * 16777216 + .[1] * 65536 + .[2] * 256 + .[3];
# in_cidr($ip): the CIDR (.) holds the address
def in_cidr($ip):
  split("/") as [$net, $bits] | pow(2; 32 - ($bits | tonumber)) as $size |
  (($ip | ip_number) / $size | floor) == (($net | ip_number) / $size | floor);

# peer_match($ns; $ep): a NetworkPolicyPeer (.) of a policy in namespace $ns matches the endpoint
def peer_match($ns; $ep):
  if has("ipBlock") then
    ($ep | has("ip")) and (.ipBlock.cidr | in_cidr($ep.ip)) and ((.ipBlock.except // []) | all(in_cidr($ep.ip) | not))
  elif ($ep | has("ip")) then false
  elif has("namespaceSelector") then
    (.namespaceSelector | sel_match({"kubernetes.io/metadata.name": $ep.ns})) and ((.podSelector // {}) | sel_match($ep.labels))
  else
    $ep.ns == $ns and (.podSelector | sel_match($ep.labels))
  end;

# A rule's ports (.) take this port: no ports means every port, a port with no number every port of its protocol
def port_match($port; $proto):
  (. // []) as $ps | ($ps | length) == 0 or
  ($ps | any((.protocol // "TCP") == $proto and (.port == null or .port == $port or (.endPort != null and .port <= $port and $port <= .endPort))));

# A policy's types, as the API server defaults them: Ingress always, Egress when it has egress rules
def types: .spec.policyTypes // (["Ingress"] + (if .spec.egress then ["Egress"] else [] end));

# side_ok($ns; $type; $peers_key; $rules_key; $self; $other; $port; $proto): the policies (.) of namespace $ns let
# $self take this connection on its $type side, to or from $other. A pod outside $ns, an address, or a pod no policy
# of that type selects, isn't held back by these policies.
def side_ok($ns; $type; $rules_key; $peers_key; $self; $other; $port; $proto):
  [.[] | select(types | any(. == $type)) | select(.spec.podSelector | sel_match($self.labels // {}))] as $pols |
  if ($self | has("ns") | not) or $self.ns != $ns or ($pols | length) == 0 then true
  else $pols | any(.spec[$rules_key] // [] | any(
    (.[$peers_key] // []) as $peers |
    (($peers | length) == 0 or ($peers | any(peer_match($ns; $other)))) and (.ports | port_match($port; $proto))))
  end;

# allowed($ns; $src; $dst; $port; $proto): the policies (.) of namespace $ns let $src open this connection to $dst
def allowed($ns; $src; $dst; $port; $proto):
  side_ok($ns; "Egress"; "egress"; "to"; $src; $dst; $port; $proto) and
  side_ok($ns; "Ingress"; "ingress"; "from"; $dst; $src; $port; $proto);

# Each policy (.) as one line: name, types, the pods it selects, then each rule's peers and ports. The name label
# (app.kubernetes.io/name) shows as its value, a list of names as a+b; "ALL" selects every pod; a peer in another
# namespace shows as <namespace>/<pods>, "?" for a namespace selector it can't read.
def selector_text:
  if (. // {}) == {} then "ALL"
  else ([(.matchLabels // {}) | to_entries[] | if .key == "app.kubernetes.io/name" then .value else .key + "=" + .value end] +
    [(.matchExpressions // [])[] | if .key == "app.kubernetes.io/name" and .operator == "In" then (.values | sort | join("+"))
      else .key + " " + .operator + " " + ((.values // []) | sort | join(",")) end]) | join(",")
  end;
def peer_text:
  if has("ipBlock") then .ipBlock.cidr + (if .ipBlock.except then " except " + (.ipBlock.except | sort | join(",")) else "" end)
  elif has("namespaceSelector") then
    (if (.namespaceSelector | keys) == ["matchLabels"] and (.namespaceSelector.matchLabels | keys) == ["kubernetes.io/metadata.name"]
      then .namespaceSelector.matchLabels["kubernetes.io/metadata.name"] else "?" end) + "/" +
    (if (.podSelector // {}) == {} then "" else (.podSelector | selector_text) end)
  else .podSelector | selector_text end;
def peers_text: if (. // []) | length == 0 then "ANY" else map(peer_text) | join(" | ") end;
def ports_text: if (. // []) | length == 0 then "all" else map((.protocol // "TCP") + "/" + (.port | tostring) + (if .endPort then "-" + (.endPort | tostring) else "" end)) | sort | join(",") end;
def policy_text:
  ([.metadata.name + " [" + (types | sort | join(",")) + "] " + (.spec.podSelector | selector_text)] +
    [.spec.ingress[]? | "in from " + (.from | peers_text) + " @ " + (.ports | ports_text)] +
    [.spec.egress[]? | "out to " + (.to | peers_text) + " @ " + (.ports | ports_text)]) | join("; ");
