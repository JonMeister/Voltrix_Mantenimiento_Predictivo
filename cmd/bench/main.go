package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"flag"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/JonMeister/Voltrix_Mantenimiento_Predictivo/internal/domain"
	"github.com/JonMeister/Voltrix_Mantenimiento_Predictivo/internal/workerpool"
)

type HardwareInfo struct {
	CPUModel      string  `json:"cpuModel"`
	PhysicalCores int     `json:"physicalCores"`
	LogicalCPUs   int     `json:"logicalCpus"`
	GoMaxProcs    int     `json:"gomaxprocs"`
	RAMTotalGiB   float64 `json:"ramTotalGiB"`
	OS            string  `json:"os"`
	Arch          string  `json:"arch"`
	Kernel        string  `json:"kernel"`
	GoVersion     string  `json:"goVersion"`
}

type BenchRow struct {
	Activos            int     `json:"activos"`
	Modo               string  `json:"modo"`
	Workers            int     `json:"workers"`
	NumLotes           int     `json:"numLotes"`
	TamanoLote         int     `json:"tamanoLote"`
	Repeticiones       int     `json:"repeticiones"`
	MedianaMs          float64 `json:"medianaMs"`
	DesvEstMs          float64 `json:"desvEstMs"`
	MinMs              float64 `json:"minMs"`
	MaxMs              float64 `json:"maxMs"`
	Speedup            float64 `json:"speedup"`
	EficienciaPct      float64 `json:"eficienciaPct"`
	ComputeMaxMs       float64 `json:"computeMaxMs"`
	ComputeAvgMs       float64 `json:"computeAvgMs"`
	MergeMs            float64 `json:"mergeMs"`
	OverheadMs         float64 `json:"overheadMs"`
	OverheadYMergePct  float64 `json:"overheadYMergePct"`
	OrdenesGeneradas   int     `json:"ordenesGeneradas"`
	EquivalenciaExacta bool    `json:"equivalenciaExacta"`
}

type BenchReport struct {
	GeneradoEnUTC string       `json:"generadoEnUtc"`
	Version       string       `json:"version"`
	Hardware      HardwareInfo `json:"hardware"`
	Tamanos       []int        `json:"tamanos"`
	Workers       []int        `json:"workers"`
	Repeticiones  int          `json:"repeticiones"`
	Metodologia   string       `json:"metodologia"`
	Resultados    []BenchRow   `json:"resultados"`
}

func detectHardware() HardwareInfo {
	hw := HardwareInfo{
		CPUModel:    "desconocido",
		LogicalCPUs: runtime.NumCPU(),
		GoMaxProcs:  runtime.GOMAXPROCS(0),
		OS:          runtime.GOOS,
		Arch:        runtime.GOARCH,
		GoVersion:   runtime.Version(),
	}

	if f, err := os.Open("/proc/cpuinfo"); err == nil {
		defer f.Close()
		scanner := bufio.NewScanner(f)
		physID := ""
		coreID := ""
		coresSet := make(map[string]struct{})
		cpuCoresFallback := 0

		for scanner.Scan() {
			line := scanner.Text()
			if strings.TrimSpace(line) == "" {
				if physID != "" && coreID != "" {
					coresSet[physID+":"+coreID] = struct{}{}
				}
				physID, coreID = "", ""
				continue
			}
			parts := strings.SplitN(line, ":", 2)
			if len(parts) != 2 {
				continue
			}
			k := strings.TrimSpace(parts[0])
			v := strings.TrimSpace(parts[1])
			switch k {
			case "model name":
				if hw.CPUModel == "desconocido" && v != "" {
					hw.CPUModel = v
				}
			case "physical id":
				physID = v
			case "core id":
				coreID = v
			case "cpu cores":
				if n, err := strconv.Atoi(v); err == nil && n > cpuCoresFallback {
					cpuCoresFallback = n
				}
			}
		}
		if physID != "" && coreID != "" {
			coresSet[physID+":"+coreID] = struct{}{}
		}
		if len(coresSet) > 0 {
			hw.PhysicalCores = len(coresSet)
		} else if cpuCoresFallback > 0 {
			hw.PhysicalCores = cpuCoresFallback
		}
	}

	if f, err := os.Open("/proc/meminfo"); err == nil {
		defer f.Close()
		scanner := bufio.NewScanner(f)
		for scanner.Scan() {
			line := scanner.Text()
			if strings.HasPrefix(line, "MemTotal:") {
				fields := strings.Fields(line)
				if len(fields) >= 2 {
					if kb, err := strconv.ParseFloat(fields[1], 64); err == nil {
						hw.RAMTotalGiB = math.Round((kb/(1024*1024))*10) / 10
					}
				}
				break
			}
		}
	}

	if b, err := os.ReadFile("/proc/sys/kernel/osrelease"); err == nil {
		hw.Kernel = strings.TrimSpace(string(b))
	}

	return hw
}

