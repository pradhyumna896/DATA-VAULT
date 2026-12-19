FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Install PostgreSQL 16 client tools (matches postgres:16-alpine), cron, and tzdata
RUN apt-get update && apt-get install -y --no-install-recommends \
    postgresql-client-16 \
    cron \
    tzdata \
    ca-certificates \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/*

# Create dedicated non-root service account for backup/restore execution
RUN groupadd -g 10001 backupuser \
    && useradd -m -u 10001 -g backupuser -s /bin/bash backupuser \
    && mkdir -p /app /app/config /backups /var/log/backup \
    && chown -R backupuser:backupuser /backups /var/log/backup \
    && chmod 0750 /backups \
    && chmod 0755 /var/log/backup

WORKDIR /app

# Copy scripts and crontab template with restrictive root:backupuser ownership
COPY --chown=root:backupuser backup/*.sh backup/crontab /app/

# Normalize potential CRLF line endings and lock down file permissions
RUN sed -i 's/\r$//' /app/*.sh /app/crontab \
    && chmod 0750 /app/*.sh \
    && chmod 0640 /app/crontab

# Scheduler starts cron (root PID 1) while all backup jobs execute as backupuser
CMD ["/app/scheduler.sh"]
