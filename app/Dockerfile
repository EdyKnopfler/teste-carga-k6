# Stage 1
FROM golang:1.25.7-alpine3.23 AS builder

WORKDIR /app
COPY ./go.mod ./go.sum ./
# Módulos baixados no cache persistente: o mesmo que o build monta abaixo
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download
COPY . .

# Sem -a: o cache de build é reaproveitado e só o código alterado é recompilado
RUN --mount=type=cache,target=/root/.cache/go-build \
    --mount=type=cache,target=/go/pkg/mod \
    CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o testecargak6 .

# Stage 2
FROM alpine:latest

WORKDIR /app
COPY --from=builder /app/testecargak6 ./

CMD ["./testecargak6"]
