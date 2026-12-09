#!/usr/bin/env bash
# =============================================================================
# floci-up.sh — Voltrix Energy · Equipo 6 · Mantenimiento Predictivo
#
# Levanta Floci, crea el clúster EKS emulado con Terraform y despliega la API
# y PostgreSQL con los manifiestos de k8s/. Se puede ejecutar varias veces.
#
# Uso:
#   ./scripts/floci-up.sh                 # modo mock (datos simulados)
#   ./scripts/floci-up.sh --mode http     # consume a los otros equipos (URLs del ConfigMap)
#   ./scripts/floci-up.sh --destroy       # borra recursos y clúster
#   ./scripts/floci-up.sh --destroy --remove-floci   # además borra el contenedor Floci
# =============================================================================
set -euo pipefail

MODE="mock"
DESTROY="false"
REMOVE_FLOCI="false"
ROLLOUT_TIMEOUT="300s"

usage() {
  sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --mode)
      [ $# -ge 2 ] || { echo "Falta el valor de --mode (mock|http)"; exit 1; }
      MODE="$2"; shift 2 ;;
    --destroy)      DESTROY="true"; shift ;;
    --remove-floci) REMOVE_FLOCI="true"; shift ;;
    -h|--help)      usage ;;
    *) echo "Opción desconocida: $1 (use --help)"; exit 1 ;;
  esac
done

case "$MODE" in
  mock|http) ;;
  *) echo "--mode debe ser mock o http"; exit 1 ;;
esac

# --- Rutas ---------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TF_DIR="$REPO_ROOT/infra/floci-eks"
K8S_DIR="$REPO_ROOT/k8s"
KUBECONFIG_FILE="$REPO_ROOT/kubeconfig.floci"
FLOCI_NAME="floci"
FLOCI_ENDPOINT="http://localhost:4566"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m✔ %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m! %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 1; }

k() { kubectl --kubeconfig "$KUBECONFIG_FILE" "$@"; }

# --- 1. Requisitos -------------------------------------------------------
check_requirements() {
  log "Verificando requisitos"
  for bin in docker terraform kubectl; do
    command -v "$bin" >/dev/null 2>&1 || die "No se encontró '$bin' en el PATH."
  done
  docker info >/dev/null 2>&1 \
    || die "Docker no responde. Inicie Docker (o use sudo / agregue su usuario al grupo docker)."
  [ -S /var/run/docker.sock ] \
    || die "No existe /var/run/docker.sock; Floci lo necesita. En WSL active la integración con Docker Desktop."
  [ -d "$TF_DIR" ]  || die "No existe $TF_DIR (ejecute el script dentro del repositorio)."
  [ -d "$K8S_DIR" ] || die "No existe $K8S_DIR."
  ok "docker, terraform y kubectl disponibles"
}

# --- 2. Floci --------------------------------------------------------------
ensure_floci() {
  log "Verificando el contenedor Floci"
  if docker ps --format '{{.Names}}' | grep -qx "$FLOCI_NAME"; then
    ok "Floci ya está en ejecución"
  elif docker ps -a --format '{{.Names}}' | grep -qx "$FLOCI_NAME"; then
    docker start "$FLOCI_NAME" >/dev/null
    ok "Floci iniciado"
  else
    docker run -d --name "$FLOCI_NAME" -p 4566:4566 \
      -v /var/run/docker.sock:/var/run/docker.sock floci/floci:latest >/dev/null
    ok "Contenedor Floci creado"
    # Un Floci nuevo no conoce lo que Terraform guardó antes: se descarta el estado viejo.
    if ls "$TF_DIR"/terraform.tfstate* >/dev/null 2>&1; then
      warn "Se elimina el estado de Terraform anterior (Floci es nuevo)."
      rm -f "$TF_DIR"/terraform.tfstate "$TF_DIR"/terraform.tfstate.backup
    fi
  fi

  printf 'Esperando a que Floci responda en %s ' "$FLOCI_ENDPOINT"
  for _ in $(seq 1 60); do
    if docker ps --format '{{.Names}}' | grep -qx "$FLOCI_NAME" \
       && (exec 3<>/dev/tcp/127.0.0.1/4566) 2>/dev/null; then
      echo; ok "Floci escuchando en el puerto 4566"; return
    fi
    printf '.'; sleep 2
  done
  echo; die "Floci no respondió en 120 s. Revise: docker logs $FLOCI_NAME"
}

