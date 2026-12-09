# Voltrix Energy · Equipo 6 — Mantenimiento Predictivo

Servicio backend de **Mantenimiento Predictivo** para la plataforma distribuida **Voltrix Energy S.A.S.**

- **Integrantes:** Brandon Alexis Franco, Jonathan Aristizábal, Mateo Noguera, Isabella Bermúdez, Juan Marín.
- **Stack:** Go 1.22+ · PostgreSQL 16 Alpine · Docker / Docker Compose · Kubernetes (Floci EKS) · Terraform (IaC).
- **Imagen Docker Hub:** `jonmeister/voltrix-mantenimiento-api` (controlada por `SERVICE_VERSION`, por defecto `1.2.0`).
- **Contrato OpenAPI 3.0.3:** [openapi.yaml](./openapi.yaml) (`GET /openapi.yaml` y Redoc en `GET /docs`).

---

## Estructura del Repositorio

```text
Voltrix_Mantenimiento/
├── cmd/
│   ├── api/                   # Punto de entrada HTTP
│   └── bench/                 # CLI reproducible de benchmark (secuencial vs. Worker Pool)
├── benchmarks/                # Resultados versionados (README.md y results.json)
├── internal/
│   ├── config/                # Configuración por variables de entorno
│   ├── domain/                # DTOs OpenAPI 3.0.3 y validaciones
│   ├── client/                # Adaptadores HTTP (Equipos 1, 3, 4 y 5) + mock Avance 1
│   ├── workerpool/            # Motor de evaluación de riesgo (secuencial y paralelo)
│   ├── repository/            # PostgreSQL 16 (pgx/v5) y migraciones
│   ├── service/               # Orquestación y generación de órdenes
│   └── handler/               # Endpoints REST, trazabilidad JSON y semáforo 429
├── migrations/                # 001_init.sql y semilla 002_seed_avance1.sql
├── k8s/                       # Manifiestos Kubernetes (ConfigMap, Secret, Postgres, Deployment, Service)
├── infra/
│   ├── floci-eks/             # Terraform para clúster EKS en Floci
│   └── ec2/                   # Terraform para AWS EC2 (t3.micro, 1 GiB RAM + 1 GiB Swap)
├── Dockerfile                 # Multi-stage Go -> Alpine no-root
├── docker-compose.yml         # API + PostgreSQL en red privada (192m + 256m)
├── openapi.yaml               # Contrato oficial OpenAPI 3.0.3
├── index.html                 # Visor Redoc embebido en /docs
└── .env.example               # Plantilla de variables (NO subir .env)
```

---

## 1. Ejecución Local (Docker Compose)

```bash
cp .env.example .env
# Edita .env y asigna POSTGRES_PASSWORD

docker compose pull
docker compose up -d
```
*(Para recompilar localmente tras cambiar código Go: `docker compose up -d --build`.)*

### Verificación rápida
```bash
# Salud y base de datos
curl -s http://localhost:8080/health | python3 -m json.tool --no-ensure-ascii

# Contrato OpenAPI
curl -s http://localhost:8080/openapi.yaml | head -n 20

# Listar órdenes (ejemplo Equipo 7)
curl -s -H "X-Equipo-Consumidor: equipo-7" \
  "http://localhost:8080/mantenimiento/ordenes?plantaId=PL-001" | python3 -m json.tool --no-ensure-ascii

# Consultar una orden por ID
curl -s -H "X-Equipo-Consumidor: equipo-7" \
  http://localhost:8080/mantenimiento/ordenes/OM-20261119-001 | python3 -m json.tool --no-ensure-ascii

# Generar órdenes predictivas
curl -s -X POST -H "Content-Type: application/json" -H "X-Equipo-Consumidor: equipo-6" \
  http://localhost:8080/mantenimiento/generar \
  -d '{"plantaIds":["PL-001","PL-002"],"desde":"2026-11-01T00:00:00-05:00","hasta":"2026-11-18T23:59:59-05:00","umbralRiesgo":50}' \
  | python3 -m json.tool --no-ensure-ascii

# Logs y memoria
docker compose logs -f --tail 50 api
docker stats --no-stream voltrix-mantenimiento-api voltrix-mantenimiento-db
```

### Apagar en local
```bash
docker compose down      # conserva datos de PostgreSQL
docker compose down -v   # reinicia PostgreSQL desde cero
```

---

## 2. Despliegue en AWS EC2 con Terraform (Componente B)

### Configurar AWS y Key Pair (fuera del repo)
```bash
aws configure
aws sts get-caller-identity

# Solo si no tienes un Key Pair en us-east-1:
aws ec2 create-key-pair --region us-east-1 --key-name voltrix-equipo6-key \
  --query 'KeyMaterial' --output text > ~/.ssh/voltrix-equipo6-key.pem
chmod 400 ~/.ssh/voltrix-equipo6-key.pem
```

### Aprovisionar EC2
```bash
cd infra/ec2
cp terraform.tfvars.example terraform.tfvars
# Edita key_pair_name, instance_type, ssh_allowed_cidr (tu IP /32) y postgres_password

terraform init
terraform apply
```

### Verificar despliegue público (esperar 2-3 min tras `apply`)
```bash
export API_URL=$(terraform output -raw api_base_url)
export EC2_IP=$(terraform output -raw ec2_public_ip)

curl -s "$API_URL/health" | python3 -m json.tool --no-ensure-ascii
curl -s -H "X-Equipo-Consumidor: equipo-7" \
  "$API_URL/mantenimiento/ordenes?plantaId=PL-001" | python3 -m json.tool --no-ensure-ascii

# Ver logs de peticiones por SSH (sin /health)
ssh -i ~/.ssh/voltrix-equipo6-key.pem ubuntu@"$EC2_IP" \
  "docker logs voltrix-mantenimiento-api | grep -v '\"/health\"'"
```
Registra los outputs `api_base_url`, `openapi_url` y `health_url` en `Coordinacion_Voltrix`.

