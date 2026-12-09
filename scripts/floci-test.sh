#!/usr/bin/env bash
# =============================================================================
# floci-test.sh — Voltrix Energy · Equipo 6 · Mantenimiento Predictivo
#
# Pruebas sobre el despliegue en Floci EKS (levantado con floci-up.sh) y
# generación de evidencia en evidencias/floci/<fecha>/.
#
# Pruebas:
#   P1 Endpoints y códigos de error     P5 Balanceo de carga entre réplicas
#   P2 Secuencial vs. paralelo          P6 Carga (200/429) y fallo de dependencia (429/502)
#   P3 Réplicas y recuperación          P7 Estabilidad (carga baja sostenida)
#   P4 Integración con otros equipos (solo con --integracion)
#
# Uso:
#   ./scripts/floci-test.sh                          # P1,P2,P3,P5,P6,P7
#   ./scripts/floci-test.sh --only P1,P2             # solo algunas pruebas
#   ./scripts/floci-test.sh --integracion            # agrega P4 (cambia la API a modo http)
#   ./scripts/floci-test.sh --stability-seconds 120  # P7 más corta (por defecto 600)
#   ./scripts/floci-test.sh --base-url http://IP:8080   # solo P1 y P2 contra otro despliegue (EC2)
# =============================================================================
set -uo pipefail

ONLY=""
INTEGRACION=0
STAB_SECONDS=600
EXT_BASE_URL=""

usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
  case "$1" in
    --only)              [ $# -ge 2 ] || { echo "Falta valor de --only"; exit 2; }; ONLY="${2^^}"; shift 2 ;;
    --integracion)       INTEGRACION=1; shift ;;
    --stability-seconds) [ $# -ge 2 ] || { echo "Falta valor"; exit 2; }; STAB_SECONDS="$2"; shift 2 ;;
    --base-url)          [ $# -ge 2 ] || { echo "Falta valor"; exit 2; }; EXT_BASE_URL="${2%/}"; shift 2 ;;
    -h|--help)           usage ;;
    *) echo "Opción desconocida: $1 (use --help)"; exit 2 ;;
  esac
done
case "$STAB_SECONDS" in ''|*[!0-9]*) echo "--stability-seconds debe ser un entero"; exit 2 ;; esac

# --- Rutas y estado ---------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
KUBECONFIG_FILE="${KUBECONFIG_FILE:-$REPO_ROOT/kubeconfig.floci}"
STAMP="$(date +%Y%m%d-%H%M%S)"
EVID="$REPO_ROOT/evidencias/floci/$STAMP"
PF_PORT=18088
PF_PID=""
DEPLOY="mantenimiento-api"
APP_LABEL="app=voltrix-mantenimiento"
NO_K8S=0
[ -n "$EXT_BASE_URL" ] && NO_K8S=1
DEPLOY_DIRTY=0
ORIG_DS=""
BASE=""
BODY=""; HDRS=""; CODE=""
CUR=""; LOGF=""; T_FAIL=0; T_STATE=""; T_NOTE=""
R_ID=(); R_STATE=(); R_NOTE=(); R_FILE=()

say()  { printf '%s\n' "$*" | tee -a "${LOGF:-/dev/null}"; }
die()  { printf '\033[1;31m✘ %s\033[0m\n' "$*" >&2; exit 2; }
k()    { kubectl --kubeconfig "$KUBECONFIG_FILE" "$@"; }
run()  { say "\$ $*"; "$@" 2>&1 | tee -a "${LOGF:-/dev/null}"; return "${PIPESTATUS[0]}"; }
jget() { python3 -c 'import json,sys
try:
    d=json.load(open(sys.argv[1])); print(eval(sys.argv[2],{"d":d}))
except Exception:
    print("")' "$1" "$2"; }

want() {
  if [ -n "$ONLY" ]; then case ",$ONLY," in *",$1,"*) return 0 ;; *) return 1 ;; esac; fi
  if [ "$NO_K8S" = 1 ]; then case "$1" in P1|P2) return 0 ;; *) return 1 ;; esac; fi
  if [ "$1" = "P4" ] && [ "$INTEGRACION" != 1 ]; then return 1; fi
  return 0
}

