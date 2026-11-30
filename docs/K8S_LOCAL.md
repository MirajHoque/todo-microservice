# Local Kubernetes

The third way to run the system (after native and compose, see
`docs/LOCAL_DEV.md`): a real Kubernetes cluster on your Mac. It is
being built in step 4 of the roadmap, one piece at a time.

**Where we are (step 4a):** the cluster exists and Postgres runs in
it. The four services follow in 4b and 4c, one entry point for the
browser in 4d. Until then, keep using `make dev` or `make up` to
actually use the app.

## The commands

```bash
make k8s-up        # start the cluster (first time: a few minutes)
make k8s-apply     # send our YAML files to the cluster, wait for Postgres
make k8s-status    # what is running?
make k8s-psql      # psql shell in the cluster's Postgres — try \l
make k8s-down      # stop the cluster; everything is kept
make k8s-delete    # delete the cluster and its data
```

## What a cluster is, and which one we use

Kubernetes is a program that keeps containers running: you describe
what you want in YAML files ("one Postgres, with a 1Gi disk"), and it
makes that true — and keeps it true when a container crashes.

A real cluster is many machines. **minikube** gives you a one-machine
cluster in a small virtual machine on your Mac. It behaves like the
real thing, so the same files will work on AKS in step 5.

We use our own minikube *profile* called `todo`
(`minikube start -p todo`). A profile is a separate cluster, so the
default `minikube` cluster you already had is not touched.

`kubectl` is the command-line tool for any cluster. It keeps a list of
clusters it knows ("contexts"); `kubectl config get-contexts` shows
them, and the `*` marks the current one. `make k8s-up` makes `todo`
the current context. The Makefile always passes `--context todo`
anyway, so its commands can never land in another cluster.

## The files

```
deploy/k8s/
├── namespace.yaml      the "todo" namespace
├── storageclass.yaml   StorageClass standard-retain: what kind of disk the PVCs get
└── postgres.yaml       Secret + ConfigMap (scripts) + headless Service + StatefulSet
```

## Postgres: one primary, two standbys

Postgres runs as a StatefulSet with three pods, to learn what a
StatefulSet is for. Three plain Postgres pods would be three unrelated
databases (each pod gets its own empty disk), so they are set up as
**streaming replication**:

```
postgres-0   primary   accepts writes; runs db/init.sql on its first start
postgres-1   standby   started as a copy of postgres-0, follows it, read-only
postgres-2   standby   the same
```

- Pods start in order, each after the previous one is ready. A
  standby's **init container** (`clone-from-primary.sh`) copies the
  primary with `pg_basebackup` onto its empty disk before Postgres
  starts; after a restart it sees the data and skips the copy.
- The **headless Service** `postgres` gives each pod its own DNS name
  (`postgres-0.postgres`); the standbys find the primary by it.
- **Writes go to `postgres-0.postgres:5432`**, the primary's own name
  (the services use it from step 4b). Plain `postgres` answers with
  all three pods' IPs, so a client could land on a read-only standby.
- The disks come from the **StorageClass `standard-retain`**: deleting a
  PVC keeps the disk (`kubectl get pv` → `Released`), so you delete
  old disks yourself.
- **No failover:** if postgres-0 is down, nothing can write until the
  StatefulSet has restarted it. Automatic failover is what operators
  (CloudNativePG) add — and on AKS, Azure's managed Postgres does it.

See it work:

```bash
kubectl -n todo exec postgres-0 -- psql -U todo -d todo -c "select client_addr, state from pg_stat_replication"   # two standbys, streaming
kubectl -n todo exec postgres-1 -- psql -U todo -d todo -c "select pg_is_in_recovery()"                            # t = standby
kubectl -n todo exec postgres-0 -- psql -U todo -d todo -c "create table hello(msg text); insert into hello values ('hi')"
kubectl -n todo exec postgres-2 -- psql -U todo -d todo -c "select * from hello"                                   # copied already
kubectl -n todo exec postgres-1 -- psql -U todo -d todo -c "insert into hello values ('x')"                        # ERROR: read-only
kubectl -n todo logs postgres-1 -c clone-from-primary                                                              # what the init container did
```

