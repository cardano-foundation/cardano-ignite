.PHONY: all block blockperf build canary check clean dbsync down ebperf example_zone help mempool node_graph pools prerequisites prometheus_target query roll TESTNET up up-all validate yaci
.SILENT: all block blockperf build canary check dbsync down ebperf mempool pools prerequisites query roll up up-all validate yaci

# Required for builds on OSX ARM
export DOCKER_DEFAULT_PLATFORM?=linux/amd64

export DOCKER_BUILDKIT=1
export COMPOSE_DOCKER_CLI_BUILD=1
# no per-build provenance attestation
export BUILDX_NO_DEFAULT_ATTESTATIONS=1

PROFILING ?= 0
DEBUG_INFO ?= 0

# Determine and set the parent network interface
HOST_INTERFACE_SETUP = \
    if [ -z "$${HOST_INTERFACE+x}" ]; then \
        HOST_INTERFACE=$$(ip -br link show | awk '$$1 ~ /^dummy[0-9]*$$/ {print $$1; exit}') ; \
        [ -n "$$HOST_INTERFACE" ] || HOST_INTERFACE=$$(ip -br link show | awk '$$1 !~ /^lo$$|^vir|^wl/ && $$1 !~ /@/ {print $$1; exit}'); \
        [ -n "$$HOST_INTERFACE" ] || { \
            echo "Error: No suitable network interface found (loopback, wireless and virtual interfaces are skipped)."; \
            echo "Please create a dummy interface:"; \
            echo "  sudo ip link add dummy0 type dummy"; \
            echo "  sudo ip link set dummy0 up"; \
            echo "or select an interface explicitly: make <target> testnet=<testnet> HOST_INTERFACE=<interface>"; \
            exit 1; }; \
    fi && \
    export HOST_INTERFACE && \
    echo "Using HOST_INTERFACE=\"$$HOST_INTERFACE\""

# Verify that the testnet has been built. Every image that 'make build'
# produces (the build profile services with a build section) must exist;
# checking a single image is not enough since an interrupted build leaves
# the early images behind.
BUILD_CHECK = \
    missing=$$(cd testnets/${testnet} && \
        testnet=${testnet} docker compose --profile build config 2>/dev/null | \
        yq -r '.services[] | select(.build != null) | .image' | sort -u | \
        while read -r img; do docker image inspect "$$img" >/dev/null 2>&1 || echo "$$img"; done); \
    if [ -n "$$missing" ]; then \
        echo "Error: The testnet '${testnet}' has not been built. Missing images:"; \
        echo "$$missing" | sed 's/^/  /'; \
        echo "Please run 'make build testnet=${testnet}' first."; \
        exit 1; \
    fi

