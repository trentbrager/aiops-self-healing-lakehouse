ENV_DIR := infra/environments/demo

.PHONY: help install fmt lint test validate plan apply dbt-env

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-10s %s\n", $$1, $$2}'

install: ## Create .venv from uv.lock and install git hooks
	uv sync --locked
	uv run pre-commit install

fmt: ## Format Terraform, Python, and SQL
	terraform fmt -recursive infra
	uv run ruff format src tests
	uv run ruff check --fix src tests
	uv run sqlfluff fix dbt/models --config dbt/.sqlfluff -f

lint: ## Lint without changing files (same checks as the Validate stage)
	terraform fmt -check -recursive infra
	uv run ruff check src tests
	uv run ruff format --check src tests
	uv run sqlfluff lint dbt/models --config dbt/.sqlfluff

test: ## Unit tests for the Lambdas
	uv run pytest -q

validate: ## terraform validate every root and module
	@for dir in infra/bootstrap $(ENV_DIR) infra/modules/*; do \
		echo "-- $$dir"; \
		terraform -chdir=$$dir init -backend=false -input=false > /dev/null && terraform -chdir=$$dir validate || exit 1; \
	done

plan: ## Plan the demo environment
	terraform -chdir=$(ENV_DIR) plan -out=tfplan

apply: ## Apply the saved plan
	terraform -chdir=$(ENV_DIR) apply tfplan

dbt-env: ## Print export lines for running dbt locally
	@terraform -chdir=$(ENV_DIR) output -json dbt_local_env | python3 -c 'import json,sys; [print(f"export {k}={v}") for k,v in json.load(sys.stdin).items()]'
