package main

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"log"
	"net/http"
	"os"
	"time"

	_ "github.com/lib/pq"
)

type HealthResponse struct {
	Status    string            `json:"status"`
	Timestamp string            `json:"timestamp"`
	Version   string            `json:"version"`
	Checks    map[string]string `json:"checks"`
}

type PaymentStatusResponse struct {
	Service   string `json:"service"`
	Status    string `json:"status"`
	Message   string `json:"message"`
	Timestamp string `json:"timestamp"`
}

var db *sql.DB

func connectDB() error {
	dsn := fmt.Sprintf(
		"host=%s port=%s user=%s password=%s dbname=%s sslmode=disable",
		getEnv("DB_HOST", "localhost"),
		getEnv("DB_PORT", "5432"),
		getEnv("DB_USER", "afripay"),
		getEnv("DB_PASSWORD", ""),
		getEnv("DB_NAME", "afripay"),
	)

	var err error
	db, err = sql.Open("postgres", dsn)
	if err != nil {
		return err
	}
	db.SetMaxOpenConns(10)
	db.SetMaxIdleConns(5)
	db.SetConnMaxLifetime(5 * time.Minute)
	return nil
}

func healthHandler(w http.ResponseWriter, r *http.Request) {
	checks := map[string]string{}
	overallStatus := "healthy"

	// Check DB connectivity
	if db != nil {
		if err := db.Ping(); err != nil {
			checks["database"] = "unhealthy: " + err.Error()
			overallStatus = "degraded"
		} else {
			checks["database"] = "healthy"
		}
	} else {
		checks["database"] = "not initialized"
		overallStatus = "degraded"
	}

	resp := HealthResponse{
		Status:    overallStatus,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
		Version:   getEnv("APP_VERSION", "1.0.0"),
		Checks:    checks,
	}

	w.Header().Set("Content-Type", "application/json")
	if overallStatus != "healthy" {
		w.WriteHeader(http.StatusServiceUnavailable)
	}
	json.NewEncoder(w).Encode(resp)
}

func readyHandler(w http.ResponseWriter, r *http.Request) {
	if db == nil {
		http.Error(w, `{"ready": false}`, http.StatusServiceUnavailable)
		return
	}
	if err := db.Ping(); err != nil {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusServiceUnavailable)
		json.NewEncoder(w).Encode(map[string]interface{}{"ready": false, "reason": err.Error()})
		return
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(map[string]bool{"ready": true})
}

func paymentStatusHandler(w http.ResponseWriter, r *http.Request) {
	resp := PaymentStatusResponse{
		Service:   "USSD Payment Gateway",
		Status:    "operational",
		Message:   "All payment channels are processing normally",
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	}
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(resp)
}

func getEnv(key, fallback string) string {
	if val := os.Getenv(key); val != "" {
		return val
	}
	return fallback
}

func main() {
	port := getEnv("APP_PORT", "8080")

	if err := connectDB(); err != nil {
		log.Printf("Warning: could not connect to database: %v", err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/health", healthHandler)
	mux.HandleFunc("/ready", readyHandler)
	mux.HandleFunc("/api/v1/payment/status", paymentStatusHandler)

	log.Printf("AfriPay DevOps API starting on port %s", port)
	if err := http.ListenAndServe(":"+port, mux); err != nil {
		log.Fatalf("Server failed: %v", err)
	}
}