help:
	@echo
	@echo "Targets:"
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[34m%-30s\033[0m %s\n", $$1, $$2}'
	@echo
	@echo "Arguments:"
	@printf "  \033[34m%-30s\033[0m %s\n" testnet "Testnet directory name (Example: simple_network_binary)"
	@printf "  \033[34m%-30s\033[0m %s\n" GRAFANA_HOST/GRAFANA_PORT "Grafana bind address and port (Example: GRAFANA_PORT=3001)"
	@printf "  \033[34m%-30s\033[0m %s\n" HOST_INTERFACE "Parent network interface for the testnet networks (Example: HOST_INTERFACE=dummy0)"
	@printf "  \033[34m%-30s\033[0m %s\n" LOKI_HOST/LOKI_PORT "Loki bind address and port (Example: LOKI_PORT=3101)"
	@printf "  \033[34m%-30s\033[0m %s\n" MEMPOOL_REFRESH "Repaint 'make mempool' every N seconds (Example: MEMPOOL_REFRESH=2)"
	@printf "  \033[34m%-30s\033[0m %s\n" MEMPOOL_WINDOW "Seconds of snapshots 'make mempool' considers; default twice the snapshot interval (Example: MEMPOOL_WINDOW=300)"
	@printf "  \033[34m%-30s\033[0m %s\n" NODES "Nodes 'make roll' recreates, in order; default every running node (Example: NODES=\"p1r1 p1r2\")"
	@printf "  \033[34m%-30s\033[0m %s\n" NO_INTERPOOL_LOCALROOTS "Do not add other pools to localRoots, rely on P2P discovery (Example: NO_INTERPOOL_LOCALROOTS=true)"
	@printf "  \033[34m%-30s\033[0m %s\n" PRE_EPOCHS "Number of epochs of blocks to synthesize before the nodes start (Example: PRE_EPOCHS=4)"
	@printf "  \033[34m%-30s\033[0m %s\n" PROFILING "Set to enable GHC profiling when building cardano-node (Example: PROFILING=1)"
	@printf "  \033[34m%-30s\033[0m %s\n" DEBUG_INFO "Set to build cardano-node with DWARF debug info for perf (Example: DEBUG_INFO=1)"
	@printf "  \033[34m%-30s\033[0m %s\n" PSQL_HOST/PSQL_PORT "PostgreSQL bind address and port (Example: PSQL_PORT=5433)"
	@printf "  \033[34m%-30s\033[0m %s\n" ROLL_PAUSE/ROLL_TIMEOUT "Seconds 'make roll' waits between nodes (30) and for a node to adopt a new block (300) (Example: ROLL_PAUSE=10)"
	@printf "  \033[34m%-30s\033[0m %s\n" SHUTDOWN_ON_BLOCK "Shut down cardano-node after syncing to a block (Example: SHUTDOWN_ON_BLOCK=123456)"
	@printf "  \033[34m%-30s\033[0m %s\n" SHUTDOWN_ON_SLOT "Shut down cardano-node after syncing to a slot (Example: SHUTDOWN_ON_SLOT=5000)"
	@echo
	@echo "Examples:"
	@printf "  \033[34mBuild and Start\033[0m\n"
	@echo "    make build testnet=simple_network_binary"
	@echo "    make up testnet=simple_network_binary"
	@echo
	@printf "  \033[34mQuery and Verify\033[0m\n"
	@echo "    make block"
	@echo "    make blockperf"
	@echo "    make canary"
	@echo "    make check"
	@echo "    make dbsync"
	@echo "    make ebperf"
	@echo "    make mempool"
	@echo "    make pools"
	@echo "    make query testnet=simple_network_binary"
	@echo "    make status"
	@echo "    make validate"
	@echo
	@printf "  \033[34mStop and Destroy\033[0m\n"
	@echo "    make down testnet=simple_network_binary"
	@echo

prerequisites:
	@command -v yq >/dev/null 2>&1 || { \
		echo "Error: yq is not installed."; \
		echo "Please install the mikefarah yq binary from https://github.com/mikefarah/yq/releases/"; \
		exit 1; \
	}
	@yq --version 2>&1 | grep -q "mikefarah" || { \
		echo "Error: The installed yq is not the mikefarah variant."; \
		echo "Please uninstall the current yq and fetch the right yq binary from https://github.com/mikefarah/yq/releases/"; \
		exit 1; \
	}
	docker plugin ls | grep 'loki' >/dev/null 2>&1 || docker plugin install grafana/loki-docker-driver --alias loki --grant-all-permissions

node_graph: TESTNET testnets/${testnet}/graph_nodes.sql

testnets/%/graph_nodes.sql: scripts/graph_node.sh testnets/%/docker-compose.yaml
	./scripts/graph_node.sh testnets/$*/docker-compose.yaml >$@

example_zone: TESTNET testnets/${testnet}/coredns/example.zone

testnets/%/coredns/example.zone: scripts/ns_zone.sh testnets/%/docker-compose.yaml
	mkdir -p testnets/${testnet}/coredns
	./scripts/ns_zone.sh testnets/$*/docker-compose.yaml testnets/$*/coredns

prometheus_target: TESTNET testnets/${testnet}/prometheus/prometheus.yml

testnets/%/prometheus/prometheus.yml: scripts/prometheus_targets.sh testnets/%/docker-compose.yaml
	mkdir -p testnets/${testnet}/prometheus/
	./scripts/prometheus_targets.sh testnets/$*/docker-compose.yaml >$@

testnets/%/prometheus/rules.yml: scripts/prometheus_rules.sh testnets/%/testnet.yaml
	mkdir -p testnets/${testnet}/prometheus/
	./scripts/prometheus_rules.sh testnets/$*/testnet.yaml >$@

# An existing .env.tmp is kept while the testnet has running containers or
# data volumes, so repeated 'make up' stays idempotent and a stopped testnet
# resumes with its original SYSTEM_START. Without either, the file is a stale
# leftover (e.g. from a 'make up' that failed the build check, or an
# interrupted 'make down') and is regenerated with a fresh SYSTEM_START.
testnets/%/.env.tmp: TESTNET
	@if [ -f $@ ]; then \
		if [ -n "$$(cd testnets/$* && docker compose ps -q 2>/dev/null)" ] || \
		   [ -n "$$(docker volume ls -q --filter label=com.docker.compose.project=$* | head -1)" ]; then \
			exit 0; \
		fi; \
		echo "Regenerating stale .env.tmp for '$*' (no running containers or data volumes)"; \
	fi; \
	export SYSTEM_START=$$(date -u +'%Y-%m-%dT%H:%M:%SZ') \
	&& echo "SYSTEM_START=$${SYSTEM_START}" > testnets/$*/.env.tmp \
	&& echo "TESTNET_BUILDER_IMAGE=$*-testnet_builder" >> testnets/$*/.env.tmp \
	&& echo "HASKELL_BUILDER_IMAGE=$*-haskell_builder" >> testnets/$*/.env.tmp \
	&& if [ "$${NO_INTERPOOL_LOCALROOTS+set}" = "set" ]; then \
		echo "NO_INTERPOOL_LOCALROOTS=$${NO_INTERPOOL_LOCALROOTS}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${PROFILING+set}" = "set" ]; then \
		echo "PROFILING=$${PROFILING}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${DEBUG_INFO+set}" = "set" ]; then \
		echo "DEBUG_INFO=$${DEBUG_INFO}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${SHUTDOWN_ON_BLOCK+set}" = "set" ]; then \
		echo "SHUTDOWN_ON_BLOCK=$${SHUTDOWN_ON_BLOCK}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${SHUTDOWN_ON_SLOT+set}" = "set" ]; then \
		echo "SHUTDOWN_ON_SLOT=$${SHUTDOWN_ON_SLOT}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${TX_SUBMISSION_LOGIC_VERSION+set}" = "set" ]; then \
		echo "TX_SUBMISSION_LOGIC_VERSION=$${TX_SUBMISSION_LOGIC_VERSION}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${TX_GEN_MODE+set}" = "set" ]; then \
		echo "TX_GEN_MODE=$${TX_GEN_MODE}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${FIREHOSE_PAD_BYTES+set}" = "set" ]; then \
		echo "FIREHOSE_PAD_BYTES=$${FIREHOSE_PAD_BYTES}" >> testnets/$*/.env.tmp; \
	fi \
	&& if [ "$${MEMPOOL_MONITOR_INTERVAL+set}" = "set" ]; then \
		echo "MEMPOOL_MONITOR_INTERVAL=$${MEMPOOL_MONITOR_INTERVAL}" >> testnets/$*/.env.tmp; \
	fi

