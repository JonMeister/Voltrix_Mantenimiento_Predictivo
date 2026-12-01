package workerpool

import (
	"fmt"
	"hash/fnv"
	"math"
	"strings"
	"sync"
	"time"

	"github.com/JonMeister/Voltrix_Mantenimiento_Predictivo/internal/domain"
	"github.com/google/uuid"
)

// SnapshotInsumos agrupa los datos de entrada de solo lectura (inmutables) para
// que los workers concurrentes evalúen sublotes sin locks ni condiciones de carrera.
type SnapshotInsumos struct {
	Activos     []domain.ActivoInsumo
	Alertas     map[string]domain.ResumenAlertasActivo
	Reportes    map[string]domain.HistoricoGeneracionActivo
	Pronosticos map[string]domain.PronosticoPlantaInsumo
}

type EvalParams struct {
	Modo         string // "secuencial" | "paralelo"
	Workers      int
	TamanoLote   int
	UmbralRiesgo float64
	Now          time.Time
}

type EvalResult struct {
	Ordenes    []domain.OrdenMantenimiento
	DuracionMs int64
	DuracionNs int64
	Workers    int
	Modo       string
}

type batchJob struct {
	idx     int
	activos []domain.ActivoInsumo
}

type batchResult struct {
	idx     int
	ordenes []domain.OrdenMantenimiento
}

// EvaluarLotes ejecuta la evaluación predictiva de activos en dos modos comparables:
//   - "secuencial": línea base en 1 goroutine (W=1).
//   - "paralelo": descomposición por lotes con Worker Pool en Go (canales jobs/results + sync.WaitGroup).
//
// Ambos modos son determinísticos y producen exactamente los mismos puntajes, prioridades y costos
// en el mismo orden de activos.
func EvaluarLotes(snap SnapshotInsumos, params EvalParams) EvalResult {
	start := time.Now()
	if len(snap.Activos) == 0 {
		modo := params.Modo
		if modo != "secuencial" {
			modo = "paralelo"
		}
		return EvalResult{
			Ordenes:    []domain.OrdenMantenimiento{},
			DuracionMs: 0,
			DuracionNs: 0,
			Workers:    1,
			Modo:       modo,
		}
	}

	// Línea base secuencial (W = 1)
	if params.Modo == "secuencial" || params.Workers <= 1 {
		ordenes := evaluarSublote(snap, snap.Activos, params.UmbralRiesgo, params.Now)
		elapsed := time.Since(start)
		return EvalResult{
			Ordenes:    ordenes,
			DuracionMs: elapsed.Milliseconds(),
			DuracionNs: elapsed.Nanoseconds(),
			Workers:    1,
			Modo:       "secuencial",
		}
	}

	// Versión paralela: descomposición de datos por lotes + Worker Pool
	workers := params.Workers
	if workers > 64 {
		workers = 64
	}

	batchSize := params.TamanoLote
	if batchSize <= 0 {
		// 4 sublotes por worker para balanceo dinámico de carga (acotado entre 1 y 64)
		batchSize = (len(snap.Activos) + (workers*4 - 1)) / (workers * 4)
		if batchSize < 1 {
			batchSize = 1
		}
		if batchSize > 64 {
			batchSize = 64
		}
	}

	numBatches := (len(snap.Activos) + batchSize - 1) / batchSize
	if workers > numBatches {
		workers = numBatches
	}

	jobs := make(chan batchJob, numBatches)
	results := make(chan batchResult, numBatches)

	var wg sync.WaitGroup
	wg.Add(workers)
	for w := 0; w < workers; w++ {
		go func() {
			defer wg.Done()
			for job := range jobs {
				parciales := evaluarSublote(snap, job.activos, params.UmbralRiesgo, params.Now)
				results <- batchResult{idx: job.idx, ordenes: parciales}
			}
		}()
	}

	for b := 0; b < numBatches; b++ {
		lo := b * batchSize
		hi := lo + batchSize
		if hi > len(snap.Activos) {
			hi = len(snap.Activos)
		}
		jobs <- batchJob{idx: b, activos: snap.Activos[lo:hi]}
	}
	close(jobs)

	go func() {
		wg.Wait()
		close(results)
	}()

	// Consolidación determinística preservando el orden original de lotes
	ordered := make([][]domain.OrdenMantenimiento, numBatches)
	totalOrders := 0
	for res := range results {
		ordered[res.idx] = res.ordenes
		totalOrders += len(res.ordenes)
	}

	merged := make([]domain.OrdenMantenimiento, 0, totalOrders)
	for _, chunk := range ordered {
		merged = append(merged, chunk...)
	}

	elapsed := time.Since(start)
	return EvalResult{
		Ordenes:    merged,
		DuracionMs: elapsed.Milliseconds(),
		DuracionNs: elapsed.Nanoseconds(),
		Workers:    workers,
		Modo:       "paralelo",
	}
}

