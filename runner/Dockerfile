FROM python:3.13-slim-trixie

RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-client sshpass \
    && rm -rf /var/lib/apt/lists/*

COPY runner/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt

ENV ANSIBLE_COLLECTIONS_PATH=/usr/share/ansible/collections
COPY requirements.yml /tmp/collections.yml
RUN ansible-galaxy collection install -r /tmp/collections.yml -p /usr/share/ansible/collections

WORKDIR /work
