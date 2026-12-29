package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/secretsmanager"
	"github.com/golang-jwt/jwt/v5"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"golang.org/x/crypto/bcrypt"
)

const maxPaise = 100_000_000_000 // ₹100 crore per transaction

type dbSecret struct {
	Username string `json:"username"`
	Password string `json:"password"`
}

type server struct {
	db     *pgxpool.Pool
	jwtKey []byte
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()

	awsCfg, err := config.LoadDefaultConfig(ctx) // IRSA credentials are picked up automatically
	if err != nil {
		fatal(err)
	}
	sm := secretsmanager.NewFromConfig(awsCfg)

	if len(os.Args) > 1 && os.Args[1] == "migrate" {
		if err := migrate(ctx, sm); err != nil {
			fatal(err)
		}
		slog.Info("migration complete")
		return
	}

	var app dbSecret
	if err := loadJSON(ctx, sm, os.Getenv("APP_SECRET_ARN"), &app); err != nil {
		fatal(err)
	}
	jwtKey, err := getSecret(ctx, sm, os.Getenv("JWT_SECRET_ARN"))
	if err != nil {
		fatal(err)
	}
	pool, err := pgxpool.New(ctx, dbURL(app.Username, app.Password))
	if err != nil {
		fatal(err)
	}
	s := &server{db: pool, jwtKey: []byte(jwtKey)}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /api/healthz", func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(http.StatusOK) })
	mux.HandleFunc("GET /api/readyz", s.ready)
	mux.HandleFunc("POST /api/register", s.register)
	mux.HandleFunc("POST /api/login", s.login)
	mux.HandleFunc("GET /api/transactions", s.auth(s.listTx))
	mux.HandleFunc("POST /api/transactions", s.auth(s.addTx))
	mux.HandleFunc("DELETE /api/transactions/{id}", s.auth(s.deleteTx))
	mux.HandleFunc("GET /api/summary", s.auth(s.summary))

	srv := &http.Server{
		Addr: ":8080", Handler: secure(instrument(mux)),
		ReadHeaderTimeout: 5 * time.Second, ReadTimeout: 10 * time.Second,
		WriteTimeout: 10 * time.Second, IdleTimeout: 60 * time.Second,
	}
	go func() {
		<-ctx.Done()
		shutdownCtx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = srv.Shutdown(shutdownCtx)
	}()
	go serveMetrics()
	slog.Info("listening", "addr", srv.Addr)
	if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		fatal(err)
	}
}

func getSecret(ctx context.Context, sm *secretsmanager.Client, id string) (string, error) {
	out, err := sm.GetSecretValue(ctx, &secretsmanager.GetSecretValueInput{SecretId: aws.String(id)})
	if err != nil {
		return "", err
	}
	return aws.ToString(out.SecretString), nil
}

func loadJSON(ctx context.Context, sm *secretsmanager.Client, id string, v any) error {
	s, err := getSecret(ctx, sm, id)
	if err != nil {
		return err
	}
	return json.Unmarshal([]byte(s), v)
}

// verify-full: encrypt AND check the server really is our RDS instance
func dbURL(user, pass string) string {
	u := url.URL{
		Scheme: "postgres", User: url.UserPassword(user, pass),
		Host: os.Getenv("DB_HOST") + ":5432", Path: "/" + os.Getenv("DB_NAME"),
		RawQuery: "sslmode=verify-full&sslrootcert=/etc/ssl/rds/global-bundle.pem",
	}
	return u.String()
}

const schema = `
CREATE TABLE IF NOT EXISTS users (
  id            BIGSERIAL PRIMARY KEY,
  email         TEXT UNIQUE NOT NULL,
  password_hash TEXT NOT NULL,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS transactions (
  id           BIGSERIAL PRIMARY KEY,
  user_id      BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  amount_paise BIGINT NOT NULL CHECK (amount_paise <> 0),
  category     TEXT NOT NULL CHECK (char_length(category) BETWEEN 1 AND 40),
  note         TEXT CHECK (char_length(note) <= 200),
  occurred_on  DATE NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS tx_user_date ON transactions (user_id, occurred_on DESC);`

