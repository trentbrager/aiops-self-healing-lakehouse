# dbt runner for Fargate: dbt-core 1.12 + dbt-athena 1.11 + Elementary.
# Build from the repository root:
#   docker build -f docker/dbt-runner/Dockerfile -t dbt-runner .
FROM public.ecr.aws/docker/library/python:3.12-slim-bookworm

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    DBT_PROJECT_DIR=/opt/dbt \
    DBT_PROFILES_DIR=/opt/dbt \
    DBT_SEND_ANONYMOUS_USAGE_STATS=false

# git is needed by dbt deps for git-sourced packages; ca-certificates for TLS.
RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

COPY docker/dbt-runner/requirements.txt /tmp/requirements.txt
RUN pip install -r /tmp/requirements.txt

# The Elementary CLI (edr) runs its own internal dbt project from inside
# site-packages and installs that project's packages on first use. Hand the
# directory to the dbt user so edr can write there at runtime.
RUN useradd --create-home --uid 10001 dbt \
    && EDR_PROJECT="$(python -c 'import elementary, os; print(os.path.join(os.path.dirname(elementary.__file__), "monitor", "dbt_project"))')" \
    && chown -R dbt:dbt "${EDR_PROJECT}"

# The dbt user must own the project directory itself: dbt writes
# dbt_packages/, logs/, and target/ there. COPY --chown only changes the
# copied files, so create and chown the directory first.
RUN mkdir -p /opt/dbt \
    && chown dbt:dbt /opt/dbt
WORKDIR /opt/dbt

COPY --chown=dbt:dbt dbt/ /opt/dbt/
COPY --chown=dbt:dbt docker/dbt-runner/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

USER dbt

# Resolve packages at build time so runs never depend on the dbt Hub,
# for this project and for the edr internal project.
RUN dbt deps \
    && cd "$(python -c 'import elementary, os; print(os.path.join(os.path.dirname(elementary.__file__), "monitor", "dbt_project"))')" \
    && dbt deps

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
