# manifests/ — the pieces Funcom's depot does not ship

Funcom's Linux depot is more complete than it first looks. It contains the 27 CRD files, the
operator container images, the full BattleGroup world template with its placeholders, the secret
templates, the kubelet tuning, and two shell scripts (`world.sh`, `battlegroup.sh`) that between
them handle world creation and the entire server lifecycle. None of that needs to be rebuilt, and
nothing here tries to.

What the depot does **not** contain is the installation of the operators themselves. Their
`operator.sh` only ever runs `kubectl set image` and `kubectl replace` on CRDs — it *updates* an
existing installation. `k3s.sh` starts a service and scales deployments that are already there.
On the official setup those deployments come pre-baked inside an Alpine VHDX image, which is not
usable on Apple Silicon.

These five files are that missing installation, plus the one scheduler setting the world template
depends on. With them the VHDX drops out of the picture entirely.

| file | what it is | applied with |
|---|---|---|
| `namespace.yaml` | the `funcom-operators` namespace | `kubectl apply` |
| `rbac.yaml` | ServiceAccounts, leader-election Role + bindings, the two shared ClusterRoles, the eight ClusterRoleBindings | `kubectl apply` |
| `operators.yaml` | the four Deployments (manager + kube-rbac-proxy) and their eight Services | `envsubst` then `kubectl apply` |
| `webhooks.yaml` | the selfSigned Issuer, four Certificates, four ValidatingWebhookConfigurations (seven webhooks) | `kubectl apply` |
| `scheduler-config.yaml` | `KubeSchedulerConfiguration` with the `memory-focused-scheduler` profile | **copied into the VM**, never applied |

Each file carries its reasoning inline. This README covers what spans them.

## What is deliberately not here

**The four per-operator ClusterRoles.** `battlegroupoperator-manager-role` and its three
siblings are already shipped by Funcom, in `<depot>/images/operators/crds/rbac-update.yaml`. That
file is applied alongside the CRDs. They are not restated here: they are Funcom's content, they
change with the operator version, and a hand-maintained copy would go stale silently — a missing
verb shows up as a controller that logs `forbidden` once and then reconciles nothing.

The ClusterRoleBindings in `rbac.yaml` reference those roles by name. Kubernetes accepts a
binding to a ClusterRole that does not exist, so skipping `rbac-update.yaml` produces no error at
apply time and four operators that fail on every API call. Apply it.

**Anything from Funcom.** No images, no CRDs, no world template, no exported YAML. This directory
is written from scratch against a documented specification; the facts it encodes (image names,
flags, ports, webhook paths, RBAC subjects) are facts about how the software works, and the user
supplies the software.

## Order of operations

```
1  Namespace                kubectl apply -f manifests/namespace.yaml
2  cert-manager             upstream v1.16.2 release manifest — all three deployments
                            Available, cainjector included, before continuing
3  CRDs + operator RBAC     kubectl apply -f <depot>/images/operators/crds/
                            (the 26 CRDs and rbac-update.yaml, straight from the depot)
4  RBAC                     kubectl apply -f manifests/rbac.yaml
5  Operators                export OPERATOR_VERSION="$(cat <depot>/images/operators/version.txt)"
                            envsubst < manifests/operators.yaml | kubectl apply -f -
6  Webhooks + certificates  kubectl apply -f manifests/webhooks.yaml
7  Wait                     kubectl -n funcom-operators rollout status deploy/<each of the four>
                            kubectl -n funcom-operators get certificate      # all four Ready
8  Hand off                 <depot>/scripts/setup/world.sh, then battlegroup.sh
```

`scheduler-config.yaml` is not in that list because it is not applied to the cluster. It goes
into the VM at `/etc/rancher/k3s/scheduler.yaml`, together with the `kube-scheduler-arg` entry in
`/etc/rancher/k3s/config.yaml`, **before k3s first starts**. The file explains why.

Three ordering constraints are real, and each fails in a way that does not point at itself:

- **cert-manager before step 6.** Without a running `cert-manager-cainjector` the `caBundle` in
  the webhook configurations stays empty and every affected custom resource becomes unusable.
  The controller being healthy is not enough; cainjector is a separate deployment.
- **Webhooks after the operators, and no world before step 7.** All seven webhooks use
  `failurePolicy: Fail`. Between applying `webhooks.yaml` and the operator pods reaching Ready,
  the API server rejects CREATE, UPDATE *and* DELETE on `battlegroups`, `dataresets`,
  `serverrestarts`, `cachedfileoverlays`, `databaseoperations`, `servergroups` and
  `imagepreheats`. Running `world.sh` inside that window fails at the CR create.