// buildSnapshot genera un conjunto determinístico (sin aleatoriedad) de activos, alertas,
// series diarias de 30 días y pronósticos, idéntico entre todas las repeticiones y modos.
func buildSnapshot(n int) workerpool.SnapshotInsumos {
	activos := make([]domain.ActivoInsumo, n)
	alertas := make(map[string]domain.ResumenAlertasActivo, n/3+1)
	reportes := make(map[string]domain.HistoricoGeneracionActivo, n)
	pronosticos := make(map[string]domain.PronosticoPlantaInsumo, 25)

	tipos := []string{"panel_solar", "turbina_eolica", "banco_baterias"}
	estados := []string{"operativo", "operativo", "fuera_de_servicio", "operativo", "en_mantenimiento"}

	for p := 1; p <= 25; p++ {
		pid := fmt.Sprintf("PL-%03d", p)
		pronosticos[pid] = domain.PronosticoPlantaInsumo{
			PlantaID:              pid,
			DesviacionEsperadaPct: -float64((p * 9) % 35),
			PromedioProyectadoKwh: 32.0 + float64(p),
		}
	}

	for i := 0; i < n; i++ {
		pid := fmt.Sprintf("PL-%03d", (i%25)+1)
		aid := fmt.Sprintf("%s-ACT-%05d", pid, i+1)
		activos[i] = domain.ActivoInsumo{
			ID:                 aid,
			PlantaID:           pid,
			TipoActivo:         tipos[i%len(tipos)],
			EstadoOperativo:    estados[i%len(estados)],
			CapacidadNominalKw: 15.0 + float64(i%60),
		}
		if i%3 == 0 {
			alertas[aid] = domain.ResumenAlertasActivo{
				AlertasActivas:  (i % 5) + 1,
				AlertasCriticas: i % 3,
				UltimaCondicion: "caida_potencia",
			}
		}
		eff := 95.0 - float64((i*13)%45)
		// Serie histórica diaria de 30 días (rango mensual real de Reportes)
		serie := make([]float64, 30)
		for d := 0; d < 30; d++ {
			serie[d] = eff + 10.0 - float64(d)*0.45
		}
		reportes[aid] = domain.HistoricoGeneracionActivo{
			EficienciaPct: eff,
			SerieKwh:      serie,
		}
	}

	return workerpool.SnapshotInsumos{
		Activos:     activos,
		Alertas:     alertas,
		Reportes:    reportes,
		Pronosticos: pronosticos,
	}
}