# --- 3. Clúster con Terraform -------------------------------------------
create_cluster() {
  log "Creando el clúster EKS emulado con Terraform"
  ( cd "$TF_DIR" && terraform init -input=false && terraform apply -auto-approve -input=false )
  CLUSTER_NAME="$(cd "$TF_DIR" && terraform output -raw cluster_name)"
  EKS_CONTAINER="floci-aws-eks-${CLUSTER_NAME}"
  ok "Clúster '$CLUSTER_NAME' creado"
}

# --- 4. kubeconfig ---------------------------------------------------------
write_kubeconfig() {
  log "Generando kubeconfig ($EKS_CONTAINER)"
  printf 'Esperando el contenedor del clúster '
  for _ in $(seq 1 60); do
    docker ps --format '{{.Names}}' | grep -qx "$EKS_CONTAINER" && break
    printf '.'; sleep 3
  done
  echo
  docker ps --format '{{.Names}}' | grep -qx "$EKS_CONTAINER" \
    || die "No apareció el contenedor $EKS_CONTAINER. Revise: docker logs $FLOCI_NAME"

  local port=""
  for _ in $(seq 1 30); do
    port="$(docker port "$EKS_CONTAINER" 6443 2>/dev/null | head -n1 | awk -F: '{print $NF}')" || true
    [ -n "$port" ] && break
    sleep 2
  done
  [ -n "$port" ] || die "No se pudo obtener el puerto 6443 de $EKS_CONTAINER."

  local ready="false"
  for _ in $(seq 1 60); do
    if docker exec "$EKS_CONTAINER" cat /etc/rancher/k3s/k3s.yaml 2>/dev/null \
         | sed "s|https://127.0.0.1:6443|https://localhost:${port}|g" > "$KUBECONFIG_FILE" \
       && [ -s "$KUBECONFIG_FILE" ]; then
      ready="true"; break
    fi
    sleep 3
  done
  [ "$ready" = "true" ] || die "No se pudo leer k3s.yaml del clúster."
  chmod 600 "$KUBECONFIG_FILE"

  printf 'Esperando a que el nodo esté Ready '
  for _ in $(seq 1 60); do
    if k get nodes 2>/dev/null | grep -q ' Ready'; then
      echo; ok "Nodo Ready (puerto API: $port)"; return
    fi
    printf '.'; sleep 3
  done
  echo; die "El nodo no llegó a Ready en 180 s."
}

# --- 5. Secret ---------------------------------------------------------------
ensure_secret() {
  log "Verificando k8s/secret.yaml"
  local file="$K8S_DIR/secret.yaml"
  if [ -f "$file" ]; then
    ok "secret.yaml ya existe; se reutiliza"
    return
  fi
  # Si el clúster ya tiene el secret (despliegue anterior), se reutilizan sus valores:
  # generar otra contraseña dejaría a la API y a PostgreSQL desincronizados.
  local old_pass old_url
  old_pass="$(k get secret mantenimiento-secret -o jsonpath='{.data.POSTGRES_PASSWORD}' 2>/dev/null | base64 -d 2>/dev/null)" || true
  old_url="$(k get secret mantenimiento-secret -o jsonpath='{.data.DATABASE_URL}' 2>/dev/null | base64 -d 2>/dev/null)" || true
  if [ -n "$old_pass" ] && [ -n "$old_url" ]; then
    cat > "$file" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: mantenimiento-secret
  labels:
    app: voltrix-mantenimiento
    equipo: equipo-6
type: Opaque
stringData:
  POSTGRES_PASSWORD: "${old_pass}"
  DATABASE_URL: "${old_url}"
EOF
    chmod 600 "$file"
    warn "El clúster ya tenía un secret: se reutilizó su contraseña en secret.yaml."
    return
  fi

  local pass
  if command -v openssl >/dev/null 2>&1; then
    pass="$(openssl rand -hex 16)"
  else
    pass="$(head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  fi
  cat > "$file" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: mantenimiento-secret
  labels:
    app: voltrix-mantenimiento
    equipo: equipo-6
type: Opaque
stringData:
  POSTGRES_PASSWORD: "${pass}"
  DATABASE_URL: "postgres://voltrix_user:${pass}@mantenimiento-db:5432/voltrix_mantenimiento?sslmode=disable"
EOF
  chmod 600 "$file"
  ok "secret.yaml generado con una contraseña aleatoria (está ignorado por Git)"
}

