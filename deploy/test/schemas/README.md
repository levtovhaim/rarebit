# Schemas for kubeconform

`deploy/test/render.sh` validates rendered manifests with kubeconform. Its default schemas cover Kubernetes' own kinds; a custom resource we write needs its schema here, at `<group>/<kind>_<version>.json`.

| File | Validates | From |
|---|---|---|
| `monitoring.coreos.com/servicemonitor_v1.json` | the shared chart's ServiceMonitor | the CRD `servicemonitors.monitoring.coreos.com` in kube-prometheus-stack 93.7.0 |
| `policies.kyverno.io/validatingpolicy_v1.json` | the policies in `platform/policies` | the CRD `validatingpolicies.policies.kyverno.io` in Kyverno's chart 3.10.0 |

Each is the CRD's `v1` `openAPIV3Schema`, taken from the add-on's pinned chart (`deploy/envs/kind/platform/`), then made strict.
- **The CRD's schema lists the fields it knows, but doesn't refuse others,** so a misspelled field would pass kubeconform.
- **`jq` adds `"additionalProperties": false`** to every object that lists its properties, as kubeconform's own CRD converter does in strict mode. It skips the objects that may hold anything (`x-kubernetes-preserve-unknown-fields`).

When the chart's version changes, take the schema again. In WSL from the repo root, with `<release>`, `<chart>`, `<repository>`, `<version>` and `<namespace>` from the add-on's file, and `<crd>` from the table:

```bash
helm template <release> <chart> --repo <repository> --version <version> -n <namespace> --include-crds \
  -f deploy/platform/<release>/values.yaml |
  yq -N -o=json 'select(.kind == "CustomResourceDefinition" and .metadata.name == "<crd>")
    | .spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema' |
  jq 'walk(if type == "object" and has("properties") and (has("additionalProperties") | not)
      and ((.["x-kubernetes-preserve-unknown-fields"] // false) | not)
    then . + {additionalProperties: false} else . end)' > deploy/test/schemas/<file>
```

Argo CD's own kinds (Application, ApplicationSet, AppProject), which `deploy/argocd` holds, aren't stored here: the ApplicationSet schema alone is 2 MB. On each run, `render.sh` takes them in the same way from the Argo CD chart at the version `deploy/kind/kind.sh` installs.

The schemas are for kubeconform only. The chart's other linting (helm-unittest, `ct lint`, kube-linter) is in Part 5 of `deploy/test/render.sh` (ADR 0057).
