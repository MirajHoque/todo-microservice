# ============================================================
# Root Makefile — runs the database and helps run each service.
# Each service also has its own Makefile in services/<name>/.
#
# Day to day we run every service natively, one terminal each,
# so you see how they start, log and find each other
# (see docs/LOCAL_DEV.md). Only Postgres runs in Docker.
#
#   make db                      → start Postgres (plain docker run)
#                                  + create each service's user/database
#   make svc SERVICE=todo CMD=dev → run one service natively
#   make psql-auth               → psql shell in the auth service's database (auth_db)
#   make psql-todo               → psql shell in the todo service's database (todo_db)
#   make psql-agent              → psql shell in the agent's database (agent_db)
#   make psql                    → psql shell as the server's admin user (sees every database)
#   make db-stop                 → stop Postgres (data is kept)
#   make db-reset                → delete Postgres and all its data
#
# The second way: everything in containers (compose.yaml).
# Same ports and same data, so stop the native terminals first.
#   make up                      → build + start Postgres and all four services
#   make ps                      → what is running, and is it healthy?
#   make logs                    → follow all logs (make logs SERVICE=auth for one)
#   make down                    → stop and remove the containers (data is kept)
#
# The third way (step 4, being built): a local Kubernetes cluster.
#   make k8s-up                  → start the minikube cluster "todo"
#   make k8s-images              → build the four service images, copy them into the cluster
#   make k8s-apply               → apply the YAML files in deploy/k8s/ to it
#   make k8s-status              → what runs in the cluster?
#   make k8s-forward             → open the app from the Mac: http://localhost:13000
#   make k8s-psql                → psql shell in the cluster's Postgres (admin)
#   make k8s-down                → stop the cluster (everything is kept)
#   make k8s-delete              → delete the cluster and its data
# ============================================================

SERVICE ?= todo
CMD     ?= build

# ── Local Postgres settings ──────────────────────────────────
# Local-only credentials — this database is never reachable from
# outside your machine. Host port 5433 because a Postgres installed
# on the Mac already uses 5432. services/<name>/.env points here.
#
# DB_USER / DB_NAME are the server's ADMIN user and its default
# database (named "todo" since the monolith days). No service logs in
# with them: each service has its own user + database (db/init.sql).
# The admin is only used by this Makefile, to create those.
DB_CONTAINER := todo-postgres
DB_IMAGE     := postgres:18-alpine
DB_VOLUME    := todo-pgdata
DB_PORT      := 5433
DB_USER      := todo
DB_PASSWORD  := todo
DB_NAME      := todo

.PHONY: db db-init db-stop db-reset psql psql-auth psql-todo psql-agent up down ps logs svc help

## db: start Postgres in Docker (creates it the first time) and wait until ready
#  First run: `docker run` downloads the image (if needed) and creates the
#  container; Postgres then creates the user + database from the -e vars.
#  Later runs: the container already exists, so `docker start` just starts it.
#  -v names the volume, so data survives deleting the container.
db:
	@docker start $(DB_CONTAINER) >/dev/null 2>&1 || \
	docker run -d --name $(DB_CONTAINER) \
		-e POSTGRES_USER=$(DB_USER) \
		-e POSTGRES_PASSWORD=$(DB_PASSWORD) \
		-e POSTGRES_DB=$(DB_NAME) \
		-p $(DB_PORT):5432 \
		-v $(DB_VOLUME):/var/lib/postgresql \
		--health-cmd "pg_isready -U $(DB_USER) -d $(DB_NAME)" \
		--health-interval 5s \
		$(DB_IMAGE) >/dev/null
	@echo "→ Waiting for Postgres..."
	@until docker exec $(DB_CONTAINER) pg_isready -U $(DB_USER) -d $(DB_NAME) >/dev/null 2>&1; do sleep 1; done
	@echo "✓ Postgres ready on localhost:$(DB_PORT) (user/password/db: $(DB_USER))"
	@$(MAKE) --no-print-directory db-init

## db-init: create each service's user + database (safe to re-run; see db/init.sql)
db-init:
	@docker exec -i $(DB_CONTAINER) psql -q -v ON_ERROR_STOP=1 -U $(DB_USER) -d postgres < db/init.sql
	@echo "✓ Databases ready: auth_db (user auth), todo_db (user todo_svc), agent_db (user agent) — each with a _test twin"

## db-stop: stop Postgres (data stays in the volume)
db-stop:
	docker stop $(DB_CONTAINER)

## db-reset: delete the Postgres container AND its data volume
db-reset:
	-docker rm -f $(DB_CONTAINER)
	-docker volume rm $(DB_VOLUME)

## psql: open a psql shell as the server's admin user (try \l to list all databases, \c auth_db to switch)
psql:
	docker exec -it $(DB_CONTAINER) psql -U $(DB_USER) -d $(DB_NAME)

