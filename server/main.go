// lockgate-usage-server 收集各台 Mac 上传的 token 用量，供 iOS 端统一读取。
//
// 只用标准库，数据存成数据目录下的 JSON 文件。接口说明见仓库的 docs/usage-sync.md。
package main

import (
	"bytes"
	"compress/gzip"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/signal"
	"regexp"
	"strings"
	"syscall"
	"time"
	"unicode/utf8"
)

const (
	maxBodyBytes      = 16 << 20
	maxDaysPerRequest = 400
	maxRowsPerDay     = 5000
	maxNameLength     = 80
	minTokenLength    = 16
)

var (
	// 只允许小写：标识直接用作文件名，在不区分大小写的文件系统上大小写不同的标识会落到同一个文件。
	deviceIDPattern = regexp.MustCompile(`^[a-z0-9-]{8,64}$`)
	datePattern     = regexp.MustCompile(`^\d{4}-\d{2}-\d{2}$`)
)

var errTooManyRows = fmt.Errorf("at most %d rows per day", maxRowsPerDay)
var errTooManyRequestDays = fmt.Errorf("at most %d days per request", maxDaysPerRequest)

// rowList 在解析时就限制行数：超出上限立即停止，不会先把一个巨大的数组全部读进内存。
type rowList []json.RawMessage

func (l *rowList) UnmarshalJSON(data []byte) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	first, err := decoder.Token()
	if err != nil {
		return err
	}
	// 没有行的一天存成空数组而不是 null，客户端读取时不必区分。
	rows := rowList{}
	if first == nil {
		*l = rows
		return nil
	}
	if first != json.Delim('[') {
		return errors.New("rows must be an array")
	}
	for decoder.More() {
		if len(rows) >= maxRowsPerDay {
			return errTooManyRows
		}
		var raw json.RawMessage
		if err := decoder.Decode(&raw); err != nil {
			return err
		}
		rows = append(rows, raw)
	}
	*l = rows
	return nil
}

// uploadDays 是一次上传里的各天，解析时就限制天数。
type uploadDays map[string]day

func (m *uploadDays) UnmarshalJSON(data []byte) error {
	decoder := json.NewDecoder(bytes.NewReader(data))
	first, err := decoder.Token()
	if err != nil {
		return err
	}
	days := uploadDays{}
	if first == nil {
		*m = days
		return nil
	}
	if first != json.Delim('{') {
		return errors.New("days must be an object")
	}
	for decoder.More() {
		key, err := decoder.Token()
		if err != nil {
			return err
		}
		date, _ := key.(string)
		if _, repeated := days[date]; !repeated && len(days) >= maxDaysPerRequest {
			return errTooManyRequestDays
		}
		var content day
		if err := decoder.Decode(&content); err != nil {
			return err
		}
		days[date] = content
	}
	*m = days
	return nil
}

type api struct {
	store     *store
	tokenHash [sha256.Size]byte
	now       func() time.Time
}

func newAPI(s *store, token string) *api {
	return &api{store: s, tokenHash: sha256.Sum256([]byte(token)), now: time.Now}
}

func (a *api) handler() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1/ping", a.ping)
	mux.HandleFunc("GET /v1/devices/{id}", a.getDevice)
	mux.HandleFunc("PUT /v1/devices/{id}", a.putDevice)
	mux.HandleFunc("DELETE /v1/devices/{id}", a.deleteDevice)
	mux.HandleFunc("GET /v1/usage", a.getUsage)
	return a.authorized(mux)
}

// authorized 要求每个请求都带正确的 Bearer 令牌。比较的是哈希，耗时与令牌内容和长度无关。
func (a *api) authorized(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		header := r.Header.Get("Authorization")
		scheme, token, found := strings.Cut(header, " ")
		given := sha256.Sum256([]byte(token))
		if !found || !strings.EqualFold(scheme, "Bearer") || subtle.ConstantTimeCompare(given[:], a.tokenHash[:]) != 1 {
			w.Header().Set("WWW-Authenticate", "Bearer")
			fail(w, http.StatusUnauthorized, "unauthorized")
			return
		}
		next.ServeHTTP(w, r)
	})
}

func (a *api) ping(w http.ResponseWriter, r *http.Request) {
	reply(w, r, map[string]any{"service": "lockgate-usage", "version": 1})
}

func (a *api) getDevice(w http.ResponseWriter, r *http.Request) {
	id, ok := deviceID(w, r)
	if !ok {
		return
	}
	reply(w, r, a.store.state(id))
}