build: TESTNET prerequisites testnets/${testnet}/graph_nodes.sql testnets/${testnet}/coredns/example.zone testnets/${testnet}/prometheus/prometheus.yml testnets/${testnet}/prometheus/rules.yml ## Build testnet
	ln -snf testnets/${testnet}/testnet.yaml .testnet.yaml && \
	$(HOST_INTERFACE_SETUP) && \
	tb_args=$$(yq -r '.["x-testnet_builder"].args // {} | to_entries | map("--build-arg " + .key + "=" + .value) | join(" ")' testnets/${testnet}/docker-compose.yaml) && \
	if [ -n "$$tb_args" ]; then echo "Using testnet_builder args: $$tb_args"; fi && \
	docker build -t cardano-ignite-base -f base/Dockerfile . && \
	if grep -q "HASKELL_BUILDER_IMAGE" testnets/${testnet}/docker-compose.yaml || \
	   [ "$$(yq -r '.services.synth.build.target // "full"' testnets/${testnet}/docker-compose.yaml)" = "full" ]; then \
		echo "Building testnet_builder in the background, haskell_builder in the foreground..."; \
		tb_log=$$(mktemp); \
		docker build -t ${testnet}-testnet_builder $$tb_args --build-arg BASE_IMAGE=cardano-ignite-base -f testnet-generation-tool/Dockerfile . > "$$tb_log" 2>&1 & \
		tb_pid=$$!; \
		docker build -t ${testnet}-haskell_builder --build-arg BASE_IMAGE=cardano-ignite-base -f haskell-builder/Dockerfile . || exit 1; \
		wait $$tb_pid || { cat "$$tb_log"; rm -f "$$tb_log"; exit 1; }; \
		rm -f "$$tb_log"; \
	else \
		echo "Skipping haskell_builder (no service in '${testnet}' uses it)"; \
		docker build -t ${testnet}-testnet_builder $$tb_args --build-arg BASE_IMAGE=cardano-ignite-base -f testnet-generation-tool/Dockerfile .; \
	fi && \
	cd testnets/${testnet} && \
	TESTNET_BUILDER_IMAGE="${testnet}-testnet_builder" HASKELL_BUILDER_IMAGE="${testnet}-haskell_builder" \
	docker compose --profile build build --build-arg GRAPHNODES="testnets/${testnet}/graph_nodes.sql" --build-arg BASE_IMAGE=cardano-ignite-base --build-arg TESTNET_BUILDER_IMAGE="${testnet}-testnet_builder" --build-arg HASKELL_BUILDER_IMAGE="${testnet}-haskell_builder" --build-arg PROFILING=$(PROFILING) --build-arg DEBUG_INFO=$(DEBUG_INFO)

