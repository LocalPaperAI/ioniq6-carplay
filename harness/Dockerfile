# Bench image: enough to host the unit's own weston 1.10, its apps (through the unit's loader) and a
# stand-in for the micom service. Nothing from the unit is baked in: the rootfs is bind-mounted.
FROM ubuntu:20.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
        dbus python3-dbus python3-gi procps util-linux >/dev/null && rm -rf /var/lib/apt/lists/*
COPY stub/ /opt/stub/
COPY entrypoint.sh /opt/entrypoint.sh
RUN chmod +x /opt/entrypoint.sh
ENTRYPOINT ["/opt/entrypoint.sh"]
