# Disposable Kali toolbox. Rebuild any time: docker compose build --no-cache
FROM kalilinux/kali-rolling

ARG KALI_META=kali-linux-headless
ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get -y full-upgrade && \
    apt-get install -y --no-install-recommends \
        ${KALI_META} \
        git curl wget vim tmux zsh python3-pip pipx golang \
        seclists wordlists \
    && apt-get clean && rm -rf /var/lib/apt/lists/*

# Atomic Red Team test definitions (read/plan from here; run them only against lab targets)
RUN git clone --depth 1 https://github.com/redcanaryco/atomic-red-team.git /opt/atomic-red-team

WORKDIR /work
CMD ["/bin/zsh"]
