# Schemas for kubeconform

`deploy/test/render.sh` validates rendered manifests with kubeconform. Its default schemas cover Kubernetes' own kinds; a custom resource we write needs its schema here, at `<group>/<kind>_<version>.json`.

| File | Validates | From |
|---|---|---|
| `monitoring.coreos.com/servicemonitor_v1.json` | the shared chart's ServiceMonitor | the CRD `servicemonitors.monitoring.coreos.com` in kube-prometheus-stack 93.7.0 |
| `policies.kyverno.io/validatingpolicy_v1.json` | the policies in `platform/policies` | the CRD `validatingpolicies.policies.kyverno.io` in Kyverno's chart 3.10.0 |

Each is the CRD's `v1` `openAPIV3Schema`, taken from the add-on's pinned chart (`deploy/envs/kind/platform/`). When that chart's version changes, take it again. In WSL from the repo root, with `<release>`, `<chart>`, `<repository>`, `<version>` and `<namespace>` from the add-on's file, and `<crd>` from the table:

```bash
helm template <release> <chart> --repo <repository> --version <version> -n <namespace> --include-crds \
  -f deploy/platform/<release>/values.yaml |
  yq -N -o=json 'select(.kind == "CustomResourceDefinition" and .metadata.name == "<crd>")
    | .spec.versions[] | select(.name == "v1") | .schema.openAPIV3Schema' > deploy/test/schemas/<file>
```