expect_code() { if [ "$CODE" = "$2" ]; then say "  ✔ $1 → HTTP $CODE"; else say "  ✘ $1 → esperado $2, obtenido $CODE"; T_FAIL=$((T_FAIL+1)); fi; }
expect_eq()   { if [ "$2" = "$3" ]; then say "  ✔ $1 → $3"; else say "  ✘ $1 → esperado '$2', obtenido '$3'"; T_FAIL=$((T_FAIL+1)); fi; }
expect_ge()   { if [ "${3:-0}" -ge "$2" ] 2>/dev/null; then say "  ✔ $1 → $3 (≥ $2)"; else say "  ✘ $1 → $3 (se esperaba ≥ $2)"; T_FAIL=$((T_FAIL+1)); fi; }
skip_test()   { T_STATE="SKIP"; T_NOTE="$1"; say "  ↷ $1"; }

http() { # http METHOD PATH [BODY]
  local method="$1" path="$2" body="${3-}"
  BODY="$EVID/.last_body"; HDRS="$EVID/.last_headers"
  local args=(-s -m 60 -o "$BODY" -D "$HDRS" -w '%{http_code}' -X "$method" -H 'X-Equipo-Consumidor: equipo-6' "$BASE$path")
  if [ -n "$body" ]; then args+=(-H 'Content-Type: application/json' -d "$body"); fi
  CODE="$(curl "${args[@]}" 2>/dev/null)" || CODE="000"
  [ -n "$CODE" ] || CODE="000"
}
keep() { cp "$BODY" "$EVID/${CUR}-$1.json" 2>/dev/null || true; }

record() { R_ID+=("$1"); R_STATE+=("$2"); R_NOTE+=("$3"); R_FILE+=("${CUR:+$CUR.log}"); }

run_test() { # run_test ID FUNCION TITULO
  local id="$1" fn="$2" title="$3"
  want "$id" || return 0
  CUR="$id"; LOGF="$EVID/$id.log"; : > "$LOGF"; T_FAIL=0; T_STATE=""; T_NOTE=""
  say ""; say "━━ $id · $title  ($(date '+%H:%M:%S'))"
  "$fn"
  if [ -z "$T_STATE" ]; then
    if [ "$T_FAIL" -eq 0 ]; then T_STATE="PASS"; else T_STATE="FAIL"; T_NOTE="${T_NOTE:-$T_FAIL verificación(es) fallida(s)}"; fi
  fi
  say "  → $id: $T_STATE ${T_NOTE:+($T_NOTE)}"
  record "$id" "$T_STATE" "$T_NOTE"
  LOGF=""
}

# --- Port-forward -----------------------------------------------------------
stop_pf() { [ -n "$PF_PID" ] && kill "$PF_PID" 2>/dev/null; PF_PID=""; sleep 1; }
start_pf() {
  stop_pf
  k port-forward "svc/mantenimiento-svc" "$PF_PORT:8080" >"$EVID/port-forward.log" 2>&1 &
  PF_PID=$!
  for _ in $(seq 1 30); do
    if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PF_PORT/health"; then BASE="http://127.0.0.1:$PF_PORT"; return 0; fi
    sleep 1
  done
  return 1
}

# --- Utilidades de Kubernetes ----------------------------------------------
ready_replicas() { local r; r="$(k get deployment "$DEPLOY" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)"; echo "${r:-0}"; }
running_pods()   { k get pods -l "$APP_LABEL" --field-selector=status.phase=Running -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true; }
restart_sum()    { k get pods -l "$APP_LABEL" -o jsonpath='{range .items[*]}{.status.containerStatuses[0].restartCount}{"\n"}{end}' 2>/dev/null | awk '{s+=$1} END{print s+0}'; }
need_k8s()       { if [ "$NO_K8S" = 1 ]; then skip_test "requiere acceso al clúster (no aplica con --base-url)"; return 1; fi; return 0; }

wait_rollout() { k rollout status "deployment/$DEPLOY" --timeout=240s 2>&1 | tee -a "${LOGF:-/dev/null}" >/dev/null; }