func verifyEquivalent(baseline, candidate []domain.OrdenMantenimiento) error {
	if len(baseline) != len(candidate) {
		return fmt.Errorf("cantidad distinta de órdenes: seq=%d vs cand=%d", len(baseline), len(candidate))
	}
	for i := range baseline {
		a, b := baseline[i], candidate[i]
		if a.ActivoID != b.ActivoID ||
			a.PlantaID != b.PlantaID ||
			a.TipoActivo != b.TipoActivo ||
			a.TipoMantenimiento != b.TipoMantenimiento ||
			a.Prioridad != b.Prioridad ||
			a.Estado != b.Estado ||
			a.PuntajeRiesgo != b.PuntajeRiesgo ||
			a.CostoEstimado != b.CostoEstimado ||
			a.Motivo != b.Motivo ||
			a.FechaProgramada != b.FechaProgramada {
			return fmt.Errorf("diferencia en índice %d: seq=%+v vs cand=%+v", i, a, b)
		}
	}
	return nil
}

func stddevMs(valsNs []int64) float64 {
	if len(valsNs) <= 1 {
		return 0
	}
	var sum float64
	for _, v := range valsNs {
		sum += float64(v) / 1e6
	}
	mean := sum / float64(len(valsNs))
	var sq float64
	for _, v := range valsNs {
		d := float64(v)/1e6 - mean
		sq += d * d
	}
	return math.Sqrt(sq / float64(len(valsNs)-1))
}

func minMaxMs(valsNs []int64) (float64, float64) {
	if len(valsNs) == 0 {
		return 0, 0
	}
	mn, mx := valsNs[0], valsNs[0]
	for _, v := range valsNs[1:] {
		if v < mn {
			mn = v
		}
		if v > mx {
			mx = v
		}
	}
	return float64(mn) / 1e6, float64(mx) / 1e6
}

func parseInts(csv string) []int {
	parts := strings.Split(csv, ",")
	out := make([]int, 0, len(parts))
	for _, p := range parts {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		v, err := strconv.Atoi(p)
		if err == nil && v > 0 {
			out = append(out, v)
		}
	}
	return out
}

func roundTo(v float64, decimals int) float64 {
	p := math.Pow(10, float64(decimals))
	return math.Round(v*p) / p
}

type runSample struct {
	durNs        int64
	computeMaxNs int64
	computeAvgNs int64
	mergeNs      int64
	overheadNs   int64
}

func runConfig(snap workerpool.SnapshotInsumos, modo string, w, reps int, now time.Time) (BenchRow, float64, []domain.OrdenMantenimiento) {
	// Warmup tras limpiar heap previo
	runtime.GC()
	_ = workerpool.EvaluarLotes(snap, workerpool.EvalParams{
		Modo: modo, Workers: w, UmbralRiesgo: 50, Now: now,
	})

	samples := make([]runSample, reps)
	durSamples := make([]int64, reps)

	var lastRes workerpool.EvalResult
	for r := 0; r < reps; r++ {
		// Evitar que ciclos residuales del GC de la repetición anterior contaminen la siguiente
		runtime.GC()
		res := workerpool.EvaluarLotes(snap, workerpool.EvalParams{
			Modo: modo, Workers: w, UmbralRiesgo: 50, Now: now,
		})
		samples[r] = runSample{
			durNs:        res.DuracionNs,
			computeMaxNs: res.ComputeMaxNs,
			computeAvgNs: res.ComputeAvgNs,
			mergeNs:      res.MergeNs,
			overheadNs:   res.OverheadNs,
		}
		durSamples[r] = res.DuracionNs
		lastRes = res
	}

	sort.Slice(samples, func(i, j int) bool { return samples[i].durNs < samples[j].durNs })

	var medNs, compMaxNs, compAvgNs, mergeNs, overheadNs float64
	if reps%2 == 1 {
		m := samples[reps/2]
		medNs = float64(m.durNs)
		compMaxNs = float64(m.computeMaxNs)
		compAvgNs = float64(m.computeAvgNs)
		mergeNs = float64(m.mergeNs)
		overheadNs = float64(m.overheadNs)
	} else {
		a, b := samples[reps/2-1], samples[reps/2]
		medNs = float64(a.durNs+b.durNs) / 2.0
		compMaxNs = float64(a.computeMaxNs+b.computeMaxNs) / 2.0
		compAvgNs = float64(a.computeAvgNs+b.computeAvgNs) / 2.0
		mergeNs = float64(a.mergeNs+b.mergeNs) / 2.0
		overheadNs = float64(a.overheadNs+b.overheadNs) / 2.0
	}

	medMs := medNs / 1e6
	compMaxMs := compMaxNs / 1e6
	compAvgMs := compAvgNs / 1e6
	mergeMs := mergeNs / 1e6
	overheadMs := overheadNs / 1e6
	sdMs := stddevMs(durSamples)
	mnMs, mxMs := minMaxMs(durSamples)

	var ohPct float64
	if medNs > 0 {
		ohPct = ((mergeNs + overheadNs) / medNs) * 100.0
	}

	row := BenchRow{
		Activos:           len(snap.Activos),
		Modo:              lastRes.Modo,
		Workers:           lastRes.Workers,
		NumLotes:          lastRes.NumLotes,
		TamanoLote:        lastRes.TamanoLote,
		Repeticiones:      reps,
		MedianaMs:         roundTo(medMs, 3),
		DesvEstMs:         roundTo(sdMs, 3),
		MinMs:             roundTo(mnMs, 3),
		MaxMs:             roundTo(mxMs, 3),
		ComputeMaxMs:      roundTo(compMaxMs, 3),
		ComputeAvgMs:      roundTo(compAvgMs, 3),
		MergeMs:           roundTo(mergeMs, 3),
		OverheadMs:        roundTo(overheadMs, 3),
		OverheadYMergePct: roundTo(ohPct, 1),
		OrdenesGeneradas:  len(lastRes.Ordenes),
	}
	return row, medNs, lastRes.Ordenes
}

