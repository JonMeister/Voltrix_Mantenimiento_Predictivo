# Guía de scripts de Floci

Ejecuta los comandos desde la raíz del repositorio. Los scripts automatizan el clúster Floci EKS de desarrollo; no crean recursos en AWS real.

## Requisitos

- **Linux/WSL:** Bash, Docker con `/var/run/docker.sock` accesible, Terraform, `kubectl`, `curl` y Python 3.
- **Windows:** PowerShell 5.1+, Docker Desktop en modo de contenedores Linux, `docker`, Terraform, `kubectl` y `curl.exe` disponibles en `PATH`.

## Despliegue: `floci-up`

| Linux/WSL | Windows PowerShell | Acción |
|---|---|---|
| `./scripts/floci-up.sh` | `.\scripts\floci-up.ps1` | Inicia Floci, crea el clúster emulado y despliega la API y PostgreSQL en modo `mock`. |
| `./scripts/floci-up.sh --mode http` | `.\scripts\floci-up.ps1 -Mode http` | Usa el modo HTTP definido por la configuración para consumir a los otros equipos. |
| `./scripts/floci-up.sh --destroy` | `.\scripts\floci-up.ps1 -Destroy` | Elimina los recursos Kubernetes y destruye el clúster emulado; conserva el contenedor Floci. |
| `./scripts/floci-up.sh --destroy --remove-floci` | `.\scripts\floci-up.ps1 -Destroy -RemoveFloci` | Además elimina Floci, los contenedores del clúster y el estado local de Terraform. |

El despliegue puede volver a ejecutarse para aplicar cambios. El script crea `kubeconfig.floci` y `k8s/secret.yaml` si no existen.

## Pruebas: `floci-test`

Sin opciones, ejecuta P1, P2, P3, P5, P6 y P7. P4 es opcional porque requiere que los servicios de los otros equipos estén disponibles.

| Prueba | Qué comprueba |
|---|---|
| **P1 — Endpoints y errores** | Salud, OpenAPI, generación y listado de órdenes, validaciones de entrada, error 404 y transiciones de estado. |
| **P2 — Secuencial/paralelo** | Compara los resultados de ambos modos y verifica las métricas de modo y número de workers. |
| **P3 — Réplicas y recuperación** | Elimina un pod de la API, comprueba el servicio y espera que el despliegue vuelva a tener dos réplicas listas. |
| **P4 — Integración** | Verifica `/health` de los servicios configurados y prueba la API en modo HTTP. Solo se ejecuta con `--integracion` / `-Integration`. |
| **P5 — Balanceo** | Envía 100 solicitudes dentro del clúster y comprueba que las reciban las réplicas de la API. |
| **P6 — Carga y fallo de dependencia** | Envía ráfagas de 10, 25 y 50 solicitudes; después prueba la respuesta ante una dependencia caída. |
| **P7 — Estabilidad** | Mantiene carga baja y verifica respuestas HTTP 200, reinicios y réplicas al final. Dura 600 segundos por defecto. |

### Opciones frecuentes

```bash
./scripts/floci-test.sh --only P1,P2
./scripts/floci-test.sh --integracion
./scripts/floci-test.sh --stability-seconds 120
./scripts/floci-test.sh --base-url http://IP:8080
```

```powershell
.\scripts\floci-test.ps1 -Only 'P1,P2'
.\scripts\floci-test.ps1 -Integration
.\scripts\floci-test.ps1 -StabilitySeconds 120
.\scripts\floci-test.ps1 -BaseUrl http://IP:8080
```

`--base-url` / `-BaseUrl` prueba un despliegue externo y limita la ejecución a P1 y P2. P1 crea y actualiza órdenes de prueba. P3 elimina un pod y P6 cambia temporalmente variables del deployment; el script restaura la configuración al terminar. Ejecuta las pruebas contra un entorno de desarrollo.

Los logs, respuestas y el resumen se guardan en `evidencias/floci/<fecha>/`.