restore_deploy() {
  [ "$DEPLOY_DIRTY" = 1 ] || return 0
  say "Restaurando la configuración original de la API…"
  k set env "deployment/$DEPLOY" URL_INVENTARIO- >/dev/null 2>&1
  if [ -n "$ORIG_DS" ]; then k set env "deployment/$DEPLOY" "DATA_SOURCE=$ORIG_DS" >/dev/null 2>&1
  else k set env "deployment/$DEPLOY" DATA_SOURCE- >/dev/null 2>&1; fi
  wait_rollout
  DEPLOY_DIRTY=0
}

cleanup() { stop_pf; [ "$NO_K8S" = 1 ] || restore_deploy; }
trap cleanup EXIT
trap 'echo; echo "Interrumpido."; exit 130' INT TERM

# =============================================================================
# PRUEBAS
# =============================================================================
p1_endpoints() {
  http GET /health;               expect_code "GET /health" 200; keep health
  expect_eq   "health.estado"    disponible "$(jget "$BODY" "d['estado']")"
  expect_eq   "health.baseDatos" ok         "$(jget "$BODY" "d['baseDatos']")"
  if grep -qi '^x-request-id:' "$HDRS"; then say "  ✔ Respuesta incluye X-Request-Id"; else say "  ✘ Falta X-Request-Id"; T_FAIL=$((T_FAIL+1)); fi

  http GET /openapi.yaml;         expect_code "GET /openapi.yaml" 200

  http POST "/mantenimiento/generar?modo=paralelo" "$GEN_BODY"; expect_code "POST /generar (paralelo)" 200; keep generar
  local gen; gen="$(jget "$BODY" "d['generados']")"
  expect_ge "órdenes generadas" 1 "${gen:-0}"
  ORDER_ID="$(jget "$BODY" "d['ordenes'][0]['id']")"

  http GET "/mantenimiento/ordenes?limit=5"; expect_code "GET /mantenimiento/ordenes" 200; keep listar
  expect_ge "órdenes en el listado" 1 "$(jget "$BODY" "len(d['datos'])")"

  http GET "/mantenimiento/ordenes?desde=2026-11-01"; expect_code "fecha sin zona horaria" 400
  http POST "/mantenimiento/generar?workers=100" "$GEN_BODY"; expect_code "workers=100" 400
  http POST "/mantenimiento/generar?modo=raro" "$GEN_BODY";   expect_code "modo inválido" 400
  http POST "/mantenimiento/generar" '{"desde":"2026-12-01T00:00:00Z","hasta":"2026-11-01T00:00:00Z"}'
  expect_code "rango de fechas invertido" 400
  expect_eq "código de error" RANGO_FECHAS_INVALIDO "$(jget "$BODY" "d['codigo']")"
  http GET /mantenimiento/ordenes/OM-NOEXISTE-999; expect_code "orden inexistente" 404

  if [ -z "$ORDER_ID" ]; then
    say "  ✘ No hay una orden para probar PATCH"; T_FAIL=$((T_FAIL+1)); return
  fi
  http PATCH "/mantenimiento/ordenes/$ORDER_ID" '{"estado":"en_progreso"}'; expect_code "PATCH programada→en_progreso" 200
  http PATCH "/mantenimiento/ordenes/$ORDER_ID" '{"estado":"completada"}';  expect_code "PATCH en_progreso→completada" 200
  http PATCH "/mantenimiento/ordenes/$ORDER_ID" '{"estado":"en_progreso"}'; expect_code "PATCH sobre orden terminal" 409
  expect_eq "código de error" TRANSICION_INVALIDA "$(jget "$BODY" "d['codigo']")"
}