// row 用来检查客户端上传的行里已知字段的类型。
type row struct {
	Agent          *string  `json:"agent"`
	Model          *string  `json:"model"`
	Project        *string  `json:"project"`
	Subagent       *string  `json:"subagent"`
	Input          *int64   `json:"input"`
	Output         *int64   `json:"output"`
	CacheRead      *int64   `json:"cacheRead"`
	CacheWrite     *int64   `json:"cacheWrite"`
	CacheWriteLong *int64   `json:"cacheWriteLong"`
	Cost           *float64 `json:"cost"`
}

func (r row) problem() string {
	if r.Agent == nil || strings.TrimSpace(*r.Agent) == "" || r.Model == nil || strings.TrimSpace(*r.Model) == "" {
		return "row needs agent and model"
	}
	for _, count := range []*int64{r.Input, r.Output, r.CacheRead, r.CacheWrite, r.CacheWriteLong} {
		if count != nil && *count < 0 {
			return "token counts must not be negative"
		}
	}
	if r.Cost != nil && *r.Cost < 0 {
		return "cost must not be negative"
	}
	return ""
}

// normalizeRow 检查一行并返回要保存的内容。
//
// 先解析成键值表再重新编码：键名区分大小写，重复的键只留最后一个，所以保存下来的内容与这里检查的内容一致，
// 不会出现「服务端认为合法、客户端却读不出来」的行。服务端不认识的字段原样保留。
func normalizeRow(raw json.RawMessage) (json.RawMessage, string) {
	var fields map[string]json.RawMessage
	if err := json.Unmarshal(raw, &fields); err != nil || fields == nil {
		return nil, "row must be an object"
	}
	normalized, err := json.Marshal(fields)
	if err != nil {
		return nil, "invalid row"
	}
	var parsed row
	decoder := json.NewDecoder(bytes.NewReader(normalized))
	if err := decoder.Decode(&parsed); err != nil {
		return nil, "invalid row"
	}
	// encoding/json 匹配字段名时不区分大小写，这里要求已知字段的键名写法完全一致。
	for key := range fields {
		for _, known := range knownRowKeys {
			if key != known && strings.EqualFold(key, known) {
				return nil, "row key " + known + " must be spelled exactly"
			}
		}
	}
	return normalized, parsed.problem()
}

var knownRowKeys = []string{"agent", "model", "project", "subagent", "input", "output", "cacheRead", "cacheWrite", "cacheWriteLong", "cost"}

func (a *api) putDevice(w http.ResponseWriter, r *http.Request) {
	id, ok := deviceID(w, r)
	if !ok {
		return
	}
	var body struct {
		Name string     `json:"name"`
		Days uploadDays `json:"days"`
	}
	decoder := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxBodyBytes))
	err := decoder.Decode(&body)
	if err == nil {
		// 请求体只能是一个 JSON 值，后面不能再跟别的内容。
		if _, extra := decoder.Token(); extra != io.EOF {
			err = errors.New("trailing data")
		}
	}
	if err != nil {
		var tooLarge *http.MaxBytesError
		switch {
		case errors.As(err, &tooLarge):
			fail(w, http.StatusRequestEntityTooLarge, "request body too large")
		case errors.Is(err, errTooManyRows), errors.Is(err, errTooManyRequestDays):
			fail(w, http.StatusBadRequest, err.Error())
		default:
			fail(w, http.StatusBadRequest, "invalid JSON body")
		}
		return
	}
	name := strings.TrimSpace(body.Name)
	if name == "" || utf8.RuneCountInString(name) > maxNameLength {
		fail(w, http.StatusBadRequest, fmt.Sprintf("name must be 1 to %d characters", maxNameLength))
		return
	}
	for date, content := range body.Days {
		if !validDate(date) {
			fail(w, http.StatusBadRequest, fmt.Sprintf("invalid date %q", date))
			return
		}
		if len(content.Hash) == 0 || len(content.Hash) > 64 {
			fail(w, http.StatusBadRequest, "invalid day "+date)
			return
		}
		if content.Rows == nil {
			content.Rows = rowList{}
		}
		for index, raw := range content.Rows {
			normalized, problem := normalizeRow(raw)
			if problem != "" {
				fail(w, http.StatusBadRequest, problem+" ("+date+")")
				return
			}
			content.Rows[index] = normalized
		}
		body.Days[date] = content
	}
	stored, err := a.store.put(id, name, body.Days, a.now())
	switch {
	case errors.Is(err, errTooManyDevices), errors.Is(err, errTooManyDays), errors.Is(err, errDeviceTooLarge):
		fail(w, http.StatusConflict, err.Error())
	case err != nil:
		log.Printf("save %s: %v", id, err)
		fail(w, http.StatusInternalServerError, "could not save")
	default:
		log.Printf("device %s (%q): %d day(s) updated, %d stored", id, name, len(body.Days), stored)
		reply(w, r, map[string]int{"stored": stored})
	}
}