func renderMarkdown(rep BenchReport) string {
	var buf bytes.Buffer
	fmt.Fprintf(&buf, "# Benchmark Local — Voltrix Mantenimiento Predictivo (Equipo 6, %s)\n\n", rep.Version)
	fmt.Fprintf(&buf, "## Hardware y Entorno de Medición\n\n")
	fmt.Fprintf(&buf, "- **CPU:** `%s`\n", rep.Hardware.CPUModel)
	fmt.Fprintf(&buf, "- **Núcleos / Hilos:** `%d` núcleos físicos / `%d` CPU lógicas (`GOMAXPROCS = %d`)\n",
		rep.Hardware.PhysicalCores, rep.Hardware.LogicalCPUs, rep.Hardware.GoMaxProcs)
	fmt.Fprintf(&buf, "- **RAM total:** `%.1f GiB`\n", rep.Hardware.RAMTotalGiB)
	fmt.Fprintf(&buf, "- **Sistema Operativo:** `%s/%s` (kernel `%s`)\n", rep.Hardware.OS, rep.Hardware.Arch, rep.Hardware.Kernel)
	fmt.Fprintf(&buf, "- **Compilador / Runtime:** `%s`\n", rep.Hardware.GoVersion)
	fmt.Fprintf(&buf, "- **Fecha (UTC):** `%s`\n\n", rep.GeneradoEnUTC)

	fmt.Fprintf(&buf, "## Metodología y Alcance del Cronómetro\n\n")
	fmt.Fprintf(&buf, "- **Qué incluye el cronómetro (`EvaluarLotes`):** tiempo total de pared (*wall-clock* en nanosegundos) desde el inicio de la evaluación hasta entregar el slice consolidado final. En `paralelo` incluye: cálculo de tamaño de lote, creación de canales `jobs`/`results`, creación de goroutines, despacho de sublotes, cómputo paralelo (`evaluarSublote`), sincronización (`sync.WaitGroup`), recolección por índice y concatenación ordenada final (`merge`).\n")
	fmt.Fprintf(&buf, "- **Qué queda fuera del cronómetro:** la construcción previa de `SnapshotInsumos` (entrada en RAM). En la API HTTP, las llamadas de red a Equipos 1/3/4/5 (Fase 1) y el `BatchInsert` a PostgreSQL (Fase 3) tampoco forman parte de esta métrica.\n")
	fmt.Fprintf(&buf, "- **Línea base (`secuencial`, `W=1`):** ejecuta directamente `evaluarSublote` sin canales, goroutines ni `merge`. Además se ejecuta `paralelo (W=1)` para medir de forma directa el costo base del Worker Pool.\n")
	fmt.Fprintf(&buf, "- **Datos determinísticos y control de GC/frecuencia:** `buildSnapshot(N)` es determinístico (sin semillas aleatorias variables entre corridas). Antes de iniciar las mediciones se ejecuta un precalentamiento global de CPU para estabilizar la frecuencia del procesador, y antes de cada configuración se realiza 1 *warmup* más `runtime.GC()` previo a cada una de las `%d` repeticiones.\n", rep.Repeticiones)
	fmt.Fprintf(&buf, "- **Equivalencia verificada:** en todos los puntos `(N, W)` se valida campo a campo (`activoId`, `plantaId`, `tipoActivo`, `tipoMantenimiento`, `prioridad`, `estado`, `puntajeRiesgo`, `costoEstimado`, `motivo`, `fechaProgramada`) y orden exacto contra `secuencial` (únicamente `orden.ID` usa UUID aleatorio por ejecución).\n\n")

	fmt.Fprintf(&buf, "## Tabla 1 — Rendimiento, Speedup y Eficiencia\n\n")
	fmt.Fprintf(&buf, "| Activos (N) | Modo | Workers (p) | Mediana (ms) | Desv. Est. (ms) | Speedup S(p) | Eficiencia E(p) | Órdenes | Equivalencia |\n")
	fmt.Fprintf(&buf, "| :---: | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |\n")
	for _, r := range rep.Resultados {
		eq := "OK"
		if !r.EquivalenciaExacta {
			eq = "FALLA"
		}
		fmt.Fprintf(&buf, "| %d | %s | %d | %.3f | %.3f | %.2fx | %.1f%% | %d | %s |\n",
			r.Activos, r.Modo, r.Workers, r.MedianaMs, r.DesvEstMs, r.Speedup, r.EficienciaPct, r.OrdenesGeneradas, eq)
	}

	fmt.Fprintf(&buf, "\n## Tabla 2 — Desglose Medido del Tiempo (Cómputo vs. Merge vs. Overhead del Pool)\n\n")
	fmt.Fprintf(&buf, "Corresponde a la repetición mediana (descomposición aditiva exacta sin solapamiento: `Total = Cómputo máx worker + Merge secuencial + Overhead pool/canales`).\n\n")
	fmt.Fprintf(&buf, "| Activos (N) | Modo | Workers (p) | Lotes | Total (ms) | Cómputo máx worker (ms) | Merge secuencial (ms) | Overhead pool/canales (ms) | %% (Merge + Overhead) |\n")
	fmt.Fprintf(&buf, "| :---: | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |\n")
	for _, r := range rep.Resultados {
		fmt.Fprintf(&buf, "| %d | %s | %d | %d | %.3f | %.3f | %.3f | %.3f | %.1f%% |\n",
			r.Activos, r.Modo, r.Workers, r.NumLotes, r.MedianaMs, r.ComputeMaxMs, r.MergeMs, r.OverheadMs, r.OverheadYMergePct)
	}
	return buf.String()
}