p2_secuencial_vs_paralelo() {
  http POST "/mantenimiento/generar?modo=secuencial" "$GEN_BODY"; expect_code "secuencial" 200; keep secuencial
  cp "$BODY" "$EVID/.A.json"
  http POST "/mantenimiento/generar?modo=paralelo&workers=4" "$GEN_BODY"; expect_code "paralelo (4 workers)" 200; keep paralelo
  cp "$BODY" "$EVID/.B.json"
  expect_eq "metricas.modo (A)"    secuencial "$(jget "$EVID/.A.json" "d['metricas']['modo']")"
  expect_eq "metricas.workers (A)" 1          "$(jget "$EVID/.A.json" "d['metricas']['workers']")"
  expect_eq "metricas.modo (B)"    paralelo   "$(jget "$EVID/.B.json" "d['metricas']['modo']")"
  expect_eq "metricas.workers (B)" 4          "$(jget "$EVID/.B.json" "d['metricas']['workers']")"
  if python3 - "$EVID/.A.json" "$EVID/.B.json" 2>&1 <<'PY' | tee -a "$LOGF"
import json, sys
a = json.load(open(sys.argv[1])); b = json.load(open(sys.argv[2]))
def norm(r):
    return sorted((o["activoId"], o["prioridad"], o["tipoMantenimiento"], round(o["puntajeRiesgo"], 2), o["costoEstimado"]) for o in r["ordenes"])
same = (norm(a) == norm(b) and a["activosEvaluados"] == b["activosEvaluados"]
        and a["generados"] == b["generados"] and a["costoTotalEstimado"] == b["costoTotalEstimado"])
print("  Evaluados: %s | generados: %s | costo total: %s COP" % (a["activosEvaluados"], a["generados"], a["costoTotalEstimado"]))
print("  duracionMs → secuencial: %s | paralelo: %s (informativo)" % (a["metricas"]["duracionMs"], b["metricas"]["duracionMs"]))
print("  %s Mismas órdenes (activo, prioridad, tipo, puntaje y costo) en ambos modos" % ("✔" if same else "✘"))
sys.exit(0 if same else 1)
PY
  then :; else T_FAIL=$((T_FAIL+1)); fi
  say "  Nota: con pocos activos la duración es ~0 ms; el speedup se mide con el benchmark local (cmd/benchmark)."
}

p3_replicas() {
  need_k8s || return
  expect_eq "réplicas listas al inicio" 2 "$(ready_replicas)"
  run k get pods -l "$APP_LABEL" -o wide
  local -a pods; mapfile -t pods < <(running_pods)
  if [ "${#pods[@]}" -lt 2 ]; then say "  ✘ Se necesitan 2 pods Running (hay ${#pods[@]})"; T_FAIL=$((T_FAIL+1)); return; fi
  local victim="${pods[0]}" survivor="${pods[1]}"
  say "Borrando el pod $victim (superviviente: $survivor)"
  run k delete pod "$victim" --wait=false

  local okc=0 out
  for _ in $(seq 1 10); do
    out="$(k exec "$survivor" -- wget -q -O - "http://mantenimiento-svc:8080/health" 2>/dev/null)" || true
    case "$out" in *disponible*) okc=$((okc+1)) ;; esac
    sleep 1
  done
  expect_ge "respuestas OK del servicio durante la recuperación (de 10)" 8 "$okc"

  local t0 t1 ready=0
  t0="$(date +%s)"
  for _ in $(seq 1 75); do
    if [ "$(ready_replicas)" = "2" ] && ! running_pods | grep -qx "$victim"; then ready=1; break; fi
    sleep 2
  done
  t1="$(date +%s)"
  if [ "$ready" = 1 ]; then say "  ✔ Vuelve a 2/2 réplicas listas en $((t1-t0)) s tras la prueba de servicio"; else say "  ✘ No volvió a 2/2 en 150 s"; T_FAIL=$((T_FAIL+1)); fi
  run k get pods -l "$APP_LABEL" -o wide

  if start_pf; then http GET /health; expect_code "GET /health tras la recuperación" 200
  else say "  ✘ No se pudo reabrir el port-forward"; T_FAIL=$((T_FAIL+1)); fi
}

