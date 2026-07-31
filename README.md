# saas-vm-deploy-toolkit

Scripts e templates para levar um SaaS Django (API + Postgres) a produção
numa VM Compute Engine da **Always Free tier** da GCP: Docker, nginx
(reverse proxy otimizado), cron com logs rotativos, e deploy blue-green sem
downtime. Generalizado a partir de deploys reais em produção.

Nenhum ficheiro aqui tem segredos reais — só placeholders genéricos
(`<PROJECT>`, `<DOMAIN>`, etc.) e valores `TODO_PREENCHER`. É por isso que
este repositório é público: qualquer VM nova consegue `git clone` sem
precisar de nenhuma credencial.

O contexto completo — porquê cada escolha, GCP free tier, IAM cross-project,
Cloudflare, backups, secrets — está documentado à parte (runbook
`gcp-vm-deploy.md`); este repositório é só a parte executável.

## Quickstart

Numa VM Ubuntu já criada (ver o runbook para a criação da VM em si — zona,
IP estático, imagem):

```bash
git clone https://github.com/chrisdomingues/saas-vm-deploy-toolkit.git ~/<projeto>-setup
cd ~/<projeto>-setup

# 1. Uma vez por VM (salta se já vier de uma imagem dourada pré-configurada)
sudo ./bootstrap-vm.sh
# sai e volta a entrar em SSH aqui, para o grupo "docker" fazer efeito

# 2. Wizard interativo: pergunta os valores do projeto, gera tudo
./configure-project.sh

# 3. Preencher os TODO_PREENCHER que o wizard listar em ~/<projeto>/.env
#    (chaves de integrações de terceiros — Twilio, EuPago, SMTP, Vertex —
#    não são perguntadas, o wizard não as adivinha)

# 4. Arrancar — o MESMO comando serve para o primeiro arranque e para
#    todos os releases seguintes:
cd ~/<projeto>
./deploy.sh <tag-da-imagem>
```

## O que cada ficheiro faz

| Ficheiro | Papel |
|---|---|
| `bootstrap-vm.sh` | Não interativo, idempotente. SO/pacotes: Docker + compose plugin, nginx, UFW, swap de 2GB, patches automáticos. Sem nada específico de projeto. |
| `configure-project.sh` | Interativo. Pergunta os valores de infraestrutura, gera e instala todos os ficheiros abaixo com os valores certos. |
| `docker-compose.yml.template` | `db` + `api`, limites de CPU/RAM pensados para uma `e2-micro` (1 vCPU, 1GB RAM). |
| `.env.template` | Chaves de infraestrutura (Django, Postgres) preenchidas; integrações de terceiros como `TODO_PREENCHER`. |
| `nginx-vm.conf.template` | Reverse proxy para o container, gzip, cache de estáticos/media, headers de segurança, real IP da Cloudflare. |
| `nginx-flip.sh.template` | Wrapper de root que só troca a porta do nginx entre principal/alternada — usado pelo `deploy.sh` em vez de dar sudo sobre `sed`/`nginx` genéricos. |
| `deploy-zero-downtime.sh.template` | Deploy blue-green: sobe a imagem nova numa porta alternada, espera health check, troca o nginx, recria o serviço principal, troca o nginx de volta. Serve tanto para o primeiro arranque como para releases seguintes. |
| `cron-vm.template` | Crontab do host (`docker exec` para dentro do container) + backup diário para Cloud Storage. |
| `logrotate-vm.template` | Rotação do log de cron (falta ser rodado por omissão em qualquer setup manual). |

## Nada disto corre sozinho

Todos os scripts são pensados para correr **à mão, por SSH**, depois da VM já
existir — nada aqui é passado como GCE `startup-script` nem ligado à criação
da VM. Quem cria a VM decide quando corre cada passo.