func evaluarSublote(snap SnapshotInsumos, activos []domain.ActivoInsumo, umbral float64, now time.Time) []domain.OrdenMantenimiento {
	out := make([]domain.OrdenMantenimiento, 0)
	bogotaLoc := time.FixedZone("COT", -5*3600)

	for _, activo := range activos {
		if activo.EstadoOperativo == "en_mantenimiento" {
			continue
		}

		sEstado := scoreEstado(activo.EstadoOperativo)

		alerta := snap.Alertas[activo.ID]
		if alerta.AlertasActivas == 0 {
			alerta = snap.Alertas[activo.PlantaID]
		}
		sAlertas := math.Min(100, float64(alerta.AlertasActivas*10+alerta.AlertasCriticas*25))

		rep, hasRep := snap.Reportes[activo.ID]
		if !hasRep {
			rep, hasRep = snap.Reportes[activo.PlantaID]
		}
		eficienciaPct := 90.0
		pendientePenal := 0.0
		if hasRep {
			eficienciaPct = rep.EficienciaPct
			slope := linearSlope(rep.SerieKwh)
			if slope < 0 {
				pendientePenal = math.Min(30, math.Abs(slope)*3.0)
			}
		}
		sEficiencia := clamp((100.0-eficienciaPct)*1.5+pendientePenal, 0, 100)

		pron := snap.Pronosticos[activo.PlantaID]
		sPronostico := 0.0
		if pron.DesviacionEsperadaPct < 0 {
			sPronostico = math.Min(100, math.Abs(pron.DesviacionEsperadaPct)*2.5)
		}

		puntajeBase := math.Min(100, 0.35*sEstado+0.25*sAlertas+0.25*sEficiencia+0.15*sPronostico)

		// Simulación predictiva determinística de confiabilidad Weibull (Monte Carlo por activo)
		riesgoWeibull := simularRiesgoWeibull(activo.ID, puntajeBase, eficienciaPct, pron.DesviacionEsperadaPct)
		puntaje := math.Min(100, 0.85*puntajeBase+0.15*riesgoWeibull)
		puntaje = math.Round(puntaje*100) / 100

		if puntaje < umbral {
			continue
		}

		prioridad, tipoMant, factor, diasPlazo := clasificar(puntaje)
		costo := math.Round(costoBaseCOP(activo.TipoActivo) * factor)
		motivo := construirMotivo(activo.EstadoOperativo, alerta, eficienciaPct, pron.DesviacionEsperadaPct)

		shortUUID := strings.ToUpper(strings.ReplaceAll(uuid.New().String(), "-", "")[:8])
		ordenID := fmt.Sprintf("OM-%s-%s", now.UTC().Format("20060102"), shortUUID)

		out = append(out, domain.OrdenMantenimiento{
			ID:                ordenID,
			PlantaID:          activo.PlantaID,
			ActivoID:          activo.ID,
			TipoActivo:        activo.TipoActivo,
			TipoMantenimiento: tipoMant,
			Prioridad:         prioridad,
			Estado:            "programada",
			PuntajeRiesgo:     puntaje,
			Motivo:            motivo,
			CostoEstimado:     costo,
			Moneda:            "COP",
			FechaProgramada:   now.In(bogotaLoc).AddDate(0, 0, diasPlazo).Format(time.RFC3339),
			GeneradoEn:        now.UTC().Format(time.RFC3339),
			FactoresEvaluados: &domain.FactoresEvaluados{
				EstadoActivo:            activo.EstadoOperativo,
				AlertasActivas:          alerta.AlertasActivas,
				AlertasCriticas:         alerta.AlertasCriticas,
				EficienciaHistoricaPct:  math.Round(eficienciaPct*10) / 10,
				DesviacionPronosticoPct: math.Round(pron.DesviacionEsperadaPct*10) / 10,
			},
		})
	}
	return out
}

