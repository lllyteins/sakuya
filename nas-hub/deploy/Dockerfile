FROM golang:1.26-alpine AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/family-hub ./cmd/family-hub \
 && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/familyctl ./cmd/familyctl

FROM alpine:3.21
RUN apk add --no-cache ca-certificates tzdata
COPY --from=builder /out/family-hub /usr/local/bin/family-hub
COPY --from=builder /out/familyctl /usr/local/bin/familyctl
EXPOSE 8090
ENTRYPOINT ["/usr/local/bin/family-hub"]