### Actualizar o destruir EC2
```bash
# Actualizar imagen/código en EC2
ssh -i ~/.ssh/voltrix-equipo6-key.pem ubuntu@"$EC2_IP" \
  "cd /opt/voltrix-mantenimiento && git pull && docker compose pull && docker compose up -d"

# Destruir recursos en AWS
terraform destroy
```

---

## 3. Clúster EKS en Floci y Pods Kubernetes (Componente A)

Los scripts automatizan el arranque del entorno y las pruebas de la API. Para más detalle sobre sus opciones y cada prueba, consulta [scripts/guia_script.md](./scripts/guia_script.md).

### Linux o WSL

Ejecuta los comandos desde la raíz del repositorio. Requieren Bash, Docker con `/var/run/docker.sock` disponible, Terraform y `kubectl`; las pruebas también requieren `curl` y Python 3.

#### Despliegue
```bash
./scripts/floci-up.sh                 # despliega en modo mock
./scripts/floci-up.sh --mode http     # usa las URLs de los otros equipos
./scripts/floci-up.sh --destroy       # destruye Kubernetes y el clúster
./scripts/floci-up.sh --destroy --remove-floci
```

#### Pruebas
```bash
./scripts/floci-test.sh
./scripts/floci-test.sh --only P1,P2
./scripts/floci-test.sh --integracion
./scripts/floci-test.sh --stability-seconds 120
./scripts/floci-test.sh --base-url http://IP:8080  # solo P1 y P2, sin acceso al clúster
```

#### Pruebas manuales rápidas
```bash
export KUBECONFIG="$PWD/kubeconfig.floci"
kubectl get pods,svc,deployments -o wide
kubectl port-forward svc/mantenimiento-svc 8088:8080
curl -s http://localhost:8088/health | python3 -m json.tool --no-ensure-ascii
kubectl logs -f -l app=voltrix-mantenimiento --tail=50
```

### Windows (PowerShell)

Usa Docker Desktop en modo de contenedores Linux, PowerShell 5.1 o posterior y `docker`, `terraform` y `kubectl` en `PATH`. Para las pruebas también se requiere `curl.exe`.

#### Despliegue
```powershell
.\scripts\floci-up.ps1
.\scripts\floci-up.ps1 -Mode http
.\scripts\floci-up.ps1 -Destroy
.\scripts\floci-up.ps1 -Destroy -RemoveFloci
```

#### Pruebas
```powershell
.\scripts\floci-test.ps1
.\scripts\floci-test.ps1 -Only 'P1,P2'
.\scripts\floci-test.ps1 -Integration
.\scripts\floci-test.ps1 -StabilitySeconds 120
.\scripts\floci-test.ps1 -BaseUrl http://IP:8080  # solo P1 y P2
```

Las pruebas guardan sus resultados en `evidencias/floci/<fecha>/`. P3 elimina un pod para comprobar su recuperación y P6 cambia temporalmente la configuración de la API; el script la restaura al terminar.

### Procedimiento manual (alternativa a `floci-up`)

Si no se usa el script, primero inicia Floci y crea el clúster con Terraform:
```bash
docker start floci
# Si el contenedor no existe:
docker run -d --name floci -p 4566:4566 -v /var/run/docker.sock:/var/run/docker.sock floci/floci:latest
cd infra/floci-eks
terraform init
terraform apply -auto-approve
cd ../..
```

Después crea el `kubeconfig`, prepara el secreto y aplica los manifiestos de `k8s/`:
```bash
K8S_PORT=$(docker port floci-aws-eks-voltrix-mantenimiento-eks 6443 | head -n1 | awk -F: '{print $NF}')
docker exec floci-aws-eks-voltrix-mantenimiento-eks cat /etc/rancher/k3s/k3s.yaml \
  | sed "s|https://127.0.0.1:6443|https://localhost:${K8S_PORT}|g" > kubeconfig.floci
chmod 600 kubeconfig.floci
cp k8s/secret.example.yaml k8s/secret.yaml
# Edita k8s/secret.yaml; está ignorado por Git.
export KUBECONFIG="$PWD/kubeconfig.floci"
kubectl apply -f k8s/configmap.yaml -f k8s/secret.yaml -f k8s/postgres.yaml \
  -f k8s/deployment.yaml -f k8s/service.yaml
kubectl rollout status deployment/mantenimiento-db
kubectl rollout status deployment/mantenimiento-api
```

---

## 4. Pruebas Unitarias y Benchmark Local (Secuencial vs. Worker Pool)

Los resultados completos de referencia (hardware, mediana, desviación estándar, *Speedup*, eficiencia, desglose de *overhead* y verificación 1 a 1 de equivalencia) se encuentran versionados en [benchmarks/README.md](./benchmarks/README.md) y [benchmarks/results.json](./benchmarks/results.json).

```bash
# Pruebas unitarias (incluye equivalencia secuencial vs. paralelo para W=1,2,4,8,16)
docker run --rm -v "$PWD":/src -w /src golang:1.22-alpine sh -c "go vet ./... && go test -v ./..."

# Reproducir benchmark local completo
docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e GOPATH=/tmp/go -e GOCACHE=/tmp/gocache \
  -v "$PWD":/src -w /src golang:1.22-alpine \
  go run ./cmd/bench -sizes 1270,20000,100000,250000 -workers 1,2,4,8,12,16 -reps 7
```