## psql-todo: open a psql shell in the todo service's database, as its user
psql-todo:
	docker exec -it $(DB_CONTAINER) psql -U todo_svc -d todo_db

## psql-auth: open a psql shell in the auth service's database, as the auth user
psql-auth:
	docker exec -it $(DB_CONTAINER) psql -U auth -d auth_db

## psql-agent: open a psql shell in the agent's database, as the agent user
psql-agent:
	docker exec -it $(DB_CONTAINER) psql -U agent -d agent_db

## up: build and start the whole system in containers (compose.yaml)
#  1. Stop the `make db` Postgres if it runs: compose starts its own
#     Postgres on the same port with the same data volume, and two
#     servers must never share one data folder.
#  2. Make sure the data volume exists (does nothing if it does).
#  3. --build rebuilds the images whose code changed; -d = in the
#     background; --wait = come back only when every container is
#     running and healthy (or show which one failed).
up:
	@docker stop $(DB_CONTAINER) >/dev/null 2>&1 && echo "→ Stopped the 'make db' Postgres ($(DB_CONTAINER)); compose runs its own on the same data" || true
	@docker volume create $(DB_VOLUME) >/dev/null
	docker compose up -d --build --wait
	@echo "✓ Everything is up: http://localhost:3000   (make ps · make logs · make down)"

## down: stop and remove the compose containers (the data volume is kept)
down:
	docker compose down
	@echo "✓ Stopped. To run natively again: make db, then make dev in each service"

## ps: list the compose containers and their health
ps:
	docker compose ps

## logs: follow the compose logs — all services, or one: make logs SERVICE=auth
#  (not $(SERVICE): that defaults to "todo" for `make svc`)
logs:
	docker compose logs -f $(if $(filter command line,$(origin SERVICE)),$(SERVICE))

# ── Local Kubernetes (minikube) ──────────────────────────────
# minikube runs a one-node Kubernetes cluster on your Mac. We use our
# own PROFILE (= our own cluster) called "todo", so a cluster you
# already have (the default profile "minikube") is never touched.
#
# kubectl talks to whichever cluster the "current context" points
# at. Every command here names the context explicitly, so it can
# never hit another cluster by accident (later there will be AKS too).
#
# Order the first time:  make k8s-up → make k8s-images → make k8s-apply
K8S_PROFILE := todo
K8S_DIR     := deploy/k8s
KUBECTL     := kubectl --context $(K8S_PROFILE)
# Our four services. Each one has deploy/k8s/<name>.yaml and an image todo-<name>:local.
K8S_SERVICES := auth todo agent web

.PHONY: k8s-up k8s-images k8s-apply k8s-status k8s-forward k8s-psql k8s-down k8s-delete

## k8s-up: start the local Kubernetes cluster (creates it the first time; takes a few minutes then)
k8s-up:
	minikube start -p $(K8S_PROFILE)
	@echo "✓ Cluster '$(K8S_PROFILE)' is running. Next: make k8s-images, then make k8s-apply"

## k8s-images: build the service images and copy them into the cluster (again after code changes)
#  The cluster runs in its own virtual machine: it can't see the images
#  on your Mac, and they are on no registry yet (ACR comes in step 5).
#  So: `docker build` on the Mac (tag "local", see imagePullPolicy:
#  Never in auth.yaml), then `minikube image load` copies the image in.
#  If the Deployments already exist, `rollout restart` replaces their
#  pods one by one, so they start the new image.
#  Build folders (the same as compose.yaml): the Go services from the
#  repo root (they need libs/go), the agent and web from their own folder.
#  Only one service: make k8s-images K8S_SERVICES=agent
k8s-images:
	@for svc in $(K8S_SERVICES); do \
		case $$svc in \
			auth|todo) build="-f services/$$svc/Dockerfile ." ;; \
			agent)     build="services/agent" ;; \
			web)       build="web" ;; \
		esac; \
		echo "→ $$svc: build"; \
		docker build -q -t todo-$$svc:local $$build >/dev/null || exit 1; \
		echo "→ $$svc: copy into the cluster"; \
		minikube -p $(K8S_PROFILE) image load --overwrite=true todo-$$svc:local || exit 1; \
		if $(KUBECTL) -n todo get deployment $$svc >/dev/null 2>&1; then \
			$(KUBECTL) -n todo rollout restart deployment/$$svc; \
		fi; \
	done
	@echo "✓ Images are in the cluster. Next (first time): make k8s-apply"