p4_integracion() {
  need_k8s || return
  local name url code
  for name in URL_INVENTARIO URL_ALERTAS URL_REPORTES URL_PRONOSTICOS; do
    url="$(k get configmap mantenimiento-config -o jsonpath="{.data.$name}" 2>/dev/null)"
    if [ -z "$url" ]; then say "  ✘ $name vacío en el ConfigMap"; T_FAIL=$((T_FAIL+1)); continue; fi
    code="$(curl -s -m 8 -o /dev/null -w '%{http_code}' "$url/health" 2>/dev/null)" || code="000"
    if [ "$code" = "200" ]; then say "  ✔ $name ($url) /health → 200"; else say "  ✘ $name ($url) /health → $code"; T_FAIL=$((T_FAIL+1)); fi
  done
  say "Cambiando la API a DATA_SOURCE=http (se restaura al terminar)…"
  DEPLOY_DIRTY=1
  run k set env "deployment/$DEPLOY" DATA_SOURCE=http
  wait_rollout
  if ! start_pf; then say "  ✘ No se pudo abrir el port-forward"; T_FAIL=$((T_FAIL+1)); return; fi
  http POST "/mantenimiento/generar?modo=paralelo" "$GEN_BODY"; keep generar-http
  expect_code "POST /generar consumiendo a los otros equipos" 200
  if [ "$CODE" = "200" ]; then
    say "  Activos evaluados: $(jget "$BODY" "d['activosEvaluados']") | generados: $(jget "$BODY" "d['generados']")"
  else
    say "  Respuesta: $(head -c 600 "$BODY")"
  fi
  local p
  while read -r p; do
    [ -n "$p" ] && { say "--- logs de $p (últimas 15 líneas)"; k logs "$p" --tail=15 2>&1 | tee -a "$LOGF" >/dev/null; }
  done < <(running_pods)
  say "  Nota: la evidencia oficial de consumo son los logs del PROVEEDOR (equipos 1, 3, 4 y 5) mostrando 'equipo-6'."
  restore_deploy
  start_pf >/dev/null
}

p5_balanceo() {
  need_k8s || return
  local -a pods; mapfile -t pods < <(running_pods)
  if [ "${#pods[@]}" -lt 2 ]; then say "  ✘ Se necesitan 2 pods Running"; T_FAIL=$((T_FAIL+1)); return; fi
  local marker="PL-LB-$RANDOM$RANDOM" total=0 n p
  say "Enviando 100 peticiones desde dentro del clúster (marca: $marker)"
  k exec "${pods[0]}" -- sh -c "i=0; while [ \$i -lt 100 ]; do wget -q -O /dev/null 'http://mantenimiento-svc:8080/mantenimiento/ordenes?limit=1&plantaId=$marker'; i=\$((i+1)); done" >>"$LOGF" 2>&1
  for p in "${pods[@]}"; do
    n="$(k logs "$p" --since=15m 2>/dev/null | grep -c "$marker")" || n=0
    n="${n:-0}"
    say "  $p recibió $n peticiones"
    expect_ge "tráfico recibido por $p" 10 "$n"
    total=$((total+n))
  done
  expect_ge "peticiones registradas en total (de 100)" 95 "$total"
}

burst() { # burst N archivo_salida
  local n="$1" out="$2"; : > "$out"
  seq 1 "$n" | xargs -P "$n" -I{} curl -s -m 90 -o /dev/null -w '%{http_code} %{time_total}\n' \
    -X POST -H 'Content-Type: application/json' -H 'X-Equipo-Consumidor: equipo-6' \
    -d "$GEN_BODY" "$BASE/mantenimiento/generar?modo=paralelo" >> "$out" 2>/dev/null
}

