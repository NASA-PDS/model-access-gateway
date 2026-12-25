# take a stable image from https://github.com/BerriAI/litellm/pkgs/container/litellm-database/versions
FROM ghcr.io/berriai/litellm-database:v1.108.35-lts

ARG IMAGE_TAG=latest
ENV IMAGE_TAG=$IMAGE_TAG

# LITELLM_MASTER_KEY is supplied at runtime (ECS secret or docker run -e); it is not baked into the image.

# Install nginx and the tools the entrypoint uses.
# The base image pins exact package versions in /etc/apk/world (for example glibc-2.44=2.44-r31), and
# "apk upgrade" does not move pinned packages. Dropping the pins lets the upgrade apply security fixes.
RUN sed -i -E 's/=[^ ]+$//' /etc/apk/world \
 && apk update \
 && apk upgrade --no-cache \
 && apk add --no-cache aws-cli jq nginx

# Upgrade pypdf in the base image's virtualenv to a release that fixes CVE-2026-150312 (fixed in 7.2.0).
# The venv has no pip, so use the apk pip with --python, then remove it.
RUN apk add --no-cache py3-pip \
 && pip --python /app/.venv/bin/python install --no-cache-dir "pypdf>=7.2.0" \
 && apk del py3-pip

RUN adduser -D -g 'nginx' nginx

# Copy nginx config template
COPY nginx.conf.template /etc/nginx/nginx.conf.template

COPY create_nginx_conf.sh /app/create_nginx_conf.sh
RUN chmod +x /app/create_nginx_conf.sh

#COPY ./hook.py /etc/litellm/hook.py
#COPY config.yaml /etc/litellm/config.yaml
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh




# Expose proxy port
EXPOSE 4001
EXPOSE 4000

WORKDIR /app

ENV PYTHONPATH="/etc/litellm"

# Start both the original service and nginx
#
LABEL org.opencontainers.image.revision=$IMAGE_TAG

ENTRYPOINT ["./entrypoint.sh"]