## k8s-apply: create/update everything in the cluster, then wait until every pod is ready
#  `apply` = "make the cluster look like these files": creates what
#  is missing, changes what differs, leaves the rest alone. Safe to repeat.
#  0. Stop early if the images aren't in the cluster yet.
#  1. The namespace first — everything else goes into it.
#  2. Three objects made from files instead of YAML in deploy/k8s/.
#     `kubectl create … --dry-run=client -o yaml` only PRINTS the
#     object as YAML; `apply -f -` reads that YAML and applies it (so
#     re-running updates it instead of failing with "already exists").
#     - ConfigMap postgres-init  ← db/init.sql
#     - Secret jwt               ← the JWT_SECRET line of services/auth/.env.
#       That line is copied into a short-lived file, .k8s-jwt.env
#       (git-ignored), which `trap … EXIT` deletes as soon as the
#       command ends, even when it fails. So the secret never appears on
#       a command line or in git. (Not a pipe via /dev/stdin: that path
#       only exists on Mac/Linux, and kubectl on Windows can't open it.)
#     - Secret openrouter        ← the OPENROUTER_API_KEY line of services/agent/.env,
#       the same way, through .k8s-openrouter.env.
#  3. Every YAML file in deploy/k8s/.
#  4. Wait for Postgres, then for each service.
k8s-apply:
	@for svc in $(K8S_SERVICES); do \
		minikube -p $(K8S_PROFILE) image ls | grep -q "todo-$$svc:local" || \
		{ echo "✗ The image todo-$$svc:local is not in the cluster. Run: make k8s-images"; exit 1; }; \
	done
	@grep -q '^JWT_SECRET=' services/auth/.env || { echo "✗ services/auth/.env has no JWT_SECRET (see services/auth/README.md)"; exit 1; }
	@grep -q '^OPENROUTER_API_KEY=..' services/agent/.env && ! grep -q '^OPENROUTER_API_KEY=change-me' services/agent/.env || \
		{ echo "✗ services/agent/.env has no OPENROUTER_API_KEY (see services/agent/README.md)"; exit 1; }
	@$(KUBECTL) apply -f $(K8S_DIR)/namespace.yaml
	@$(KUBECTL) -n todo create configmap postgres-init --from-file=init.sql=db/init.sql --dry-run=client -o yaml | $(KUBECTL) apply -f -
	@trap 'rm -f .k8s-jwt.env' EXIT; \
	grep '^JWT_SECRET=' services/auth/.env > .k8s-jwt.env && \
	$(KUBECTL) -n todo create secret generic jwt --from-env-file=.k8s-jwt.env --dry-run=client -o yaml | $(KUBECTL) apply -f -
	@trap 'rm -f .k8s-openrouter.env' EXIT; \
	grep '^OPENROUTER_API_KEY=' services/agent/.env > .k8s-openrouter.env && \
	$(KUBECTL) -n todo create secret generic openrouter --from-env-file=.k8s-openrouter.env --dry-run=client -o yaml | $(KUBECTL) apply -f -
	@$(KUBECTL) apply -f $(K8S_DIR)/
	@$(KUBECTL) -n todo rollout status statefulset/postgres --timeout=300s
	@for svc in $(K8S_SERVICES); do $(KUBECTL) -n todo rollout status deployment/$$svc --timeout=180s || exit 1; done
	@echo "✓ Everything is ready. Try it: make k8s-forward"

## k8s-status: pods, services and disks in the todo namespace
k8s-status:
	@$(KUBECTL) -n todo get deployments,pods,services,persistentvolumeclaims

## k8s-forward: reach the cluster from your Mac: web on localhost:13000, auth/todo/agent on :18081/:18082/:18083 (Ctrl+C stops)
#  The Services only exist INSIDE the cluster. `port-forward` opens a
#  tunnel from a port on your Mac to a Service. A "1" in front of the
#  usual port (13000, 18081, …), so it can run next to the native
#  services. The browser only needs web; the other three are for curl.
k8s-forward:
	@echo "→ open http://localhost:13000   (auth :18081 · todo :18082 · agent :18083 · Ctrl+C to stop)"
	@$(KUBECTL) -n todo port-forward service/auth 18081:8081 >/dev/null & \
	$(KUBECTL) -n todo port-forward service/todo 18082:8082 >/dev/null & \
	$(KUBECTL) -n todo port-forward service/agent 18083:8083 >/dev/null & \
	$(KUBECTL) -n todo port-forward service/web 13000:3000; \
	kill %1 %2 %3 2>/dev/null

## k8s-psql: psql shell in the cluster's Postgres, as the admin user (try \l)
k8s-psql:
	$(KUBECTL) -n todo exec -it postgres-0 -- psql -U todo -d todo

## k8s-down: stop the cluster (pods and data are kept; make k8s-up brings them back)
k8s-down:
	minikube stop -p $(K8S_PROFILE)

## k8s-delete: delete the cluster AND everything in it, including the database's data
k8s-delete:
	minikube delete -p $(K8S_PROFILE)

## svc: run a Makefile target in one service (SERVICE=todo CMD=test)
svc:
	$(MAKE) -C services/$(SERVICE) $(CMD)

## help: show this help message
help:
	@grep -E '^## ' Makefile | sed 's/## //'
