FROM nginx:alpine
COPY nginx.conf /etc/nginx/conf.d/default.conf

# Upgrade Alpine packages (including nginx and libxslt) and configure unprivileged user
RUN apk update && apk upgrade --no-cache && \
    touch /var/run/nginx.pid && \
    chown -R nginx:nginx /var/run/nginx.pid /etc/nginx/conf.d /var/cache/nginx /var/log/nginx

USER nginx
