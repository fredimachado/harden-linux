# The "fresh VPS": a stock-looking server image running real systemd as PID 1. Ubuntu server images
# come with sudo and python3; a stock Debian one has neither, and the playbook has to cope (stage 1
# installs python3 and sudo), so only Ubuntu gets them here.
ARG BASE_IMAGE=ubuntu:24.04
FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive
RUN . /etc/os-release \
    && extras="" && if [ "$ID" = ubuntu ]; then extras="sudo python3"; fi \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        systemd systemd-sysv dbus openssh-server ca-certificates curl iproute2 $extras \
    && rm -rf /var/lib/apt/lists/*

# Container base images forbid starting services on package install; a real VPS does not.
RUN rm -f /usr/sbin/policy-rc.d

# Provider-style access: root with a password, password logins allowed (like a cloud-init image).
RUN echo 'root:harness-root-pw' | chpasswd \
    && printf 'PasswordAuthentication yes\nPermitRootLogin yes\n' > /etc/ssh/sshd_config.d/50-cloud-init.conf \
    && mkdir -p /run/sshd

# Ubuntu: a non-root sudo user without any authorized key (the harness installs one on demand).
RUN . /etc/os-release \
    && if [ "$ID" = ubuntu ]; then \
         id ubuntu >/dev/null 2>&1 || useradd -m -s /bin/bash ubuntu; \
         usermod -aG sudo ubuntu; \
         echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-ubuntu; \
         chmod 0440 /etc/sudoers.d/90-ubuntu; \
       fi

# Units that make no sense inside a container.
RUN systemctl mask getty.target console-getty.service systemd-udevd.service systemd-udev-trigger.service

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