func (a *api) deleteDevice(w http.ResponseWriter, r *http.Request) {
	id, ok := deviceID(w, r)
	if !ok {
		return
	}
	if err := a.store.remove(id); err != nil {
		log.Printf("remove %s: %v", id, err)
		fail(w, http.StatusInternalServerError, "could not remove")
		return
	}
	log.Printf("device %s removed", id)
	w.WriteHeader(http.StatusNoContent)
}

func (a *api) getUsage(w http.ResponseWriter, r *http.Request) {
	since := r.URL.Query().Get("since")
	if since != "" && !validDate(since) {
		fail(w, http.StatusBadRequest, "since must look like 2026-01-31")
		return
	}
	reply(w, r, map[string]any{"devices": a.store.usage(since)})
}

func deviceID(w http.ResponseWriter, r *http.Request) (string, bool) {
	id := r.PathValue("id")
	if !deviceIDPattern.MatchString(id) {
		fail(w, http.StatusBadRequest, "device id must be 8 to 64 lowercase letters, digits or hyphens")
		return "", false
	}
	return id, true
}

func validDate(value string) bool {
	if !datePattern.MatchString(value) {
		return false
	}
	_, err := time.Parse("2006-01-02", value)
	return err == nil
}

func reply(w http.ResponseWriter, r *http.Request, value any) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	if strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		w.Header().Set("Content-Encoding", "gzip")
		compressed := gzip.NewWriter(w)
		defer compressed.Close()
		json.NewEncoder(compressed).Encode(value)
		return
	}
	json.NewEncoder(w).Encode(value)
}

func fail(w http.ResponseWriter, status int, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(map[string]string{"error": message})
}

func loadToken(file string) (string, error) {
	token := os.Getenv("LOCKGATE_USAGE_TOKEN")
	if file != "" {
		data, err := os.ReadFile(file)
		if err != nil {
			return "", err
		}
		token = string(data)
	}
	token = strings.TrimSpace(token)
	if len(token) < minTokenLength {
		return "", fmt.Errorf("需要至少 %d 个字符的访问令牌：设置环境变量 LOCKGATE_USAGE_TOKEN 或使用 -token-file；可用 -generate-token 生成一个", minTokenLength)
	}
	for _, c := range []byte(token) {
		if c < 33 || c > 126 {
			return "", errors.New("访问令牌只能包含英文字母、数字和符号，不含空格")
		}
	}
	return token, nil
}

func main() {
	addr := flag.String("addr", ":8787", "监听地址")
	dataDir := flag.String("data", "data", "数据目录")
	tokenFile := flag.String("token-file", "", "保存访问令牌的文件；不指定时读取环境变量 LOCKGATE_USAGE_TOKEN")
	tlsCert := flag.String("tls-cert", "", "TLS 证书文件；与 -tls-key 一起指定时直接提供 HTTPS")
	tlsKey := flag.String("tls-key", "", "TLS 私钥文件")
	generate := flag.Bool("generate-token", false, "生成一个随机访问令牌后退出")
	flag.Parse()

	if *generate {
		bytes := make([]byte, 24)
		if _, err := rand.Read(bytes); err != nil {
			log.Fatal(err)
		}
		fmt.Println(hex.EncodeToString(bytes))
		return
	}
	if (*tlsCert == "") != (*tlsKey == "") {
		log.Fatal("-tls-cert 和 -tls-key 需要同时指定")
	}
	token, err := loadToken(*tokenFile)
	if err != nil {
		log.Fatal(err)
	}
	data, err := openStore(*dataDir)
	if err != nil {
		log.Fatalf("无法打开数据目录 %s：%v", *dataDir, err)
	}

	server := &http.Server{
		Addr:              *addr,
		Handler:           newAPI(data, token).handler(),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       60 * time.Second,
		WriteTimeout:      60 * time.Second,
		IdleTimeout:       120 * time.Second,
	}
	stop, cancel := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer cancel()
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		<-stop.Done()
		// 收到退出信号后不再接受新请求，等进行中的请求结束。
		shutdown, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		server.Shutdown(shutdown)
	}()

	scheme := "http"
	if *tlsCert != "" {
		scheme = "https"
	}
	log.Printf("lockgate-usage-server 正在监听 %s（%s），数据目录 %s，已有 %d 台机器", *addr, scheme, *dataDir, len(data.devices))
	if *tlsCert != "" {
		err = server.ListenAndServeTLS(*tlsCert, *tlsKey)
	} else {
		err = server.ListenAndServe()
	}
	if !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
	<-stopped
}