p6_carga() {
  need_k8s || return
  if ! start_pf; then say "  ✘ port-forward no disponible"; T_FAIL=$((T_FAIL+1)); return; fi
  local n f
  say "Parte A — carga con datos simulados (se aceptan solo 200 y 429)"
  for n in 10 25 50; do
    f="$EVID/P6-carga-$n.txt"
    burst "$n" "$f"
    if python3 - "$f" "$n" 2>&1 <<'PY' | tee -a "$LOGF"
import sys, collections
rows = [l.split() for l in open(sys.argv[1]) if l.strip()]
codes = collections.Counter(r[0] for r in rows)
times = sorted(float(r[1]) for r in rows)
def pct(p): return times[min(len(times) - 1, int(round(p * (len(times) - 1))))] if times else 0
bad = {c: v for c, v in codes.items() if c not in ("200", "429")}
print("  %s peticiones simultáneas → %s | p50 %.0f ms | p95 %.0f ms | %s" % (
    sys.argv[2], dict(codes), pct(.5) * 1000, pct(.95) * 1000,
    "sin errores inesperados" if not bad else "CÓDIGOS INESPERADOS: %s" % bad))
sys.exit(0 if not bad and len(rows) == int(sys.argv[2]) else 1)
PY
    then say "  ✔ N=$n sin caídas"; else say "  ✘ N=$n con errores inesperados"; T_FAIL=$((T_FAIL+1)); fi
  done

  say ""; say "Parte B — dependencia caída: Inventario apunta a una IP sin respuesta"
  ORIG_DS="$(k get deployment "$DEPLOY" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="DATA_SOURCE")].value}' 2>/dev/null)"
  DEPLOY_DIRTY=1
  run k set env "deployment/$DEPLOY" DATA_SOURCE=http URL_INVENTARIO=http://10.255.255.1:8080
  wait_rollout
  if ! start_pf; then say "  ✘ port-forward no disponible"; T_FAIL=$((T_FAIL+1)); restore_deploy; return; fi
  local pids=() i c429=0 c502=0 other=0 code
  for i in 1 2 3 4 5 6; do
    curl -s -m 60 -o /dev/null -D "$EVID/P6b-headers-$i.txt" -w '%{http_code}' \
      -X POST -H 'Content-Type: application/json' -H 'X-Equipo-Consumidor: equipo-6' \
      -d "$GEN_BODY" "$BASE/mantenimiento/generar?modo=paralelo" > "$EVID/P6b-code-$i.txt" 2>/dev/null &
    pids+=("$!")
  done
  wait "${pids[@]}"
  for i in 1 2 3 4 5 6; do
    code="$(cat "$EVID/P6b-code-$i.txt" 2>/dev/null)"
    case "$code" in 429) c429=$((c429+1)) ;; 502) c502=$((c502+1)) ;; *) other=$((other+1)) ;; esac
  done
  say "  Resultados de 6 peticiones simultáneas: 429=$c429, 502=$c502, otros=$other"
  expect_eq "códigos distintos de 429/502" 0 "$other"
  expect_ge "respuestas 502 (dependencia fallida)" 1 "$c502"
  if [ "$c429" -ge 1 ]; then
    say "  ✔ Hubo $c429 respuestas 429 (semáforo de admisión)"
    if grep -il '^retry-after:' "$EVID"/P6b-headers-*.txt >/dev/null 2>&1; then say "  ✔ El 429 incluye Retry-After"
    else say "  ✘ El 429 no incluye Retry-After"; T_FAIL=$((T_FAIL+1)); fi
  else
    T_NOTE="no se observó 429: la dependencia falló demasiado rápido para saturar el semáforo"
    say "  ! $T_NOTE"
    [ "$T_FAIL" -eq 0 ] && T_STATE="WARN"
  fi
  restore_deploy
  start_pf >/dev/null
}

p7_estabilidad() {
  need_k8s || return
  if ! start_pf; then say "  ✘ port-forward no disponible"; T_FAIL=$((T_FAIL+1)); return; fi
  local before after end i=0 total=0 bad=0 last_report
  declare -A tally=()
  before="$(restart_sum)"
  say "Carga baja durante ${STAB_SECONDS} s (1 petición cada ~2 s; un POST /generar cada 5). Reinicios iniciales: $before"
  k top pods > "$EVID/P7-top-inicio.txt" 2>&1 || true
  end=$(( $(date +%s) + STAB_SECONDS )); last_report=$(date +%s)
  while [ "$(date +%s)" -lt "$end" ]; do
    i=$((i+1))
    case $((i % 5)) in
      0)   http POST "/mantenimiento/generar?modo=paralelo" "$GEN_BODY" ;;
      1|3) http GET /health ;;
      *)   http GET "/mantenimiento/ordenes?limit=5" ;;
    esac
    if [ "$CODE" = "000" ]; then start_pf >/dev/null; http GET /health; fi
    tally[$CODE]=$(( ${tally[$CODE]:-0} + 1 ))
    total=$((total+1))
    [ "$CODE" = "200" ] || bad=$((bad+1))
    if [ $(( $(date +%s) - last_report )) -ge 60 ]; then
      say "  … $total peticiones, $bad con error ($(date '+%H:%M:%S'))"; last_report=$(date +%s)
    fi
    sleep 2
  done
  after="$(restart_sum)"
  k top pods > "$EVID/P7-top-final.txt" 2>&1 || true
  local summary=""; for c in "${!tally[@]}"; do summary="$summary $c=${tally[$c]}"; done
  say "  Códigos:$summary"
  expect_eq "peticiones con código distinto de 200" 0 "$bad"
  expect_eq "reinicios de pods durante la prueba" "$before" "$after"
  expect_eq "réplicas listas al final" 2 "$(ready_replicas)"
  run k get pods -l "$APP_LABEL" -o wide
}

