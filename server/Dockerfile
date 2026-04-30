FROM golang:1.25-alpine AS builder
WORKDIR /app
COPY go.mod go.sum ./
RUN go mod download
COPY server.go ./
RUN CGO_ENABLED=0 go build -o server .

FROM alpine:3.21
COPY --from=builder /app/server /server
ENTRYPOINT ["/server"]

