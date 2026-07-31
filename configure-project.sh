#!/bin/bash
# Wizard interativo: pergunta os valores de infraestrutura de um novo SaaS e
# gera docker-compose.yml, .env, .env.example, a config de nginx, o
# nginx-flip.sh, o deploy.sh, o crontab e o logrotate, todos já com os
# valores certos, nos destinos certos, com as permissões certas.
#
# Corrido à mão por SSH, depois de ./bootstrap-vm.sh. NÃO corre com sudo — usa
# sudo internamente só nos passos que precisam (nginx/cron/logrotate/sudoers/
# nginx-flip); o resto fica na tua própria home.
#
# Credenciais de integrações de terceiros (Twilio, EuPago/MB WAY, SMTP,
# Vertex) não são perguntadas aqui — ficam como TODO_PREENCHER no .env
# gerado, para preencheres à mão depois (ver checklist no fim).
#
# Termina sem arrancar a stack de propósito — revê o .env antes de correr
# ./deploy.sh.
#
# Uso:
#   ./configure-project.sh                # pergunta tudo, ou reutiliza
#                                          # configuração existente se
#                                          # encontrar uma para o mesmo projeto
#   ./configure-project.sh --reconfigure  # ignora configuração existente,
#                                          # pergunta tudo de novo (cuidado:
#                                          # mudar POSTGRES_PASSWORD depois de
#                                          # já haver dados quebra a ligação)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RECONFIGURE=0
[ "${1:-}" = "--reconfigure" ] && RECONFIGURE=1

if [ "$(id -u)" -eq 0 ]; then
    echo "Não corras isto com sudo/root — corre como o teu utilizador normal." >&2
    exit 1
fi

declare -A VALUES

ask() {
    local key="$1" prompt="$2" default="${3:-}"
    local value=""
    if [ -n "$default" ]; then
        read -rp "${prompt} [${default}]: " value
        value="${value:-$default}"
    else
        while [ -z "$value" ]; do
            read -rp "${prompt}: " value
        done
    fi
    VALUES["$key"]="$value"
}

echo "=== Configuração do SaaS (só os valores de infraestrutura) ==="
ask PROJECT "Nome do projeto (slug, ex: vitrina)"

PROJECT="${VALUES[PROJECT]}"
PROJECT_DIR="$HOME/$PROJECT"
CONF_FILE="$PROJECT_DIR/.saas-deploy.conf"

if [ "$RECONFIGURE" -eq 0 ] && [ -f "$CONF_FILE" ]; then
    echo "Configuração existente encontrada em ${CONF_FILE} — a reutilizar."
    echo "(usa --reconfigure para perguntar tudo de novo)"
    # shellcheck disable=SC1090
    source "$CONF_FILE"
    for key in PROJECT DOMAIN ROOT_DOMAIN GCP_PROJECT_ID IMAGE_GCP_PROJECT_ID ARTIFACT_REPO \
               COMPONENT REGION APP_PORT APP_PORT_ALT HEALTH_PATH SERVICE_NAME \
               BACKUP_BUCKET STATIC_ROOT_NAME POSTGRES_PASSWORD SECRET_KEY; do
        VALUES["$key"]="${!key}"
    done
else
    ask DOMAIN "Domínio desta API (ex: api.vitrina.pt)"

    # Palpite do domínio raiz: tira o primeiro label se houver mais que 2
    # (api.vitrina.pt -> vitrina.pt). Heurística simples, por isso é sempre
    # confirmável/corrigível a seguir — não tenta acertar TLDs compostos
    # (.com.pt, .co.uk, etc.) sozinha.
    _root_guess="${VALUES[DOMAIN]}"
    if [[ "$_root_guess" == *.*.* ]]; then
        _root_guess="${_root_guess#*.}"
    fi
    ask ROOT_DOMAIN "Domínio raiz (cobre api./app./backoffice./etc. e o domínio nu)" "$_root_guess"

    ask GCP_PROJECT_ID "GCP project id da VM"
    ask IMAGE_GCP_PROJECT_ID "GCP project id onde está a imagem no Artifact Registry" "${VALUES[GCP_PROJECT_ID]}"
    ask ARTIFACT_REPO "Nome do repositório Artifact Registry" "docker-registry"
    ask COMPONENT "Nome do componente/imagem" "api"
    ask REGION "Região GCP (Artifact Registry + bucket de backups)" "us-east1"
    ask APP_PORT "Porta principal da app" "8000"
    ask APP_PORT_ALT "Porta alternada (zero-downtime)" "8001"
    ask STATIC_ROOT_NAME "Nome do STATIC_ROOT dentro do container Django (ver settings.py — 'static' ou 'staticfiles' são ambos comuns, têm de bater certo)" "staticfiles"
    ask HEALTH_PATH "Path de health check" "/"
    ask SERVICE_NAME "Nome do serviço no docker-compose" "api"
    ask BACKUP_BUCKET "Nome do bucket Cloud Storage para backups" "${PROJECT}-backups"

    # Gerados, nunca perguntados. hex (não base64) de propósito: base64 pode
    # conter "/" e "+", que quebrariam a substituição por sed mais abaixo.
    VALUES[POSTGRES_PASSWORD]="$(openssl rand -hex 32)"
    VALUES[SECRET_KEY]="$(openssl rand -hex 32)"