all:
	failed=""; \
	for dir in testnets/*; do \
		if [ -f "$${dir}/docker-compose.yaml" ]; then \
			$(MAKE) build testnet=$$(basename $${dir}) || failed="$$failed $$(basename $${dir})"; \
		fi; \
	done; \
	if [ -n "$$failed" ]; then \
		echo "FAILED:$$failed"; exit 1; \
	fi

up: TESTNET testnets/${testnet}/.env.tmp ## Start testnet without optional containers
	$(BUILD_CHECK) && \
	cd testnets/${testnet} && \
	$(HOST_INTERFACE_SETUP) && \
	echo "HOST_INTERFACE=$$HOST_INTERFACE" >> .env.tmp && \
	echo "testnet=$$testnet" >> .env.tmp && \
	docker compose --env-file .env.tmp --profile core up --detach && \
	echo "Grafana: http://localhost:$${GRAFANA_PORT:-3000} (username: cardano, password: cardano)"

up-all: TESTNET ## Start testnet with optional containers (Blockfrost, TX Generator...)
	@if [ ! -f testnets/${testnet}/.env.tmp ]; then \
		$(MAKE) up testnet=${testnet}; \
	fi
	$(BUILD_CHECK) && \
	cd testnets/${testnet} && \
	docker compose --env-file .env.tmp --profile optional --profile privaterelays up --detach && \
	echo "Grafana: http://localhost:$${GRAFANA_PORT:-3000} (username: cardano, password: cardano)"

down: TESTNET ## Stop testnet
	@cd testnets/${testnet} && \
	if [ ! -f .env.tmp ]; then \
		if [ -n "$$(docker compose ps -q 2>/dev/null)" ]; then \
			echo "Error: Testnet '${testnet}' has running containers but .env.tmp is missing."; \
			echo "Stop it with 'docker compose --profile core --profile optional --profile privaterelays down --volumes --remove-orphans' in testnets/${testnet}/."; \
			exit 1; \
		fi; \
		echo "Testnet '${testnet}' is not running (no .env.tmp found)."; \
		exit 0; \
	fi && \
	$(HOST_INTERFACE_SETUP) && \
	docker compose --env-file .env.tmp --profile core --profile optional --profile privaterelays down --volumes --remove-orphans --timeout 5 && \
	for vlan in $$(yq '.networks[].driver_opts.parent | select(. != null)' docker-compose.yaml | grep -oE '[0-9]+$$'); do \
		ip link show "$${HOST_INTERFACE}.$${vlan}" >/dev/null 2>&1 && ip link delete "$${HOST_INTERFACE}.$${vlan}" || true ; \
	done && \
	rm -f .env.tmp

# Without testnet=, roll the one testnet that is up (.env.tmp and running containers).
roll: ## Recreate the running testnet's nodes one at a time to pick up a rebuilt image or changed settings
	if [ -z "${testnet}" ]; then \
		running=""; \
		for f in testnets/*/.env.tmp; do \
			[ -f "$$f" ] || continue; \
			t=$$(basename $$(dirname $$f)); \
			if [ -n "$$(cd testnets/$$t && docker compose --env-file .env.tmp ps -q 2>/dev/null)" ]; then running="$$running $$t"; fi; \
		done; \
		set -- $$running; \
		if [ $$# -ne 1 ]; then \
			echo "* Please define the testnet argument (running testnets:$${running:- none})"; \
			exit 1; \
		fi; \
		$(MAKE) --no-print-directory roll testnet=$$1; \
	else \
		$(BUILD_CHECK) && \
		ROLL_PAUSE="$(ROLL_PAUSE)" ROLL_TIMEOUT="$(ROLL_TIMEOUT)" ./scripts/roll.sh ${testnet} $(NODES); \
	fi

status: ## Show which testnets are up and their container status
	@found=""; \
	for f in testnets/*/.env.tmp; do \
		[ -f "$$f" ] || continue; \
		found=1; \
		t=$$(basename $$(dirname $$f)); \
		( cd testnets/$$t && \
		  if [ -n "$$(docker compose --env-file .env.tmp ps --all --quiet 2>/dev/null)" ]; then \
			echo "Testnet '$$t':"; \
			docker compose --env-file .env.tmp ps --all; \
			echo; \
			echo "Grafana: http://localhost:$${GRAFANA_PORT:-3000} (username: cardano, password: cardano)"; \
		  else \
			echo "Testnet '$$t' has a stale .env.tmp but no containers (clean up with 'make down testnet=$$t')."; \
		  fi ); \
		echo; \
	done; \
	if [ -z "$$found" ]; then \
		projects=$$(docker ps --format '{{.Label "com.docker.compose.project"}}' | sort -u | grep -v '^$$' || true); \
		if [ -n "$$projects" ]; then \
			echo "No .env.tmp found, but these compose projects have running containers:"; \
			echo "$$projects" | sed 's/^/  /'; \
		else \
			echo "No testnet is running."; \
		fi; \
	fi

query: TESTNET ## Query tip of all pools
	pools="$$(awk '/container_name: /{ print $$2 }' testnets/${testnet}/docker-compose.yaml | grep -E '^p[0-9][a-zA-Z0-9]*$$')" ; \
	for i in $${pools} ; do docker exec -ti $${i} timeout 0.05 cardano-cli ping --network-magic 42 --mode tip --quiet -c1 127.0.0.1:3001; done ; true ; \
	echo '# client' ; \
	docker exec -ti c1 timeout 0.05 cardano-cli ping --network-magic 42 --mode tip --quiet -c1 127.0.0.1:3001 ; true

validate: ## Check for consensus among all pools
	docker exec sidecar /opt/scripts/eventually_converged.sh

check: ## Check the syntax of all Dockerfiles, JSON, YAML and shell files and validate testnet compose configs
	failed=""; \
	for f in $$(git ls-files '*Dockerfile*'); do \
		docker build --check --build-arg BASE_IMAGE=scratch -f "$$f" . >/dev/null 2>&1 || { \
			echo "FAIL (dockerfile): $$f"; \
			docker build --check --build-arg BASE_IMAGE=scratch -f "$$f" . 2>&1 | tail -20; \
			failed=1; \
		}; \
	done; \
	for f in $$(git ls-files '*.yml' '*.yaml'); do \
		yq eval 'true' "$$f" >/dev/null 2>&1 || { echo "FAIL (yaml): $$f"; failed=1; }; \
	done; \
	for f in $$(git ls-files '*.json'); do \
		yq -p json eval 'true' "$$f" >/dev/null 2>&1 || { echo "FAIL (json): $$f"; failed=1; }; \
	done; \
	# Render each testnet compose config with all of its profiles enabled \
	# and dummy values for the env vars normally set by make build/up. \
	# Catches errors plain YAML parsing cannot see: dangling depends_on \
	# references, bad anchors, unknown keys and broken interpolation. \
	# Needs a compose new enough to know every property the testnets use \
	# (interface_name arrived in v2.36.0); skip on older installations. \
	compose_ver=$$(docker compose version --short 2>/dev/null); compose_ver=$${compose_ver#v}; \
	if [ -n "$$compose_ver" ] && [ "$$(printf '%s\n' 2.36.0 "$$compose_ver" | sort -V | head -1)" = "2.36.0" ]; then \
		for f in $$(git ls-files 'testnets/*/docker-compose.yaml'); do \
			t=$$(basename $$(dirname $$f)); \
			p=$$(yq -r '[.services[].profiles // [] | .[]] | unique | join(",")' "$$f" 2>/dev/null); \
			testnet=$$t HOST_INTERFACE=lo \
				TESTNET_BUILDER_IMAGE=$$t-testnet_builder HASKELL_BUILDER_IMAGE=$$t-haskell_builder \
				COMPOSE_PROFILES="$$p" docker compose -f "$$f" config -q >/dev/null 2>&1 || { \
				echo "FAIL (compose): $$f"; \
				testnet=$$t HOST_INTERFACE=lo \
					TESTNET_BUILDER_IMAGE=$$t-testnet_builder HASKELL_BUILDER_IMAGE=$$t-haskell_builder \
					COMPOSE_PROFILES="$$p" docker compose -f "$$f" config -q 2>&1 | tail -10; \
				failed=1; \
			}; \
		done; \
	else \
		echo "NOTE: docker compose '$$compose_ver' is missing or older than 2.36.0, skipping compose validation"; \
	fi; \
	for f in $$(git ls-files '*.sh'); do \
		bash -n "$$f" 2>/dev/null || { \
			echo "FAIL (shell): $$f"; \
			bash -n "$$f"; \
			failed=1; \
		}; \
	done; \
	if command -v shellcheck >/dev/null 2>&1; then \
		for f in $$(git ls-files '*.sh'); do \
			shellcheck -S error "$$f" || failed=1; \
		done; \
	else \
		echo "NOTE: shellcheck is not installed, skipping shell analysis"; \
	fi; \
	if command -v hadolint >/dev/null 2>&1; then \
		for f in $$(git ls-files '*Dockerfile*'); do \
			hadolint --failure-threshold error "$$f" >/dev/null 2>&1 || { \
				echo "FAIL (hadolint): $$f"; \
				hadolint --failure-threshold error "$$f" | grep -w error; \
				failed=1; \
			}; \
		done; \
	else \
		echo "NOTE: hadolint is not installed, skipping Dockerfile analysis"; \
	fi; \
	scripts/check_testnets.sh || failed=1; \
	if [ -n "$$failed" ]; then \
		echo "Syntax check failed."; \
		exit 1; \
	fi; \
	echo "OK: $$(git ls-files '*Dockerfile*' | wc -l) Dockerfiles, $$(git ls-files '*.yml' '*.yaml' | wc -l) YAML, $$(git ls-files '*.json' | wc -l) JSON, $$(git ls-files '*.sh' | wc -l) shell files and $$(git ls-files 'testnets/*/docker-compose.yaml' | wc -l) compose configs"

dbsync: ## Run SQL query in cardano-db-sync
	docker exec -ti dbsync /usr/bin/psql --host db.example --dbname dbsync --user dbsync --command="SELECT time,block_no,slot_no FROM block WHERE block_no=(SELECT MAX(block_no) FROM block);"

yaci: ## Run SQL query in yaci-store
	docker exec -ti sidecar /usr/bin/psql --host db.example --dbname yaci --user yaci --command="SELECT to_timestamp(block_time),number,slot FROM block WHERE number=(SELECT MAX(number) FROM block);"

canary: ## Show canary transaction statistics (delays in slots)
	echo "Canary TX inclusion delay: slots from the slot a canary transaction was"
	echo "submitted in until it was included in a block. Lost canaries were never"
	echo "included in any block."
	echo
	docker exec -ti dbsync /usr/bin/psql --host db.example --dbname dbsync --user dbsync --command="SELECT COUNT(*) + COALESCE((SELECT get_canary_loss()),0) AS sent, COALESCE((SELECT get_canary_loss()),0) AS lost, ROUND(AVG(delay)::numeric,1) AS mean, MIN(delay) AS min, ROUND((PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY delay))::numeric,1) AS p25, ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY delay))::numeric,1) AS p50, ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY delay))::numeric,1) AS p90, ROUND((PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY delay))::numeric,1) AS p99, MAX(delay) AS max FROM get_canary_delay();"

blockperf: ## Show block adoption statistics, overall and per region (delays in seconds)
	echo "Block adoption delay: time in seconds from the start of the slot a block"
	echo "was forged in until a node adopted the block. One sample per node and block."
	echo
	docker exec -ti sidecar /usr/bin/psql --host db.example --dbname sidecar --user sidecar --command="SELECT COUNT(DISTINCT hash) AS blocks, COUNT(*) AS adoptions, ROUND(AVG(delay)::numeric,3) AS mean, ROUND(MIN(delay)::numeric,3) AS min, ROUND((PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p25, ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p50, ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p90, ROUND((PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p99, ROUND(MAX(delay)::numeric,3) AS max FROM block_adoption;" --command="SELECT region, COUNT(DISTINCT hash) AS blocks, COUNT(*) AS adoptions, ROUND(AVG(delay)::numeric,3) AS mean, ROUND(MIN(delay)::numeric,3) AS min, ROUND((PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p25, ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p50, ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p90, ROUND((PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p99, ROUND(MAX(delay)::numeric,3) AS max FROM block_adoption GROUP BY region ORDER BY region;"

ebperf: ## Show endorser block statistics, overall and per region (Leios testnets)
	echo "EB adoption delay: time in seconds from the start of the slot an endorser"
	echo "block was forged in until a node adopted it, overall and per region."
	echo "EB certification latency: slots from an EB's forge slot until a node saw"
	echo "it certified (last table)."
	echo
	docker exec -ti sidecar /usr/bin/psql --host db.example --dbname sidecar --user sidecar --command="SELECT COUNT(DISTINCT eb_hash) AS ebs, COUNT(*) AS adoptions, ROUND(AVG(delay)::numeric,3) AS mean, ROUND(MIN(delay)::numeric,3) AS min, ROUND((PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p25, ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p50, ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p90, ROUND((PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p99, ROUND(MAX(delay)::numeric,3) AS max FROM eb_adoption;" --command="SELECT region, COUNT(DISTINCT eb_hash) AS ebs, COUNT(*) AS adoptions, ROUND(AVG(delay)::numeric,3) AS mean, ROUND(MIN(delay)::numeric,3) AS min, ROUND((PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p25, ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p50, ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p90, ROUND((PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY delay))::numeric,3) AS p99, ROUND(MAX(delay)::numeric,3) AS max FROM eb_adoption GROUP BY region ORDER BY region;" --command="SELECT COUNT(DISTINCT eb_hash) AS ebs, COUNT(*) AS certifications, ROUND(AVG(latency_slots)::numeric,1) AS mean, MIN(latency_slots) AS min, ROUND((PERCENTILE_CONT(0.25) WITHIN GROUP (ORDER BY latency_slots))::numeric,1) AS p25, ROUND((PERCENTILE_CONT(0.50) WITHIN GROUP (ORDER BY latency_slots))::numeric,1) AS p50, ROUND((PERCENTILE_CONT(0.90) WITHIN GROUP (ORDER BY latency_slots))::numeric,1) AS p90, ROUND((PERCENTILE_CONT(0.99) WITHIN GROUP (ORDER BY latency_slots))::numeric,1) AS p99, MAX(latency_slots) AS max FROM eb_certification;"


mempool: ## Show mempool colour composition per node (global_network_leios)
	./scripts/mempool.sh

block: ## Run Blockfrost query on '/blocks/latest'
	docker exec -ti blockfrost curl http://127.0.0.1:3000/blocks/latest | jq

pools: ## Run Blockfrost query on '/pools/extended'
	docker exec -ti blockfrost curl --silent http://127.0.0.1:3000/pools/extended | jq

TESTNET: ;
	@if [ -z "${testnet}" ]; then echo "* Please define the testnet argument:"; echo "testnet=simple_network_binary"; echo; exit 1; else export testnet=${testnet}; fi

clean:
	rm -f .testnet.yaml
	rm -f testnets/*/graph_nodes.sql
	rm -rf testnets/*/.env.tmp
	rm -rf testnets/*/coredns
	rm -rf testnets/*/prometheus
