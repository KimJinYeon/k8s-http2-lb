FROM golang:1.25-alpine AS builder
WORKDIR /app
COPY go.mod go.sum ./
RUN go mod download
COPY client.go ./
RUN CGO_ENABLED=0 go build -o client .

FROM alpine:3.21
COPY --from=builder /app/client /client
ENTRYPOINT ["/client"]