fi

VALUES[PROJECT]="$PROJECT"
VALUES[PROJECT_DIR]="$PROJECT_DIR"
VALUES[STATIC_DIR]="$PROJECT_DIR/static"
VALUES[MEDIA_DIR]="$PROJECT_DIR/media"
VALUES[NGINX_CONF_PATH]="/etc/nginx/conf.d/${PROJECT}.conf"

echo
echo "=== A criar diretórios ==="
mkdir -p "$PROJECT_DIR"/{secrets,static,media}
chmod 700 "$PROJECT_DIR/secrets"

# nginx corre como "www-data", não como o deploy user — sem isto, a home do
# deploy user (tipicamente 750 por omissão, sem acesso de "outros") bloqueia
# o www-data logo no primeiro diretório, antes de sequer chegar a static/,
# e todos os estáticos voltam 403. "o+x" na home só permite ATRAVESSAR um
# caminho já conhecido, não lista o conteúdo (ls ~ continua a falhar para
# outros utilizadores) — não expõe nada que não seja explicitamente servido
# a seguir. "secrets/" fica de fora de propósito, continua 700.
chmod o+x "$HOME"
chmod o+x "$PROJECT_DIR"
chmod o+rx "$PROJECT_DIR/static" "$PROJECT_DIR/media"

# Renderiza um template substituindo todos os <CHAVE> presentes em VALUES.
# Placeholders que não estejam em VALUES (ex. <container>, <comando-django-1>
# no cron-vm.template) ficam de propósito por preencher — não são
# infraestrutura, são específicos do negócio de cada SaaS.
render() {
    local src="$1"
    local tmp
    tmp="$(mktemp)"
    cp "$src" "$tmp"
    local key
    for key in "${!VALUES[@]}"; do
        sed -i "s|<${key}>|${VALUES[$key]}|g" "$tmp"
    done
    echo "$tmp"
}

echo "=== A gerar docker-compose.yml e .env ==="
tmp="$(render "$SCRIPT_DIR/docker-compose.yml.template")"
mv "$tmp" "$PROJECT_DIR/docker-compose.yml"

tmp="$(render "$SCRIPT_DIR/.env.template")"
mv "$tmp" "$PROJECT_DIR/.env"
chmod 600 "$PROJECT_DIR/.env"

# .env.example sanitizado, derivado mecanicamente do .env real: mesmas
# chaves, todos os valores em branco. Linhas de comentário/vazias mantêm-se.
sed -E 's/^([A-Za-z_][A-Za-z0-9_]*)=.*/\1=/' "$PROJECT_DIR/.env" > "$PROJECT_DIR/.env.example"

echo "=== A garantir certificado TLS de origem (temporário, se ainda não existir) ==="
# nginx-vm.conf.template já espera um certificado em /etc/nginx/ssl/ (o
# Cloudflare Origin Certificate, configurado à mão na secção 8 do runbook,
# depois de teres o domínio na Cloudflare). Sem ISTO agora, "nginx -t" a
# seguir falha logo — mesmo antes de teres chegado à Cloudflare. Gera-se aqui
# um self-signed temporário só para o nginx conseguir arrancar; os caminhos
# de ficheiro são os mesmos que a secção 8 usa, por isso substituir pelo
# certificado real mais tarde é só sobrescrever o conteúdo e recarregar o
# nginx — nunca é preciso voltar a mexer na config.
CERT_PATH="/etc/nginx/ssl/${PROJECT}-origin.pem"
KEY_PATH="/etc/nginx/ssl/${PROJECT}-origin.key"
if sudo test -f "$CERT_PATH" && sudo test -f "$KEY_PATH"; then
    echo "Certificado já existe em ${CERT_PATH} — a manter."
else
    echo "Nenhum certificado encontrado — a gerar um self-signed temporário."
    echo "IMPORTANTE: substituir por um Cloudflare Origin Certificate real antes"
    echo "de ativar 'Full (strict)' na Cloudflare (ver gcp-vm-deploy.md secção 8)."
    tmp_key="$(mktemp)"
    tmp_cert="$(mktemp)"
    openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
        -keyout "$tmp_key" -out "$tmp_cert" \
        -subj "/CN=${VALUES[DOMAIN]}" 2>/dev/null
    sudo mkdir -p /etc/nginx/ssl
    sudo install -m 0600 -o root -g root "$tmp_key" "$KEY_PATH"
    sudo install -m 0644 -o root -g root "$tmp_cert" "$CERT_PATH"
    rm -f "$tmp_key" "$tmp_cert"