# =============================================================================
# PRINCIPAL
# =============================================================================
command -v curl >/dev/null 2>&1    || die "Falta curl."
command -v python3 >/dev/null 2>&1 || die "Falta python3 (sudo apt install python3)."
mkdir -p "$EVID"

NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
GEN_BODY="{\"desde\":\"2026-11-01T00:00:00-05:00\",\"hasta\":\"$NOW_UTC\",\"umbralRiesgo\":50}"
ORDER_ID=""

if [ "$NO_K8S" = 1 ]; then
  BASE="$EXT_BASE_URL"
  echo "Modo --base-url: solo P1 y P2 contra $BASE"
else
  command -v kubectl >/dev/null 2>&1 || die "Falta kubectl."
  [ -s "$KUBECONFIG_FILE" ] || die "No existe $KUBECONFIG_FILE. Ejecute primero ./scripts/floci-up.sh"
  k get nodes >/dev/null 2>&1 || die "El clúster no responde. ¿Está Floci arriba? (./scripts/floci-up.sh)"
  if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PF_PORT/health"; then
    die "El puerto $PF_PORT ya está en uso. Cierre el proceso que lo usa y reintente."
  fi
  ORIG_DS="$(k get deployment "$DEPLOY" -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="DATA_SOURCE")].value}' 2>/dev/null)"
  start_pf || die "No se pudo abrir el port-forward a mantenimiento-svc."
fi

{
  echo "Fecha: $(date '+%Y-%m-%d %H:%M:%S %z')"
  echo "Equipo local: $(uname -sr) | núcleos: $(nproc 2>/dev/null || echo '?') | RAM: $(free -m 2>/dev/null | awk '/^Mem:/{print $2" MiB"}')"
  echo "Destino: ${EXT_BASE_URL:-Floci EKS (port-forward a mantenimiento-svc)}"
  if [ "$NO_K8S" = 0 ]; then
    echo "DATA_SOURCE efectivo: ${ORIG_DS:-ConfigMap}"
    k get nodes -o wide 2>&1
    k get deployments,pods,svc -o wide 2>&1
  fi
} > "$EVID/entorno.txt"

echo "Evidencia en: $EVID"

run_test P1 p1_endpoints               "Endpoints y códigos de error"
run_test P2 p2_secuencial_vs_paralelo  "Secuencial vs. paralelo (equivalencia de resultados)"
run_test P3 p3_replicas                "Réplicas y recuperación ante la caída de un pod"
run_test P5 p5_balanceo                "Balanceo de carga entre réplicas"
run_test P6 p6_carga                   "Carga y dependencia caída (200/429/502)"
run_test P7 p7_estabilidad             "Estabilidad con carga baja sostenida"
run_test P4 p4_integracion             "Integración con otros equipos (modo http)"

# --- Resumen ---------------------------------------------------------------
{
  echo "# Resumen de pruebas — $(date '+%Y-%m-%d %H:%M')"
  echo
  echo "| ID | Resultado | Detalle | Evidencia |"
  echo "|---|---|---|---|"
  for idx in "${!R_ID[@]}"; do
    echo "| ${R_ID[$idx]} | ${R_STATE[$idx]} | ${R_NOTE[$idx]:--} | evidencias/floci/$STAMP/${R_FILE[$idx]} |"
  done
} > "$EVID/RESUMEN.md"

echo; echo "════════ RESUMEN ════════"
FAILS=0
for idx in "${!R_ID[@]}"; do
  printf '  %-3s %-5s %s\n' "${R_ID[$idx]}" "${R_STATE[$idx]}" "${R_NOTE[$idx]}"
  [ "${R_STATE[$idx]}" = "FAIL" ] && FAILS=$((FAILS+1))
done
echo "Evidencia: $EVID  (RESUMEN.md, entorno.txt y un .log por prueba)"
[ "$FAILS" -eq 0 ] || { echo "Hay $FAILS prueba(s) fallida(s)."; exit 1; }
exit 0