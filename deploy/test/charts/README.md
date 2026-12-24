# Charts the deploy check keeps a copy of

`make deploy` downloads every add-on's chart from its repository. public.ecr.aws, where Karpenter's chart is published, limits downloads by address, and GitHub's runners share theirs: it refused two runs on 2026-12-24 with "Data limit exceeded", and another try from the same machine gets the same answer. When it says "too many requests", the check uses the copy here and says so in its output ([`fetch.sh`](../fetch.sh), [ADR 0196](../../../docs/adr/0196-a-copy-of-a-chart-for-the-deploy-check.md)).

| File | From | License |
|---|---|---|
| `karpenter-1.15.3.tgz` | `oci://public.ecr.aws/karpenter/karpenter`, digest `sha256:7fadb5574dc4cdbdbac29658357289be48e98ac37685114a9b87223328fe56ed` | Apache-2.0 ([text](LICENSE-karpenter.txt)) |

- **Only this check uses it.** A cluster gets the chart from its repository, as `deploy/envs/prod/platform/karpenter.yaml` says.
- **Only for "too many requests".** Any other error fails the check, so a mistyped repository or version is caught here.
- **It can't drift unseen:** in every run in which the repository answers, the check compares the two, byte for byte. A copy of a version that no add-on pins fails the check.
- **After an update of the chart,** replace the file, its row and its digest:

  ```bash
  helm pull oci://public.ecr.aws/karpenter/karpenter --version <version> -d deploy/test/charts
  ```
