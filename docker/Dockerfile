# take a stable image from https://github.com/BerriAI/litellm/pkgs/container/litellm-database/versions
FROM ghcr.io/berriai/litellm-database:v1.108.33-lts

ARG IMAGE_TAG=latest
ENV IMAGE_TAG=$IMAGE_TAG

# Env varialble for litellm
ENV LITELLM_MASTER_KEY="sk-default"

# Install nginx and the tools the entrypoint uses.
# The base image pins exact package versions in /etc/apk/world (for example glibc-2.44=2.44-r31), and
# "apk upgrade" does not move pinned packages. Dropping the pins lets the upgrade apply security fixes.
RUN sed -i -E 's/=[^ ]+$//' /etc/apk/world \
 && apk update \
 && apk upgrade --no-cache \
 && apk add --no-cache aws-cli jq nginx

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

ENV PYTHONPATH="/etc/litellm:$PYTHONPATH"

# Start both the original service and nginx
#
LABEL org.opencontainers.image.revision=$IMAGE_TAG

ENTRYPOINT ["./entrypoint.sh"]