Plain YAML files, nothing else: `make k8s-apply` is three
`kubectl apply` commands (open the `Makefile` to read them).

1. `kubectl apply -f deploy/k8s/namespace.yaml` — the namespace first,
   because everything else goes into it.
2. A ConfigMap called `postgres-init`, made directly from `db/init.sql`
   with `kubectl create configmap --from-file`. That way the SQL is not
   copied into a YAML file: `make db`, compose and the cluster all use
   the same `db/init.sql`.
3. `kubectl apply -f deploy/k8s/` — every YAML file in the folder.

`apply` means "make the cluster look like these files", so running it
again is safe: unchanged things are left alone.

(Tools like Kustomize or Helm help when the same files must differ
between clusters, for example local and AKS. We don't need that yet —
it can come with step 5.)

## The same thing in compose and in Kubernetes

Every file has comments; here is the map from what you already know:

| compose.yaml | Kubernetes | What it is |
|---|---|---|
| the project name `todo` | `Namespace` todo | A "folder" for everything of ours |
| `image:` + container settings | a **pod**, created by a `StatefulSet` (databases) or `Deployment` (services, from 4b) | The running container |
| the service name `postgres` as hostname | `Service` postgres | A fixed address in front of pods |
| `environment:` | `Secret` (and `ConfigMap`) | Settings handed to the container |
| the named volume | `PersistentVolumeClaim` | A disk that outlives the container |
| `healthcheck:` | `readinessProbe` | "Is it ready for traffic?" |
| mounting `db/init.sql` | a `ConfigMap` made from `db/init.sql` | The same SQL file, in one place |

The biggest difference: in compose *you* start containers. In
Kubernetes you only say what should exist, and a controller creates
the pods. Try it:

```bash
kubectl -n todo delete pod postgres-0   # "kill" the database
make k8s-status                         # a new postgres-0 is already starting
make k8s-psql                           # …with the same data: the disk was kept
```

## Looking around

```bash
kubectl -n todo get pods                     # the pods
kubectl -n todo describe pod postgres-0      # everything about one pod; "Events" at the end says what went wrong
kubectl -n todo logs postgres-0              # its logs (like docker logs)
kubectl -n todo get all                      # most object kinds at once
kubectl get namespaces                       # ours and the cluster's own (kube-system, …)
```

`-n todo` means "in the todo namespace". Without it kubectl looks in
`default`, which is empty.

## Good to know

- The cluster's Postgres is a **separate, empty database**. Your
  accounts and todos from `make db` / `make up` live in the Docker
  volume `todo-pgdata`, which the cluster cannot see. That is fine:
  the cluster is for learning Kubernetes, not for your data.
- The cluster uses none of the ports of the other two ways, so it can
  run next to them. Its virtual machine may use up to 4 GB of memory
  and 2 CPUs: `make k8s-down` when you don't need it.
- Right after `make k8s-up`, pods can show `Unknown` or `0/1` for
  half a minute while the cluster starts. Run `make k8s-status` again.
- `db/init.sql` only runs on an empty disk. To start over:
  `make k8s-delete`, `make k8s-up`, `make k8s-apply`.
- The disk settings in the StatefulSet (`volumeClaimTemplates`) can't
  be changed in place. To change them: `kubectl -n todo delete
  statefulset postgres`, delete the PVCs, then the released PVs
  (`kubectl get pv`), and apply again — the data is gone then.
- With `Retain`, deleting the PV object does not delete the data: the
  folder stays in the VM, and minikube names it after the namespace and
  PVC (`/tmp/hostpath-provisioner/todo/data-postgres-0`). A new PVC with
  the same name would get the OLD data back. To really start empty:
  `minikube ssh -p todo -- sudo rm -rf /tmp/hostpath-provisioner/todo`
  (only while no Postgres pods exist).
