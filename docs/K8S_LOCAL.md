# Local Kubernetes

The third way to run the system (after native and compose, see
`docs/LOCAL_DEV.md`): a real Kubernetes cluster on your Mac. It is
being built in step 4 of the roadmap, one piece at a time.

**Where we are (step 4c):** the whole system runs in the cluster —
Postgres, auth, todo, the agent and web. You open it through a tunnel
(`make k8s-forward`, then http://localhost:13000); step 4d gives it a
real entry point.

## The commands

```bash
make k8s-up        # start the cluster (first time: a few minutes)
make k8s-images    # build the four service images and copy them into the cluster
make k8s-apply     # send our YAML files to the cluster, wait until every pod is ready
make k8s-status    # what is running?
make k8s-forward   # open the app: http://localhost:13000 (Ctrl+C stops)
make k8s-psql      # psql shell in the cluster's Postgres — try \l
make k8s-down      # stop the cluster; everything is kept
make k8s-delete    # delete the cluster and its data
```

The first time: `make k8s-up`, `make k8s-images`, `make k8s-apply`,
`make k8s-forward`, then open http://localhost:13000 and register —
the cluster has its own database, so your usual account isn't there.

After changing code: `make k8s-images` again (it replaces the pods;
only one service: `make k8s-images K8S_SERVICES=agent`).
After changing a YAML file: `make k8s-apply` again.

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
├── postgres.yaml       Secret + ConfigMap (scripts) + headless Service + StatefulSet
├── auth.yaml           ConfigMap + Secret (database) + Deployment + Service
├── todo.yaml           the same for todo
├── agent.yaml          the same for the agent
└── web.yaml            ConfigMap (the three addresses) + Deployment + Service
```

Three objects are not in any file, because `make k8s-apply` makes them
from files you already have:

| Object | Made from | Why not a YAML file |
|---|---|---|
| ConfigMap `postgres-init` | `db/init.sql` | The SQL stays in one place |
| Secret `jwt` | the `JWT_SECRET` line of `services/auth/.env` | A real secret never goes in git |
| Secret `openrouter` | the `OPENROUTER_API_KEY` line of `services/agent/.env` | The same |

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

## auth and todo: Deployments

Each Go service is four objects (read `deploy/k8s/auth.yaml`, every
line is explained there):

| Object | auth | What it is |
|---|---|---|
| ConfigMap | `auth-config` | Plain settings: `PORT`, `ENV=production`, log level, … |
| Secret | `auth-db` | `DATABASE_URL` — it contains a password |
| Deployment | `auth` | Two identical pods running the `todo-auth:local` image |
| Service | `auth` | One address, `auth:8081`, in front of both pods |

All keys of the ConfigMap and the Secrets become environment variables
(`envFrom`) — exactly what the Go config package already reads. Same
code as `make dev`; only the source of the settings changed.

### Deployment vs StatefulSet, side by side

You now have both kinds in the cluster:

```bash
make k8s-status
#  auth-5bc987d787-n4swm   ← Deployment: random names, no own disk, any pod will do
#  postgres-0              ← StatefulSet: fixed names, own disk each
```

And both kinds of Service: `postgres` is **headless** (one DNS name
per pod, because it matters which pod you reach — writes must go to
the primary), `auth` and `todo` are **normal** (one virtual IP, and
Kubernetes spreads the requests over the ready pods, because any pod
will do). That is why `DATABASE_URL` says `postgres-0.postgres`, while
the agent will later simply call `http://todo:8082`.

### Where the images come from

The cluster runs in its own virtual machine and cannot see your Mac's
Docker images; they are on no registry yet (ACR comes in step 5). So
`make k8s-images` builds them with `docker build` and copies them in
with `minikube image load`. In the YAML, `imagePullPolicy: Never`
means "use the copy in the cluster, never try to download it".

### The three probes

| Probe | Question | When it fails |
|---|---|---|
| `startupProbe` (`/health`) | Have you finished starting? | Keep waiting (up to 90s); the other probes don't run yet |
| `readinessProbe` (`/health/ready`) | May I send you traffic? Checks the database too | The Service skips this pod — it is **not** restarted |
| `livenessProbe` (`/health`) | Are you still alive? | 3 failures in a row → the container is restarted |

Why liveness does *not* check the database: if Postgres is down for a
moment, restarting every service pod helps nobody. The pods go "not
ready" instead and come back by themselves.

Why the startup probe: all pods start at the same moment, and auth
and todo are usually up before Postgres is. They now wait for it (up
to 60s, `Wait` in `libs/go/postgres`) instead of crashing, but while
waiting they don't answer HTTP yet — without a startup probe, the
liveness probe would call that "dead" after 30s and restart them.

### Two copies at once

Both pods of a service start together, so both would run the same
new migration at the same time and one would crash. The shared
migration runner takes a Postgres *advisory lock* first: one pod
migrates, the other waits and then finds nothing left to do. On the
very first start (a new cluster) you see it in the logs — one pod says
`migration applied`, the other `database schema is up to date`:

```bash
kubectl -n todo logs deployment/auth      # one of the two pods
kubectl -n todo logs -l app=auth --prefix --tail=-1 | grep -i "migration\|schema"   # both pods
```

### Try it

```bash
make k8s-forward          # leave it running; in a second terminal:

curl localhost:18082/health/ready
TOKEN=$(curl -s -X POST localhost:18081/api/v1/auth/register \
  -H 'Content-Type: application/json' \
  -d '{"email":"me@example.com","password":"a-long-password","name":"Me"}' \
  | sed -E 's/.*"token":"([^"]+)".*/\1/')
curl -X POST localhost:18082/api/v1/todos -H "Authorization: Bearer $TOKEN" \
  -H 'Content-Type: application/json' -d '{"title":"from the cluster"}'
curl localhost:18082/api/v1/todos -H "Authorization: Bearer $TOKEN"
```

`port-forward` is a tunnel from a port on your Mac to the Service, for
trying things out. It always sticks to **one** pod (if that pod is
deleted, restart the forward). Real traffic will come in through one
entry point in step 4d.

### Watch Kubernetes fix things

```bash
kubectl -n todo delete pod -l app=todo --wait=false   # "kill" both todo pods
kubectl -n todo get pods -w                           # new ones start at once (Ctrl+C)

kubectl -n todo scale deployment todo --replicas=3    # a third copy
kubectl -n todo scale deployment todo --replicas=2    # back (next apply resets it anyway)
```

## agent and web: the whole system

`agent.yaml` is built like `auth.yaml`. `web.yaml` is smaller: web
has no database and no secrets, only a ConfigMap with the three
addresses its `proxy.ts` forwards to.

```
browser ── localhost:13000 (tunnel) ──▶ web ──▶ auth:8081
                                            ──▶ todo:8082
                                            ──▶ agent:8083 ──▶ todo:8082
                                                           ──▶ OpenRouter (internet)
```

Everything after the tunnel happens inside the cluster, by Service
name — the same names compose used (`http://todo:8082`), which is why
the services need no code change.

Open http://localhost:13000, register, add a todo, and chat. Then
watch the pods do the work:

```bash
kubectl -n todo logs -l app=web --tail=5      # the page loads
kubectl -n todo logs -l app=agent --tail=5    # the chat, and its calls to todo
```

### Two agent pods, one memory

A chat's history, the pending "Confirm" deletes and the rate limits
all live in Postgres, not inside the agent process. So it doesn't
matter which agent pod answers — try it:

```bash
# 1. in the chat: "Remember the code word: mango"
kubectl -n todo logs -l app=agent --prefix --tail=-1 --since=1m | grep agent/chat   # which pod answered
kubectl -n todo delete pod <that pod>                              # gone
# 2. in the chat: "What was the code word?"  → "Mango", from the other pod
```

This is why the roadmap said "agent memory in Postgres, so any
replica can serve any request" back in step 2.

### Why one pod gets all the requests

`kubectl -n todo logs -l app=agent` usually shows one agent pod doing
all the chats. A normal Service spreads **connections**, not single
requests — and web keeps one connection to the agent open and reuses
it. New connections (after a pod restart, from another web pod) can
land on the other pod. Real request-by-request balancing needs a
service mesh (Linkerd, on the roadmap under "Later").

### The secrets

The agent gets four sets of environment variables: its ConfigMap,
`agent-db` (its database address), `jwt` and `openrouter`. The last
two come from your `.env` files via `make k8s-apply`. Check that one
arrived without printing it:

```bash
kubectl -n todo get secret openrouter    # DATA 1 = one key inside
```

After changing `OPENROUTER_API_KEY` in `services/agent/.env`: run
`make k8s-apply`, then `kubectl -n todo rollout restart deployment/agent`.

## The same thing in compose and in Kubernetes

Every file has comments; here is the map from what you already know:

| compose.yaml | Kubernetes | What it is |
|---|---|---|
| the project name `todo` | `Namespace` todo | A "folder" for everything of ours |
| `image:` + container settings | a **pod**, created by a `StatefulSet` (Postgres) or a `Deployment` (auth, todo, agent, web) | The running container |
| the service name as hostname (`postgres`, `todo`) | a `Service` with that name | A fixed address in front of pods |
| `env_file:` + `environment:` | `ConfigMap` (plain settings) + `Secret` (passwords), via `envFrom` | Settings handed to the container |
| the named volume | `PersistentVolumeClaim` | A disk that outlives the container |
| `build:` | `make k8s-images` (build on the Mac, copy into the cluster) | Where the image comes from |
| `healthcheck:` | `readinessProbe`, plus `livenessProbe` and `startupProbe` | "Ready for traffic?", "alive?", "started?" |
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
  `make k8s-delete`, `make k8s-up`, `make k8s-images`, `make k8s-apply`.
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
- A pod in `ErrImageNeverPull`: its image is not in the cluster (for
  example after `make k8s-delete`). Run `make k8s-images`.
- auth or todo pods `Running` but `0/1` for a while: they are waiting
  for Postgres (`kubectl -n todo logs -l app=auth` shows "database not
  reachable yet, retrying"). Normal on the first start, while the
  cluster downloads the Postgres image.
- `make k8s-images` hanging on "copy into the cluster" for minutes
  (seen once, right after the cluster had started): press Ctrl+C and
  run it again.
- `JWT_SECRET` (and `OPENROUTER_API_KEY`) in the cluster come from the `.env` files. After
  changing it there, run `make k8s-apply` and then
  `kubectl -n todo rollout restart deployment/auth deployment/todo deployment/agent`
  (pods read environment variables only when they start).
- `kubectl logs -l app=…` (several pods at once) shows only the **last
  10 lines** of each pod, and the probes write a line every few
  seconds. Add `--tail=-1` for everything, and `--prefix` to see which
  pod wrote each line.