// Runs as the admin user: creates tables and a limited app user
func migrate(ctx context.Context, sm *secretsmanager.Client) error {
	var admin, app dbSecret
	if err := loadJSON(ctx, sm, os.Getenv("MASTER_SECRET_ARN"), &admin); err != nil {
		return err
	}
	if err := loadJSON(ctx, sm, os.Getenv("APP_SECRET_ARN"), &app); err != nil {
		return err
	}
	conn, err := pgx.Connect(ctx, dbURL(admin.Username, admin.Password))
	if err != nil {
		return err
	}
	defer conn.Close(ctx)

	if _, err := conn.Exec(ctx, schema); err != nil {
		return err
	}
	role := pgx.Identifier{app.Username}.Sanitize()
	pw := "'" + strings.ReplaceAll(app.Password, "'", "''") + "'"
	var exists bool
	if err := conn.QueryRow(ctx, "SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $1)", app.Username).Scan(&exists); err != nil {
		return err
	}
	stmt := "CREATE ROLE " + role + " LOGIN PASSWORD " + pw
	if exists {
		stmt = "ALTER ROLE " + role + " LOGIN PASSWORD " + pw
	}
	if _, err := conn.Exec(ctx, stmt); err != nil {
		return err
	}
	_, err = conn.Exec(ctx, "GRANT USAGE ON SCHEMA public TO "+role+"; "+
		"GRANT SELECT, INSERT ON users TO "+role+"; "+
		"GRANT SELECT, INSERT, DELETE ON transactions TO "+role+"; "+
		"GRANT USAGE ON ALL SEQUENCES IN SCHEMA public TO "+role+";")
	return err
}

type creds struct {
	Email    string `json:"email"`
	Password string `json:"password"`
}

// Compared against when the email doesn't exist, so both failures take the same time
var dummyHash, _ = bcrypt.GenerateFromPassword([]byte("timing-equaliser-not-a-real-password"), 12)

func (s *server) register(w http.ResponseWriter, r *http.Request) {
	var c creds
	if !decode(w, r, &c) {
		return
	}
	c.Email = strings.ToLower(strings.TrimSpace(c.Email))
	if !strings.Contains(c.Email, "@") || len(c.Email) > 254 || len(c.Password) < 12 || len(c.Password) > 72 {
		httpErr(w, http.StatusBadRequest, "use a valid email and a 12-72 character password")
		return
	}
	hash, err := bcrypt.GenerateFromPassword([]byte(c.Password), 12)
	if err != nil {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	if _, err := s.db.Exec(r.Context(), "INSERT INTO users (email, password_hash) VALUES ($1, $2)", c.Email, string(hash)); err != nil {
		httpErr(w, http.StatusBadRequest, "could not register with these details")
		return
	}
	w.WriteHeader(http.StatusCreated)
}

func (s *server) login(w http.ResponseWriter, r *http.Request) {
	var c creds
	if !decode(w, r, &c) {
		return
	}
	var id int64
	var hash string
	queryErr := s.db.QueryRow(r.Context(), "SELECT id, password_hash FROM users WHERE email = $1",
		strings.ToLower(strings.TrimSpace(c.Email))).Scan(&id, &hash)
	if queryErr != nil && !errors.Is(queryErr, pgx.ErrNoRows) {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	if queryErr != nil {
		hash = string(dummyHash)
	}
	if bcrypt.CompareHashAndPassword([]byte(hash), []byte(c.Password)) != nil || queryErr != nil {
		httpErr(w, http.StatusUnauthorized, "invalid email or password")
		return
	}
	now := time.Now()
	token := jwt.NewWithClaims(jwt.SigningMethodHS256, jwt.RegisteredClaims{
		Subject: strconv.FormatInt(id, 10), Issuer: "finapp",
		IssuedAt: jwt.NewNumericDate(now), ExpiresAt: jwt.NewNumericDate(now.Add(15 * time.Minute)),
	})
	signed, err := token.SignedString(s.jwtKey)
	if err != nil {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"token": signed})
}

func (s *server) auth(next func(http.ResponseWriter, *http.Request, int64)) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		raw, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok {
			httpErr(w, http.StatusUnauthorized, "missing token")
			return
		}
		claims := &jwt.RegisteredClaims{}
		_, err := jwt.ParseWithClaims(raw, claims, func(*jwt.Token) (any, error) { return s.jwtKey, nil },
			jwt.WithValidMethods([]string{"HS256"}), jwt.WithExpirationRequired(), jwt.WithIssuer("finapp"))
		uid, convErr := strconv.ParseInt(claims.Subject, 10, 64)
		if err != nil || convErr != nil {
			httpErr(w, http.StatusUnauthorized, "invalid or expired token")
			return
		}
		next(w, r, uid)
	}
}