- **Images on the node before step 5.** `imagePullPolicy: IfNotPresent` against a registry that
  is not publicly reachable, with no imagePullSecret in the namespace: the tags only resolve if
  the tarballs are already in the node's containerd image store. On Apple Silicon they also need
  their architecture field rewritten first (`scripts/rearch.py`) — containerd's CRI hides
  foreign-architecture images from the kubelet.

Teardown runs the middle constraint backwards: `DELETE` is validated too. Remove the custom
resources while the operators are still running, or delete the webhook configurations first,
otherwise the CRs cannot be deleted at all.

## Templating

`operators.yaml` contains exactly one placeholder, `${OPERATOR_VERSION}` — the image tag, shared
by all four images. It must match what the depot ships:

```sh
export OPERATOR_VERSION="$(cat <depot>/images/operators/version.txt)"   # e.g. v1.5.0
envsubst < manifests/operators.yaml | kubectl apply -f -
```

`envsubst` ships with GNU gettext and is **not** present on a stock macOS install. There is one
placeholder, so a substitution that needs no extra tooling works just as well:

```sh
sed "s|\${OPERATOR_VERSION}|$OPERATOR_VERSION|g" manifests/operators.yaml | kubectl apply -f -
```

The other four files need no substitution. The namespace name is intentionally not
parameterised: it is baked into the Certificates' `dnsNames`, the webhooks'
`clientConfig.service.namespace` and the `cert-manager.io/inject-ca-from` annotations, and
Funcom's own scripts expect it. A rename is a four-file edit, not a variable.

## The one intentional behavioural difference

The original deployments set `resources: {}` on all eight containers — no requests, no limits.
These manifests set both, and say so at the top of `operators.yaml`.

This is not tidying. On a single-node k3s inside a VM there is no other node to bleed into: during
this project a livelocking `db-utils` pod grew unbounded, the kubelet's eviction threshold was
reached at node level, and the VM took healthy pods down with it. Limits convert "the VM dies"
into "one container is OOMKilled and restarts", which leaves you something to read. The values are
sized from measured steady state (manager ~40 MiB and 1–2 mCPU, kube-rbac-proxy ~9 MiB and 1 mCPU)
with roughly an order of magnitude of headroom. If an operator is OOMKilled, raise the limit —
do not delete it.

Everything else matches the original's behaviour. Fields that Kubernetes defaults — rollout
strategy, `progressDeadlineSeconds`, `revisionHistoryLimit`, `dnsPolicy`, `restartPolicy`,
`terminationMessagePath`, the secret volume's `defaultMode`, `schedulerName: default-scheduler` —
are omitted rather than spelled out; the API server fills in exactly the values a working cluster
shows.

## Where the numbers come from

Every factual detail here was read off a working cluster before it was torn down, and
cross-checked against the depot where the depot has an opinion:

- Container images, flags, probe endpoints and timings, ports, volume mounts, labels and
  annotations: read from the running deployments.
- Image tags: confirmed against the `RepoTags` inside the depot's four operator tarballs and
  against `images/operators/version.txt`.
- The four manager ClusterRoles: compared rule by rule against the depot's `rbac-update.yaml` —
  identical, which is why this directory defers to that file.
- Webhook paths, resource lists, `failurePolicy`, `matchPolicy`, timeouts and the
  `inject-ca-from` annotations: read from the live ValidatingWebhookConfigurations.
- The scheduler profile: confirmed live, including that the game server pods request it, that
  they were bound rather than pinned, and that k3s passed `--config` to its embedded scheduler.
  The reasoning is written out in `scheduler-config.yaml`.
- Resource sizing: `kubectl top pods --containers` against the healthy cluster.

`kube-rbac-proxy` is the one image here that is neither Funcom's nor cert-manager's:
`quay.io/brancz/kube-rbac-proxy:v0.18.1`, upstream. Older manifests circulating publicly reference
`bitnami/kube-rbac-proxy`; that repository is gone, and anything copied from them fails with
`ImagePullBackOff`.

## Checking the syntax

```sh
for f in manifests/*.yaml; do
  python3 -c "import yaml,sys; list(yaml.safe_load_all(open(sys.argv[1])))" "$f" && echo "ok  $f"
done
```

`operators.yaml` parses as-is — `${OPERATOR_VERSION}` sits inside a quoted scalar. For a
server-side check without applying anything:

```sh
envsubst < manifests/operators.yaml | kubectl apply --dry-run=server -f -
```

which needs the namespace and CRDs to exist already.
