#!/bin/bash
# Bootstrap de SO da VM — idempotente, sem nenhuma variável de projeto. Faz só
# o que é comum a qualquer SaaS: Docker, nginx, UFW, swap, patches automáticos.
# Corrido sempre à mão por SSH (nunca como GCE startup-script, nunca passado
# na criação da VM) — uma vez, depois de entrar na VM pela primeira vez, ou
# uma vez antes de gerar a imagem dourada.
#
# Seguro de correr mais que uma vez: cada passo verifica o estado atual antes
# de agir.
#
# Uso: sudo ./bootstrap-vm.sh

set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Corre isto com sudo: sudo ./bootstrap-vm.sh" >&2
    exit 1
fi

# Quando corrido com sudo, $(whoami) seria "root" — queremos o utilizador real
# (o auto-provisionado pela GCP a partir da conta Google usada no login).
REAL_USER="${SUDO_USER:-$(logname)}"

echo "== 1/6 Atualizar pacotes =="
apt-get update -qq
apt-get upgrade -y -qq

echo "== 2/6 Utilitários base (git, nano, ufw, unattended-upgrades) =="
apt-get install -y -qq ca-certificates curl gnupg ufw unattended-upgrades git nano

echo "== 3/6 Docker Engine + compose plugin =="
if command -v docker > /dev/null 2>&1; then
    echo "Docker já instalado, a saltar."
else
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
      $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list
    apt-get update -qq
    apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-compose-plugin
fi
usermod -aG docker "$REAL_USER"

echo "== 4/6 nginx =="
apt-get install -y -qq nginx
mkdir -p /etc/nginx/ssl

echo "== 5/6 UFW (22/80/443) =="
ufw allow OpenSSH > /dev/null
ufw allow 80/tcp > /dev/null
ufw allow 443/tcp > /dev/null
ufw --force enable > /dev/null

echo "== 6/6 Swap de 2GB + patches automáticos =="
if swapon --show=NAME --noheadings | grep -q '^/swapfile$'; then
    echo "Swap já ativo, a saltar."
else
    fallocate -l 2G /swapfile
    chmod 600 /swapfile
    mkswap /swapfile > /dev/null
    swapon /swapfile
    if ! grep -q '^/swapfile ' /etc/fstab; then
        echo '/swapfile none swap sw 0 0' >> /etc/fstab
    fi
fi

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

echo
echo "Bootstrap concluído."
echo "IMPORTANTE: sai e volta a entrar em SSH agora, para o grupo 'docker' fazer efeito na sessão de ${REAL_USER}."
echo "Próximo passo: ./configure-project.sh"