fi

echo "=== A gerar a config de nginx ==="
tmp="$(render "$SCRIPT_DIR/nginx-vm.conf.template")"
sudo install -m 0644 -o root -g root "$tmp" "/etc/nginx/conf.d/${PROJECT}.conf"
rm -f "$tmp"
sudo nginx -t

echo "=== A gerar o wrapper nginx-flip.sh ==="
tmp="$(render "$SCRIPT_DIR/nginx-flip.sh.template")"
sudo install -m 0750 -o root -g root "$tmp" "/usr/local/sbin/${PROJECT}-nginx-flip.sh"
rm -f "$tmp"

echo "=== A gerar deploy.sh ==="
tmp="$(render "$SCRIPT_DIR/deploy-zero-downtime.sh.template")"
install -m 0700 "$tmp" "$PROJECT_DIR/deploy.sh"
rm -f "$tmp"

echo "=== A gerar cron e logrotate ==="
tmp="$(render "$SCRIPT_DIR/cron-vm.template")"
sudo install -m 0644 -o root -g root "$tmp" "/etc/cron.d/${PROJECT}"
rm -f "$tmp"

tmp="$(render "$SCRIPT_DIR/logrotate-vm.template")"
sudo install -m 0644 -o root -g root "$tmp" "/etc/logrotate.d/${PROJECT}"
rm -f "$tmp"

echo "=== A configurar sudoers para o deploy sem downtime ==="
# NOPASSWD só sobre o wrapper nginx-flip.sh, nunca sobre "sed"/"nginx"
# genéricos — ver o comentário no topo de nginx-flip.sh.template.
echo "$(whoami) ALL=(ALL) NOPASSWD: /usr/local/sbin/${PROJECT}-nginx-flip.sh" \
    | sudo tee "/etc/sudoers.d/${PROJECT}-deploy" > /dev/null
sudo chmod 440 "/etc/sudoers.d/${PROJECT}-deploy"

echo
echo "=== A gravar configuração para reexecuções futuras ==="
{
    echo "PROJECT=${VALUES[PROJECT]}"
    echo "DOMAIN=${VALUES[DOMAIN]}"
    echo "ROOT_DOMAIN=${VALUES[ROOT_DOMAIN]}"
    echo "GCP_PROJECT_ID=${VALUES[GCP_PROJECT_ID]}"
    echo "IMAGE_GCP_PROJECT_ID=${VALUES[IMAGE_GCP_PROJECT_ID]}"
    echo "ARTIFACT_REPO=${VALUES[ARTIFACT_REPO]}"
    echo "COMPONENT=${VALUES[COMPONENT]}"
    echo "REGION=${VALUES[REGION]}"
    echo "APP_PORT=${VALUES[APP_PORT]}"
    echo "APP_PORT_ALT=${VALUES[APP_PORT_ALT]}"
    echo "HEALTH_PATH=${VALUES[HEALTH_PATH]}"
    echo "SERVICE_NAME=${VALUES[SERVICE_NAME]}"
    echo "BACKUP_BUCKET=${VALUES[BACKUP_BUCKET]}"
    echo "STATIC_ROOT_NAME=${VALUES[STATIC_ROOT_NAME]}"
    echo "POSTGRES_PASSWORD=${VALUES[POSTGRES_PASSWORD]}"
    echo "SECRET_KEY=${VALUES[SECRET_KEY]}"
} > "$CONF_FILE"
chmod 600 "$CONF_FILE"

echo
echo "=================================================================="
echo "Configuração de ${PROJECT} concluída."
echo
echo "Falta preencher em ${PROJECT_DIR}/.env:"
grep -E '=TODO_PREENCHER$' "$PROJECT_DIR/.env" | cut -d= -f1 | sed 's/^/  - /' || echo "  (nenhum — todos os blocos de integrações foram removidos ou já preenchidos)"
echo
echo "Falta preencher em /etc/cron.d/${PROJECT}:"
echo "  - <container>, <db_container> e os management commands reais"
echo "    (<comando-django-1>, <comando-django-2>) — são específicos deste SaaS."
echo
echo "Falta colocar, se este projeto usar Vertex AI:"
echo "  - ${PROJECT_DIR}/secrets/vertex.json"
echo
echo "Certificado TLS: self-signed TEMPORÁRIO em /etc/nginx/ssl/${PROJECT}-origin.{pem,key}"
echo "  (a menos que já existisse um real) — substituir pelo Cloudflare Origin"
echo "  Certificate antes de ativar 'Full (strict)' na Cloudflare (secção 8)."
echo
echo "Próximo passo — o MESMO comando para o primeiro arranque e para todos"
echo "os releases seguintes:"
echo "  cd ${PROJECT_DIR} && ./deploy.sh <tag-da-imagem>"
echo "=================================================================="