type txn struct {
	ID          int64  `json:"id"`
	AmountPaise int64  `json:"amount_paise"`
	Category    string `json:"category"`
	Note        string `json:"note"`
	OccurredOn  string `json:"occurred_on"`
}

func (s *server) listTx(w http.ResponseWriter, r *http.Request, uid int64) {
	rows, err := s.db.Query(r.Context(), `SELECT id, amount_paise, category, coalesce(note, ''), to_char(occurred_on, 'YYYY-MM-DD')
		FROM transactions WHERE user_id = $1 ORDER BY occurred_on DESC, id DESC LIMIT 100`, uid)
	if err != nil {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	list, err := pgx.CollectRows(rows, func(row pgx.CollectableRow) (txn, error) {
		var t txn
		err := row.Scan(&t.ID, &t.AmountPaise, &t.Category, &t.Note, &t.OccurredOn)
		return t, err
	})
	if err != nil {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	if list == nil {
		list = []txn{}
	}
	writeJSON(w, http.StatusOK, list)
}

func (s *server) addTx(w http.ResponseWriter, r *http.Request, uid int64) {
	var t txn
	if !decode(w, r, &t) {
		return
	}
	t.Category = strings.TrimSpace(t.Category)
	day, dateErr := time.Parse("2006-01-02", t.OccurredOn)
	if dateErr != nil || t.AmountPaise == 0 || t.AmountPaise > maxPaise || t.AmountPaise < -maxPaise ||
		t.Category == "" || len(t.Category) > 40 || len(t.Note) > 200 {
		httpErr(w, http.StatusBadRequest, "invalid transaction")
		return
	}
	err := s.db.QueryRow(r.Context(), `INSERT INTO transactions (user_id, amount_paise, category, note, occurred_on)
		VALUES ($1, $2, $3, NULLIF($4, ''), $5) RETURNING id`, uid, t.AmountPaise, t.Category, t.Note, day).Scan(&t.ID)
	if err != nil {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	writeJSON(w, http.StatusCreated, t)
}

func (s *server) deleteTx(w http.ResponseWriter, r *http.Request, uid int64) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		httpErr(w, http.StatusBadRequest, "invalid id")
		return
	}
	tag, err := s.db.Exec(r.Context(), "DELETE FROM transactions WHERE id = $1 AND user_id = $2", id, uid)
	if err != nil {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	if tag.RowsAffected() == 0 {
		httpErr(w, http.StatusNotFound, "not found") // same answer for other users' IDs
		return
	}
	w.WriteHeader(http.StatusNoContent)
}

func (s *server) summary(w http.ResponseWriter, r *http.Request, uid int64) {
	var income, expense int64
	err := s.db.QueryRow(r.Context(), `SELECT
		coalesce(sum(amount_paise) FILTER (WHERE amount_paise > 0), 0)::bigint,
		coalesce(-sum(amount_paise) FILTER (WHERE amount_paise < 0), 0)::bigint
		FROM transactions WHERE user_id = $1`, uid).Scan(&income, &expense)
	if err != nil {
		httpErr(w, http.StatusInternalServerError, "internal error")
		return
	}
	writeJSON(w, http.StatusOK, map[string]int64{
		"income_paise": income, "expense_paise": expense, "balance_paise": income - expense,
	})
}

func (s *server) ready(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), 2*time.Second)
	defer cancel()
	if err := s.db.Ping(ctx); err != nil {
		httpErr(w, http.StatusServiceUnavailable, "database unavailable")
		return
	}
	w.WriteHeader(http.StatusOK)
}

func decode(w http.ResponseWriter, r *http.Request, v any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(v); err != nil {
		httpErr(w, http.StatusBadRequest, "invalid JSON body")
		return false
	}
	return true
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func httpErr(w http.ResponseWriter, code int, msg string) {
	writeJSON(w, code, map[string]string{"error": msg})
}

func secure(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Cache-Control", "no-store")
		if r.URL.Path != "/api/healthz" && r.URL.Path != "/api/readyz" {
			slog.Info("request", "method", r.Method, "path", r.URL.Path) // never log bodies or tokens
		}
		h.ServeHTTP(w, r)
	})
}

func fatal(err error) {
	slog.Error("fatal", "error", err)
	os.Exit(1)
}
