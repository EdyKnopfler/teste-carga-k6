#!/usr/bin/env bash
# Rodada completa de teste de carga:
#   sobe app e banco atualizados, repopula o banco, roda o k6
#   e junta tudo em resultados/<data-hora>/
cd "$(dirname "$0")"

RODADA="resultados/$(date +%Y%m%d-%H%M%S)"
CONTAINER=k6-teste-carga
mkdir -p "$RODADA"

psql_db() {
  docker compose exec -T db psql -U postgres -d postgres_db -X -v ON_ERROR_STOP=1 "$@"
}

cpu_stat() {  # $1 = serviço
  docker compose exec -T "$1" cat /sys/fs/cgroup/cpu.stat
}

echo ">> Subindo banco"
docker compose up -d db
until docker compose exec -T db pg_isready -U postgres -q; do sleep 1; done

echo ">> Subindo app (rebuild se o código mudou)"
docker compose up -d --build app || exit 1
for i in $(seq 1 60); do
  curl -sf -o /dev/null "http://localhost:8080/amigos?q=abc" && break
  [ "$i" = 60 ] && { echo "App não respondeu em 60 s"; docker compose logs --tail 20 app; exit 1; }
  sleep 1
done

echo ">> Repopulando banco"
psql_db -q < limpar-e-popular.sql || exit 1
psql_db -q -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements;" \
           -c "SELECT pg_stat_statements_reset();" > /dev/null || exit 1

cpu_stat app > "$RODADA/app-cpu-antes.txt"
cpu_stat db  > "$RODADA/db-cpu-antes.txt"
INICIO=$(date -u +%Y-%m-%dT%H:%M:%SZ)

echo ">> Rodando k6"
docker rm -f "$CONTAINER" >/dev/null 2>&1

# Perfil de CPU do app (pprof) por 30 s, perto da dobra da curva, ainda antes da saturação.
# Ajuste PPROF_INICIO se a capacidade mudar muito.
PPROF_INICIO=${PPROF_INICIO:-150}
( sleep "$PPROF_INICIO"
  curl -sf -o "$RODADA/app-cpu.pprof" "http://localhost:6060/debug/pprof/profile?seconds=30" \
    || echo "Falha ao capturar o perfil do app" ) &
PPROF_PID=$!
# Sem --rm: o container precisa existir depois do teste para copiarmos o relatório
# -it só com terminal interativo (permite rodar o script de forma automatizada)
if [ -t 0 ]; then TTY_FLAGS=-it; else TTY_FLAGS=-T; fi
docker compose run $TTY_FLAGS --build --name "$CONTAINER" k6 run /scripts/teste-performance.js
STATUS=$?  # k6 sai com 99 quando um threshold é ultrapassado

wait "$PPROF_PID" 2>/dev/null
cpu_stat app > "$RODADA/app-cpu-depois.txt"
cpu_stat db  > "$RODADA/db-cpu-depois.txt"

echo ">> Coletando resultados em $RODADA"
# docker cp grava o arquivo como o usuário do host (rootless ou rootful)
docker cp "$CONTAINER":/tmp/relatorio.html "$RODADA/relatorio.html" >/dev/null
docker rm "$CONTAINER" >/dev/null

docker compose logs --no-log-prefix --since "$INICIO" app 2>&1 | grep '\[Pool\]' > "$RODADA/pool.log"
psql_db > "$RODADA/pg_stat_statements.txt" <<'SQL'
SELECT calls,
       round(total_exec_time)                  AS exec_total_ms,
       round(mean_exec_time::numeric, 2)       AS exec_media_ms,
       round(total_plan_time)                  AS plan_total_ms,
       round(mean_plan_time::numeric, 2)       AS plan_media_ms,
       rows,
       left(regexp_replace(query, '\s+', ' ', 'g'), 150) AS query
FROM pg_stat_statements
WHERE dbid = (SELECT oid FROM pg_database WHERE datname = current_database())
ORDER BY total_exec_time + total_plan_time DESC
LIMIT 15;
SQL

# Funções que mais consumiram CPU no app: própria (flat) e acumulada com as que chamou (cum)
if [ -s "$RODADA/app-cpu.pprof" ]; then
  pprof_top() {  # $@ = opções do pprof
    if command -v go >/dev/null; then
      (cd /tmp && go tool pprof "$@" "$OLDPWD/$RODADA/app-cpu.pprof")
    else
      docker run --rm -v "$PWD/$RODADA":/r golang:1.25.7-alpine3.23 go tool pprof "$@" /r/app-cpu.pprof
    fi
  }
  { echo "### Por CPU própria (flat)"; pprof_top -top -nodecount=30
    echo; echo "### Por CPU acumulada (cum)"; pprof_top -top -cum -nodecount=30
  } > "$RODADA/app-pprof.txt" 2>&1
fi

# Diferença entre os cpu.stat de antes e depois
resumo_cpu() {  # $1 = serviço
  awk -v svc="$1" '
    FNR == NR { antes[$1] = $2; next }
    { depois[$1] = $2 }
    END {
      printf "%-4s CPU usada: %6.1f s | períodos: %5d | estrangulados: %5d (%.0f%%)\n",
        svc,
        (depois["usage_usec"] - antes["usage_usec"]) / 1e6,
        depois["nr_periods"] - antes["nr_periods"],
        depois["nr_throttled"] - antes["nr_throttled"],
        100 * (depois["nr_throttled"] - antes["nr_throttled"]) / (depois["nr_periods"] - antes["nr_periods"] + 1e-9)
    }' "$RODADA/$1-cpu-antes.txt" "$RODADA/$1-cpu-depois.txt"
}
{ resumo_cpu app; resumo_cpu db; } | tee "$RODADA/cpu-resumo.txt"

echo ">> Pronto: $RODADA"
exit $STATUS