func main() {
	sizesFlag := flag.String("sizes", "1270,20000,100000,250000", "Tamaños de lote de activos separados por coma")
	workersFlag := flag.String("workers", "1,2,4,8,12,16", "Cantidades de workers paralelos separadas por coma (siempre se corre primero línea base secuencial)")
	reps := flag.Int("reps", 7, "Repeticiones por configuración (se reporta mediana y desviación estándar)")
	jsonOut := flag.String("json", "", "Ruta opcional para guardar resultados completos en JSON")
	mdOut := flag.String("md", "", "Ruta opcional para guardar reporte en Markdown")
	flag.Parse()

	sizes := parseInts(*sizesFlag)
	workerList := parseInts(*workersFlag)
	hw := detectHardware()
	now := time.Date(2026, 12, 1, 12, 0, 0, 0, time.UTC)

	// Precalentamiento global para estabilizar el gobernador de frecuencia de CPU antes del primer tamaño
	warmSnap := buildSnapshot(20000)
	for i := 0; i < 6; i++ {
		_ = workerpool.EvaluarLotes(warmSnap, workerpool.EvalParams{
			Modo: "paralelo", Workers: 4, UmbralRiesgo: 50, Now: now,
		})
	}
	warmSnap = workerpool.SnapshotInsumos{}
	runtime.GC()

	rows := make([]BenchRow, 0, len(sizes)*(len(workerList)+1))

	for _, n := range sizes {
		snap := buildSnapshot(n)

		// 1. Línea base secuencial pura (sin canales, goroutines ni consolidación)
		seqRow, baseNs, seqOrders := runConfig(snap, "secuencial", 1, *reps, now)
		seqRow.Speedup = 1.0
		seqRow.EficienciaPct = 100.0
		seqRow.EquivalenciaExacta = true
		rows = append(rows, seqRow)

		// 2. Versión paralela (incluyendo W=1 para medir overhead puro del pool, y W=2..16+)
		for _, w := range workerList {
			parRow, parNs, parOrders := runConfig(snap, "paralelo", w, *reps, now)
			if err := verifyEquivalent(seqOrders, parOrders); err != nil {
				fmt.Fprintf(os.Stderr, "ERROR DE EQUIVALENCIA en N=%d W=%d: %v\n", n, w, err)
				os.Exit(1)
			}
			parRow.EquivalenciaExacta = true
			if parNs > 0 {
				sp := baseNs / parNs
				parRow.Speedup = roundTo(sp, 2)
				parRow.EficienciaPct = roundTo((sp/float64(w))*100.0, 1)
			}
			rows = append(rows, parRow)
		}
	}

	report := BenchReport{
		GeneradoEnUTC: time.Now().UTC().Format(time.RFC3339),
		Version:       "v1.2.0",
		Hardware:      hw,
		Tamanos:       sizes,
		Workers:       workerList,
		Repeticiones:  *reps,
		Metodologia:   "Warmup + runtime.GC() por repetición; tiempo wall-clock completo en EvaluarLotes (ns) incluyendo canales, despacho, cómputo, WaitGroup y merge ordenado; validación 1-a-1 de equivalencia contra línea base secuencial.",
		Resultados:    rows,
	}

	md := renderMarkdown(report)
	fmt.Print(md)

	if *jsonOut != "" {
		if err := os.MkdirAll(filepath.Dir(*jsonOut), 0o755); err != nil {
			fmt.Fprintf(os.Stderr, "error creando directorio para JSON: %v\n", err)
			os.Exit(1)
		}
		raw, err := json.MarshalIndent(report, "", "  ")
		if err != nil {
			fmt.Fprintf(os.Stderr, "error serializando JSON: %v\n", err)
			os.Exit(1)
		}
		if err := os.WriteFile(*jsonOut, raw, 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "error escribiendo %s: %v\n", *jsonOut, err)
			os.Exit(1)
		}
	}

	if *mdOut != "" {
		if err := os.MkdirAll(filepath.Dir(*mdOut), 0o755); err != nil {
			fmt.Fprintf(os.Stderr, "error creando directorio para Markdown: %v\n", err)
			os.Exit(1)
		}
		if err := os.WriteFile(*mdOut, []byte(md), 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "error escribiendo %s: %v\n", *mdOut, err)
			os.Exit(1)
		}
	}
}
