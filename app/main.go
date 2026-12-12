package main

import (
	"context"
	"database/sql"
	"fmt"
	"log"
	"net/http"
	_ "net/http/pprof" // registra /debug/pprof/* no http.DefaultServeMux
	"os"
	"os/signal"
	"syscall"
	"time"

	"com.derso/testecargak6/amigos"
	"github.com/gin-gonic/gin"
	"gorm.io/driver/postgres"
	"gorm.io/gorm"
	"gorm.io/gorm/logger"
)

func main() {
	gormDB, sqlDB := connectDB()
	defer sqlDB.Close()
	iniciarPprof()
	server := createServer(gormDB)
	setupGracefulShutdown(server)
}

func connectDB() (*gorm.DB, *sql.DB) {
	host := os.Getenv("POSTGRES_HOST")
	user := os.Getenv("POSTGRES_USER")
	password := os.Getenv("POSTGRES_PASSWORD")
	dbname := os.Getenv("POSTGRES_DB")
	port := os.Getenv("POSTGRES_PORT")

	dsn := "host=" + host + " user=" + user + " password=" + password + " dbname=" + dbname + " port=" + port

	// OTIMIZADO: o pgx usa prepared statements, e o Postgres passa a reaproveitar
	// um plano genérico (montado sem conhecer o termo buscado) após 5 execuções.
	// Para o ILIKE, o genérico é sempre Seq Scan e ignora o índice trigrama.
	// force_custom_plan: cada execução é planejada com o valor real do parâmetro.
	dsn += " plan_cache_mode=force_custom_plan"

	logLevel := logger.Silent
	envLevel := os.Getenv("DB_LOG_LEVEL")

	switch envLevel {
	case "silent":
		logLevel = logger.Silent
	case "error":
		logLevel = logger.Error
	case "warn":
		logLevel = logger.Warn
	case "info":
		logLevel = logger.Info
	}

	newLogger := logger.New(
		log.New(os.Stdout, "\r\n", log.LstdFlags),
		logger.Config{
			SlowThreshold: 200 * time.Millisecond,
			LogLevel:      logLevel,
			Colorful:      true,
		},
	)

	gormDB, err := gorm.Open(postgres.Open(dsn), &gorm.Config{
		Logger: newLogger,
	})

	if err != nil {
		log.Fatal("failed to connect database:", err)
	}

	sqlDB, err := gormDB.DB()

	if err != nil {
		log.Fatal("failed to get underlying sql.DB", err)
	}

	// OTIMIZADO: pool de conexões
	// O banco tem 1 CPU: com muitas conexões ativas, os processos do Postgres
	// disputam a mesma cota de CPU e a vazão cai quando a fila se forma.
	// Poucas conexões: a fila fica no Go, onde esperar é barato.
	// MaxIdle = MaxOpen: nenhuma conexão é fechada e reaberta quando a carga oscila.
	const maxConexoes = 4
	sqlDB.SetMaxOpenConns(maxConexoes)
	sqlDB.SetMaxIdleConns(maxConexoes)
	sqlDB.SetConnMaxLifetime(time.Hour)
	monitorarPool(sqlDB)

	return gormDB, sqlDB
}

func createServer(DB *gorm.DB) *http.Server {
	router := gin.Default()

	amigos.Inicializar(DB, router)

	srv := &http.Server{
		Addr:    ":8080",
		Handler: router,
	}

	go func() {
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			fmt.Println("Erro ao criar servidor")
			panic(err)
		}
	}()

	fmt.Println("Servidor criado.")

	return srv
}

// Profiling (pprof) num servidor separado, só se PPROF_ADDR estiver definido.
// Usa o http.DefaultServeMux, onde o import de net/http/pprof registra as rotas;
// o Gin tem o próprio roteador, então /debug/pprof não fica exposto na porta 8080.
func iniciarPprof() {
	addr := os.Getenv("PPROF_ADDR")
	if addr == "" {
		return
	}

	go func() {
		log.Println("pprof em", addr)
		if err := http.ListenAndServe(addr, nil); err != nil {
			log.Println("Erro no servidor pprof:", err)
		}
	}()
}

func setupGracefulShutdown(server *http.Server) {
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT, os.Interrupt) // os.Interrupt: Ctrl+C
	<-stop

	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	fmt.Println("Parando...")

	if err := server.Shutdown(ctx); err != nil {
		fmt.Println("Erro ao encerrar servidor:", err)
	}

	<-ctx.Done()
}

func monitorarPool(sqlDB *sql.DB) {
	const intervalo = 5 * time.Second

	go func() {
		anterior := sqlDB.Stats()

		for {
			time.Sleep(intervalo)
			atual := sqlDB.Stats()

			// Os contadores do sql.DBStats são acumulados desde o início;
			// a diferença entre duas leituras mostra o que aconteceu no intervalo.
			esperas := atual.WaitCount - anterior.WaitCount
			tempoEspera := atual.WaitDuration - anterior.WaitDuration
			fechadasIdle := atual.MaxIdleClosed - anterior.MaxIdleClosed

			// Lei de Little: tempo total de espera / duração do intervalo
			// = número médio de goroutines paradas na fila do pool.
			filaMedia := tempoEspera.Seconds() / intervalo.Seconds()

			var esperaMedia time.Duration
			if esperas > 0 {
				esperaMedia = tempoEspera / time.Duration(esperas)
			}

			log.Printf("[Pool] Abertas: %d | Em uso: %d | Ociosas: %d | Esperas: %d | Espera média: %s | Fila média: %.1f | Fechadas por idle: %d",
				atual.OpenConnections,
				atual.InUse,
				atual.Idle,
				esperas,
				esperaMedia.Round(time.Millisecond),
				filaMedia,
				fechadasIdle, // > 0 sob carga = conexões descartadas e reabertas (MaxIdleConns < MaxOpenConns)
			)

			anterior = atual
		}
	}()
}
