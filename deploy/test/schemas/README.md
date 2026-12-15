# Schemas for kubeconform

`deploy/test/render.sh` validates rendered manifests with kubeconform, against the schemas of prod's Kubernetes version (`kubernetes_version` in `infra/live/prod/eks/terragrunt.hcl`, as `<minor>.0`). Its default schemas cover Kubernetes' own kinds; a custom resource we write needs its schema here, at `<group>/<kind>_<version>.json`.

| File | Validates | From |
|---|---|---|
| `monitoring.coreos.com/servicemonitor_v1.json` | the shared chart's ServiceMonitor | the CRD `servicemonitors.monitoring.coreos.com` in kube-prometheus-stack 93.7.0 |
| `policies.kyverno.io/validatingpolicy_v1.json` | the policies in `platform/policies` | the CRD `validatingpolicies.policies.kyverno.io` in Kyverno's chart 3.10.0 |
| `karpenter.sh/nodepool_v1.json` | `deploy/platform/karpenter-nodes/nodepool.yaml` | the CRD `nodepools.karpenter.sh` in Karpenter's chart 1.15.3 (`--include-crds`: it keeps them in `crds/`) |
| `karpenter.k8s.aws/ec2nodeclass_v1.json` | `deploy/platform/karpenter-nodes/ec2nodeclass.yaml` | the CRD `ec2nodeclasses.karpenter.k8s.aws` in Karpenter's chart 1.15.3 |
| `external-secrets.io/externalsecret_v1.json` | `deploy/platform/external-secrets-config`, `deploy/platform/rarebit-secrets` | the CRD `externalsecrets.external-secrets.io` in External Secrets' chart 2.15.0 |
| `monitoring.coreos.com/prometheusrule_v1.json` | the alerts in `deploy/platform/alerts` | the CRD `prometheusrules.monitoring.coreos.com` in kube-prometheus-stack 93.7.0 |
| `keda.sh/scaledobject_v1alpha1.json` | the shared chart's ScaledObject | the CRD `scaledobjects.keda.sh` in KEDA's chart 2.21.1 (its version is `v1alpha1`, not `v1`: select that one in the command below) |
| `elbv2.k8s.aws/ingressclassparams_v1beta1.json` | the AWS Load Balancer Controller chart's IngressClassParams (`deploy/platform/aws-load-balancer-controller`, ADR 0175) | the CRD `ingressclassparams.elbv2.k8s.aws` in the AWS Load Balancer Controller's chart 3.6.3 (its version is `v1beta1`: select that one in the command below) |
| `postgresql.cnpg.io/scheduledbackup_v1.json` | the Postgres chart's ScheduledBackup (`deploy/platform/postgres`) | the CRD `scheduledbackups.postgresql.cnpg.io` in CloudNativePG's chart 0.29.2 |

Two kinds are skipped instead: CloudNativePG's `Cluster` and External Secrets' `ClusterSecretStore`, whose schemas are 420 and 455 KB (the second lists every secret provider).

Each is the CRD's `v1` `openAPIV3Schema`, taken from the add-on's pinned chart (`deploy/envs/<env>/platform/`), then made strict.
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

For a chart in an OCI registry (Karpenter's), `<chart> --repo <repository>` is `oci://<repository>/<chart>`.

Argo CD's own kinds (Application, ApplicationSet, AppProject), which `deploy/argocd` holds, aren't stored here: the ApplicationSet schema alone is 2 MB. On each run, `render.sh` takes them in the same way from the Argo CD chart at the version `deploy/argocd/chart.yaml` pins.

The schemas are for kubeconform only. The chart's other linting (helm-unittest, `ct lint`, kube-linter) is in Part 5 of `deploy/test/render.sh` (ADR 0057).
