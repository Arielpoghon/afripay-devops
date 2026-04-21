# ─────────────────────────────────────────────
# Stage 1: Build
# Uses the full Go toolchain to compile the binary.
# This stage is discarded in the final image — keeping
# the production image lean and free of build tooling.
# ─────────────────────────────────────────────
FROM golang:1.22-alpine AS builder

# Install ca-certificates for HTTPS calls and git for go modules
RUN apk add --no-cache ca-certificates git

WORKDIR /build

# Copy go.mod and go.sum first to cache dependency downloads
# separately from source code changes (better layer caching)
COPY go.mod go.sum ./
RUN go mod download

# Copy source and build a statically linked binary
# CGO_ENABLED=0 ensures no dynamic linking — binary runs in scratch/alpine
COPY . .
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build \
    -ldflags="-w -s" \
    -o /afripay-api .

# ─────────────────────────────────────────────
# Stage 2: Production image
# Minimal alpine base — only the compiled binary
# and CA certs. No shell, no package manager,
# no attack surface.
# Final image is typically < 15MB.
# ─────────────────────────────────────────────
FROM alpine:3.19

# Non-root user for security — never run containers as root
RUN addgroup -S appgroup && adduser -S appuser -G appgroup

WORKDIR /app

# Copy only the compiled binary and certificates
COPY --from=builder /afripay-api .
COPY --from=builder /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/

# Change ownership to non-root user
RUN chown appuser:appgroup /app/afripay-api

USER appuser

# Document the port (does not publish — docker-compose handles that)
EXPOSE 8080

# Healthcheck so Docker and orchestrators know when the app is ready
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
    CMD wget -qO- http://localhost:8080/health || exit 1

ENTRYPOINT ["./afripay-api"]