// simularRiesgoWeibull ejecuta una simulación Monte Carlo determinística (250 escenarios)
// basada en confiabilidad Weibull para estimar la probabilidad de falla a 30 días (0-100).
// La semilla deriva únicamente del activoID para garantizar resultados idénticos entre
// la ejecución secuencial y la paralela.
func simularRiesgoWeibull(activoID string, puntajeBase, eficienciaPct, devPron float64) float64 {
	const escenarios = 250
	h := fnv.New64a()
	_, _ = h.Write([]byte(activoID))
	state := h.Sum64()
	if state == 0 {
		state = 0x9e3779b97f4a7c15
	}

	// Parámetro de forma k (desgaste creciente > 1) y escala eta (días medios hasta falla)
	k := 1.45 + (100.0-clamp(eficienciaPct, 10, 100))*0.012
	stress := clamp(puntajeBase/100.0, 0.05, 1.0)
	if devPron < 0 {
		stress = clamp(stress+math.Abs(devPron)/200.0, 0.05, 1.25)
	}
	eta := 240.0 / (0.35 + stress*3.2)

	var accumProb float64
	for i := 0; i < escenarios; i++ {
		// PRNG xorshift64* determinístico sin estado global compartido
		state ^= state >> 12
		state ^= state << 25
		state ^= state >> 27
		u := float64((state*2685821657736338717)>>11) / float64(1<<53)
		if u < 1e-6 {
			u = 1e-6
		}
		if u > 1.0-1e-6 {
			u = 1.0 - 1e-6
		}

		// Perturbación operativa en el horizonte de 30 días y función de riesgo Weibull: F(t) = 1 - exp(-(t/eta)^k)
		tHorizonte := 30.0 * (0.75 + 0.5*u)
		ratio := tHorizonte / (eta * (0.85 + 0.3*(1.0-u)))
		cdf := 1.0 - math.Exp(-math.Pow(ratio, k))
		accumProb += cdf
	}
	return clamp((accumProb/float64(escenarios))*100.0, 0, 100)
}

func scoreEstado(estado string) float64 {
	switch strings.ToLower(estado) {
	case "falla", "fuera_de_servicio":
		return 100
	case "degradado":
		return 65
	default:
		return 10
	}
}

func clasificar(puntaje float64) (prioridad, tipo string, factor float64, diasPlazo int) {
	switch {
	case puntaje >= 85:
		return "critica", "correctivo", 1.60, 1
	case puntaje >= 75:
		return "alta", "predictivo", 1.25, 3
	case puntaje >= 65:
		return "media", "predictivo", 1.15, 5
	default:
		return "baja", "preventivo", 1.00, 10
	}
}

func costoBaseCOP(tipoActivo string) float64 {
	switch tipoActivo {
	case "turbina_eolica":
		return 650000
	case "banco_baterias":
		return 530000
	default:
		return 360000
	}
}

func linearSlope(series []float64) float64 {
	n := float64(len(series))
	if n < 2 {
		return 0
	}
	var sumX, sumY, sumXY, sumX2 float64
	for i, y := range series {
		x := float64(i)
		sumX += x
		sumY += y
		sumXY += x * y
		sumX2 += x * x
	}
	denom := n*sumX2 - sumX*sumX
	if denom == 0 {
		return 0
	}
	return (n*sumXY - sumX*sumY) / denom
}

func construirMotivo(estado string, alerta domain.ResumenAlertasActivo, eficienciaPct, devPron float64) string {
	var parts []string
	if estado == "fuera_de_servicio" || estado == "falla" {
		parts = append(parts, "activo en estado "+estado)
	} else if estado == "degradado" {
		parts = append(parts, "estado operativo degradado")
	}
	if alerta.AlertasCriticas > 0 {
		parts = append(parts, fmt.Sprintf("%d alertas críticas activas", alerta.AlertasCriticas))
	} else if alerta.AlertasActivas > 0 {
		parts = append(parts, fmt.Sprintf("%d alertas activas", alerta.AlertasActivas))
	}
	if eficienciaPct < 85 {
		parts = append(parts, fmt.Sprintf("caída de eficiencia histórica (%.1f%%)", eficienciaPct))
	}
	if devPron < -10 {
		parts = append(parts, fmt.Sprintf("desviación proyectada de %.1f%%", devPron))
	}
	if len(parts) == 0 {
		return "Umbral de riesgo superado en evaluación predictiva programada."
	}
	msg := strings.Join(parts, ", ")
	return strings.ToUpper(msg[:1]) + msg[1:] + "."
}

func clamp(v, minV, maxV float64) float64 {
	if v < minV {
		return minV
	}
	if v > maxV {
		return maxV
	}
	return v
}