# --- 6. Manifiestos ----------------------------------------------------------
deploy_manifests() {
  log "Aplicando manifiestos de Kubernetes"
  local secret_changed="false" before after
  # Se compara el valor real del secret antes y después: kubectl dice "configured" siempre
  # que el Secret usa stringData, así que ese mensaje no sirve para detectar cambios.
  before="$(k get secret mantenimiento-secret -o jsonpath='{.data.DATABASE_URL}' 2>/dev/null)" || true
  k apply -f "$K8S_DIR/secret.yaml"
  after="$(k get secret mantenimiento-secret -o jsonpath='{.data.DATABASE_URL}' 2>/dev/null)" || true
  if [ -n "$before" ] && [ "$before" != "$after" ]; then secret_changed="true"; fi

  k apply -f "$K8S_DIR/configmap.yaml" -f "$K8S_DIR/postgres.yaml" \
          -f "$K8S_DIR/deployment.yaml" -f "$K8S_DIR/service.yaml"

  if [ "$secret_changed" = "true" ]; then
    # Sin volumen persistente, reiniciar PostgreSQL lo reinicializa con la contraseña vigente.
    # (Si se agrega un PVC, este paso ya no basta: habría que cambiar la clave dentro de la BD.)
    warn "El secret cambió: se reinician PostgreSQL y la API para que usen la misma contraseña."
    k rollout restart deployment/mantenimiento-db
    k rollout status deployment/mantenimiento-db --timeout="$ROLLOUT_TIMEOUT"
    k rollout restart deployment/mantenimiento-api
  fi

  log "Esperando PostgreSQL"
  k rollout status deployment/mantenimiento-db --timeout="$ROLLOUT_TIMEOUT"

  log "Configurando la fuente de datos de la API: $MODE"
  if [ "$MODE" = "mock" ]; then
    k set env deployment/mantenimiento-api DATA_SOURCE=mock
  else
    # Quita el override para que valga lo que dice el ConfigMap (http).
    k set env deployment/mantenimiento-api DATA_SOURCE-
  fi

  log "Esperando la API (2 réplicas)"
  k rollout status deployment/mantenimiento-api --timeout="$ROLLOUT_TIMEOUT"
}

summary() {
  log "Estado final"
  k get pods,svc,deployments -o wide
  cat <<EOF

Listo. Para usar el clúster:
  export KUBECONFIG="$KUBECONFIG_FILE"
  kubectl port-forward svc/mantenimiento-svc 8088:8080
  curl -s http://localhost:8088/health

Modo de datos: $MODE
Para borrar todo: ./scripts/floci-up.sh --destroy
EOF
}

# --- Destrucción -------------------------------------------------------------
destroy_all() {
  log "Destruyendo el despliegue"
  if docker ps --format '{{.Names}}' | grep -qx "$FLOCI_NAME"; then
    if [ -s "$KUBECONFIG_FILE" ]; then
      k delete -f "$K8S_DIR/service.yaml" -f "$K8S_DIR/deployment.yaml" \
              -f "$K8S_DIR/postgres.yaml" -f "$K8S_DIR/configmap.yaml" \
              --ignore-not-found --timeout=60s || warn "No se pudieron borrar todos los recursos de Kubernetes."
      [ -f "$K8S_DIR/secret.yaml" ] && k delete -f "$K8S_DIR/secret.yaml" --ignore-not-found || true
    fi
    ( cd "$TF_DIR" && terraform destroy -auto-approve -input=false ) \
      || warn "terraform destroy terminó con errores."
  else
    warn "Floci no está en ejecución; se omite terraform destroy."
  fi
  rm -f "$KUBECONFIG_FILE"
  if [ "$REMOVE_FLOCI" = "true" ]; then
    docker rm -f "$FLOCI_NAME" >/dev/null 2>&1 || true
    docker ps -a --format '{{.Names}}' | grep '^floci-aws-eks-' | xargs -r docker rm -f >/dev/null 2>&1 || true
    rm -f "$TF_DIR"/terraform.tfstate "$TF_DIR"/terraform.tfstate.backup
    ok "Contenedores de Floci eliminados"
  fi
  ok "Entorno destruido"
}

# --- Principal --------------------------------------------------------------
check_requirements
if [ "$DESTROY" = "true" ]; then
  destroy_all
  exit 0
fi
ensure_floci
create_cluster
write_kubeconfig
ensure_secret
deploy_manifests
summary