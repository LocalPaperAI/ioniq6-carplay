# Bench image: hosts the unit's own weston 1.10, its apps (through the unit's loader) and a stand-in
# for the micom service. Nothing from the unit is baked in: its rootfs is bind-mounted at /hu.
FROM ubuntu:20.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends \
        dbus python3-dbus python3-gi curl procps util-linux >/dev/null && rm -rf /var/lib/apt/lists/*
# The unit's desktop-shell links libwebp.so.5 (the unit image ships no copy: it never runs that
# shell). Take the x86-64 library from the last Ubuntu release that had it, for the bench only.
RUN curl -sfL -o /tmp/webp.deb \
      http://old-releases.ubuntu.com/ubuntu/pool/main/libw/libwebp/libwebp5_0.4.3-1.3_amd64.deb \
 && dpkg-deb -x /tmp/webp.deb /opt/unitlib && rm /tmp/webp.deb && ls /opt/unitlib/usr/lib/x86_64-linux-gnu
COPY stub/ /opt/stub/
COPY entrypoint.sh /opt/entrypoint.sh
RUN chmod +x /opt/entrypoint.sh
ENTRYPOINT ["/opt/entrypoint.sh"]
